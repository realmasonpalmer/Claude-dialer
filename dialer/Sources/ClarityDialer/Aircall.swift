import SwiftUI
import WebKit

/// Aircall's public REST API: numbers, users, placing calls, call status, texts.
enum Aircall {
    struct Number: Identifiable, Hashable { let id: Int; let name: String; let digits: String }
    struct User: Identifiable, Hashable { let id: Int; let name: String }

    /// Aircall's view of one call.
    struct Call: Equatable {
        let id: Int
        let status: String      // "initial" (ringing), "answered", "done"
        let startedAt: Date?
        let answeredAt: Date?
        let endedAt: Date?
        var isOver: Bool { status == "done" }
    }

    struct AircallError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var hasKeys: Bool { Keychain.read(.aircallID) != nil && Keychain.read(.aircallToken) != nil }

    static func numbers() async throws -> [Number] {
        let json = try await request("/numbers?per_page=50")
        return ((json["numbers"] as? [[String: Any]]) ?? []).compactMap { n in
            (n["id"] as? Int).map { Number(id: $0, name: (n["name"] as? String) ?? "Number", digits: (n["digits"] as? String) ?? "") }
        }
    }

    static func users() async throws -> [User] {
        let json = try await request("/users?per_page=50")
        return ((json["users"] as? [[String: Any]]) ?? []).compactMap { u in
            (u["id"] as? Int).map { User(id: $0, name: (u["name"] as? String) ?? "User") }
        }
    }

    /// Rings out from the rep's Aircall phone (the one in the app's side panel).
    static func dial(_ phone: String, user: Int, number: Int) async throws {
        guard let to = Rules.e164(phone) else { throw AircallError(message: "That phone number doesn't look right.") }
        do {
            try await request("/users/\(user)/calls", method: "POST", body: ["number_id": number, "to": to])
        } catch let e as AircallError where e.message.contains("405") {
            throw AircallError(message: "Aircall won't dial: make sure you're signed in to the phone on the right, set to Available, and not already on a call.")
        }
    }

    /// The newest call on this user + number that started after `since`.
    static func latestCall(user: Int, number: Int, since: Date) async throws -> Call? {
        let json = try await request("/calls?order=desc&per_page=10&from=\(Int(since.timeIntervalSince1970) - 5)")
        for c in (json["calls"] as? [[String: Any]]) ?? [] {
            guard ((c["user"] as? [String: Any])?["id"] as? Int) == user,
                  ((c["number"] as? [String: Any])?["id"] as? Int) == number,
                  (c["direction"] as? String) == "outbound",
                  let id = c["id"] as? Int else { continue }
            func date(_ k: String) -> Date? { (c[k] as? Double).map { Date(timeIntervalSince1970: $0) } }
            return Call(id: id, status: (c["status"] as? String) ?? "initial",
                        startedAt: date("started_at"), answeredAt: date("answered_at"), endedAt: date("ended_at"))
        }
        return nil
    }

    /// The call's transcript ("Rep: ..." / "Them: ..." lines), or nil if Aircall hasn't made it yet.
    static func transcript(callID: Int) async throws -> String? {
        let json: [String: Any]
        do { json = try await request("/calls/\(callID)/transcription") } catch let e as AircallError where e.message.contains("404") { return nil }
        guard let content = (json["transcription"] as? [String: Any])?["content"] as? [String: Any],
              let utterances = content["utterances"] as? [[String: Any]] else { return nil }
        var lines: [String] = []
        var last = ""
        for u in utterances {
            let text = ((u["text"] as? String) ?? "").trimmed
            guard !text.isEmpty else { continue }
            let who = (u["participant_type"] as? String) == "internal" ? "Rep" : "Them"
            if who == last, !lines.isEmpty { lines[lines.count - 1] += " " + text } else { lines.append("\(who): \(text)"); last = who }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    static func sendText(_ body: String, to phone: String, from number: Int) async throws {
        guard let to = Rules.e164(phone) else { throw AircallError(message: "That phone number doesn't look right.") }
        try await request("/numbers/\(number)/messages/native/send", method: "POST", body: ["to": to, "body": body])
    }

    @discardableResult
    private static func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let id = Keychain.read(.aircallID), let token = Keychain.read(.aircallToken) else {
            throw AircallError(message: "Add your Aircall API keys in Settings.")
        }
        var req = URLRequest(url: URL(string: "https://api.aircall.io/v1\(path)")!)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("Basic " + Data("\(id):\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (200..<300).contains(code) else {
            if code == 401 { throw AircallError(message: "Aircall didn't accept the API keys.") }
            let detail = (json["message"] as? String) ?? (json["error"] as? String) ?? String(data: data, encoding: .utf8) ?? ""
            throw AircallError(message: "Aircall \(code): \(detail.prefix(200))")
        }
        return json
    }
}

/// Aircall's own phone (workspace.aircall.io), inside the app. Calls placed through the API ring
/// out here. The app only ever clicks Aircall's own Hang up and Voicemail drop buttons.
@MainActor
final class AircallPhone: NSObject, WKUIDelegate, WKScriptMessageHandler {
    static let shared = AircallPhone()
    let webView: WKWebView
    private var popups: [NSWindow] = []

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default() // stays signed in
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.userContentController.addUserScript(
            WKUserScript(source: Self.builtInMicOnly, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.beepListener, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.minimalScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.navyTheme, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 360, height: 640), configuration: config)
        // Aircall supports Chrome; look like it so the page loads.
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
        super.init()
        webView.uiDelegate = self
        config.userContentController.add(self, name: "clarity")
        webView.load(URLRequest(url: URL(string: "https://workspace.aircall.io")!))
    }

    func reload() { webView.reload() }

    /// Removes Aircall's left sidebar (Conversations, Calls, Campaigns...): only the phone shows.
    /// Found by where it is, not by class names (which change) or labels (gone when Aircall shows
    /// icons only): the narrow column running down the left edge of the page. Re-applied whenever
    /// Aircall redraws.
    static let minimalScript = """
        (function () {
          var hidden = null;
          function navColumn() {
            var H = window.innerHeight;
            var hit = document.elementFromPoint(8, Math.floor(H / 2)) || document.elementFromPoint(8, 120);
            var best = null;
            for (var el = hit; el && el !== document.body && el !== document.documentElement; el = el.parentElement) {
              var r = el.getBoundingClientRect();
              if (r.left <= 2 && r.width >= 40 && r.width <= 140 && r.height >= H * 0.75) best = el;
              else if (r.width > 140) break;
            }
            return best;
          }
          function apply() {
            if (hidden && document.contains(hidden)) return;
            var nav = navColumn();
            if (nav) { nav.style.setProperty('display', 'none', 'important'); hidden = nav; }
          }
          var queued = false;
          new MutationObserver(function () {
            if (queued) return; queued = true;
            setTimeout(function () { queued = false; apply(); }, 250);
          }).observe(document.documentElement, { childList: true, subtree: true });
          window.addEventListener('resize', function () { hidden = null; apply(); });
          apply();
        })();
        """

    /// Clarity colors on Aircall's phone. Aircall's class names change with each release, so instead
    /// of targeting them this finds every dark gray background or border and swaps it for the
    /// matching shade of Clarity navy. Colored parts (green call buttons, red badges) stay as they are.
    /// Runs again whenever the page changes.
    static let navyTheme = """
    (function () {
      if (window.__clarityTheme) return;
      window.__clarityTheme = true;
      var RGB = /rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/;
      function gray(c) {
        var m = RGB.exec(c || "");
        if (!m) return null;
        var r = +m[1], g = +m[2], b = +m[3], a = m[4] === undefined ? 1 : +m[4];
        if (a === 0 || Math.max(r, g, b) - Math.min(r, g, b) > 12) return null; // colored: leave it
        return { l: (r + g + b) / 3, a: a };
      }
      // Slate navy for a gray of lightness L: 20 = page #111827, 35 = card #1B2538.
      function slate(L, a) {
        return "rgba(" + Math.round(L * 0.62 + 5) + ", " + Math.round(L * 0.85 + 7) + ", " +
          Math.round(L * 1.15 + 16) + ", " + a + ")";
      }
      function paint() {
        var all = document.querySelectorAll("*");
        for (var i = 0; i < all.length; i++) {
          var el = all[i], cs = getComputedStyle(el), x;
          // Backgrounds: squeeze the grays together so panels and pills barely stand out
          // from the card color. Quiet panel, eyes stay on the script.
          if ((x = gray(cs.backgroundColor)) && x.l < 110)
            el.style.setProperty("background-color", slate(Math.max(28, 30 + (x.l - 20) * 0.35), x.a), "important");
          // Outlines stay clearly visible.
          if (cs.borderTopStyle !== "none" && (x = gray(cs.borderTopColor)) && x.l < 140)
            el.style.setProperty("border-color", slate(Math.max(45, x.l), x.a), "important");
          // Text: bright white becomes soft white; gray details (timestamps, numbers) become muted.
          if ((x = gray(cs.color))) {
            if (x.l > 225) el.style.setProperty("color", "rgba(229, 234, 242, " + x.a + ")", "important");
            else if (x.l > 110) el.style.setProperty("color", "rgba(167, 178, 197, " + x.a + ")", "important");
          }
        }
        document.documentElement.style.setProperty("background-color", "#1B2538", "important");
      }
      var queued = false;
      function later() {
        if (queued) return;
        queued = true;
        setTimeout(function () { queued = false; try { paint(); } catch (e) {} }, 250);
      }
      function start() {
        later();
        new MutationObserver(later).observe(document.documentElement,
          { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] });
      }
      if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start);
      else start();
    })();
    """

    /// Called on the main thread when the other side's audio has a voicemail beep in it.
    var onBeep: ((_ freq: Double, _ seconds: Double) -> Void)?
    /// Called when the rep's own mic has had about a second of speech on this call.
    var onRepSpeech: (() -> Void)?
    /// The other side spoke (milliseconds of voice) and then paused.
    var onThemVoice: ((_ ms: Double, _ db: Double) -> Void)?
    /// The page or frame where Aircall's call runs. The AI must be started there, not on the main page.
    private var callFrame: WKFrameInfo?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "beep":
            let f = (body["freq"] as? Double) ?? 0, d = (body["secs"] as? Double) ?? 0
            Log.add("beep", "heard a \(Int(f)) Hz tone for \(String(format: "%.2f", d))s on the other side")
            onBeep?(f, d)
        case "themVoice":
            onThemVoice?((body["ms"] as? Double) ?? 0, (body["db"] as? Double) ?? 0)
        case "repSpeech":
            onRepSpeech?()
        case "callAudio":
            callFrame = message.frameInfo
            Log.add("route", "the call's audio is in the \(message.frameInfo.isMainFrame ? "main page" : "frame \(message.frameInfo.request.url?.host ?? "?")")")
            ScreenerListener.shared.begin()
            LiveTranscript.shared.begin(.them)
        case "repAudio":
            LiveTranscript.shared.begin(.rep)
        case "pcm":
            if let b64 = body["b64"] as? String, let data = Data(base64Encoded: b64) {
                ScreenerListener.shared.feed(data)
                LiveTranscript.shared.feed(data, from: .them)
            }
        case "pcmRep":
            if let b64 = body["b64"] as? String, let data = Data(base64Encoded: b64) { LiveTranscript.shared.feed(data, from: .rep) }
        case "audio":
            Log.add("beep", (body["text"] as? String) ?? "")
        case "ai":
            Log.add("ai", (body["text"] as? String) ?? "")
        case "dbg":
            let area = (body["area"] as? String) ?? "dbg"
            Log.add(area, "\((body["text"] as? String) ?? "")\(message.frameInfo.isMainFrame ? "" : "  [frame \((body["frame"] as? String) ?? "?")]")")
            if area == "route" || area == "rtc" { callFrame = message.frameInfo }
            if area == "aicall" { AIAgent.shared.heard((body["text"] as? String) ?? "") }
        case "aiTool":
            let name = (body["name"] as? String) ?? "", args = (body["args"] as? String) ?? "{}", id = (body["id"] as? String) ?? ""
            Task {
                let out = await AIAgent.shared.tool(name: name, args: args)
                _ = try? await webView.callAsyncJavaScript("window.__clarityAI.reply(i, o);", arguments: ["i": id, "o": out], in: callFrame, contentWorld: .page)
            }
        default: break
        }
    }

    /// Listens to the other side of the call (not the rep) for the voicemail beep: one steady pure
    /// tone between 400 and 2,000 Hz lasting 0.15 to 1.5 seconds. Speech never looks like that
    /// (many pitches, always moving). Runs inside the Aircall phone on the call's own audio, so
    /// nothing else on the Mac is recorded or rerouted. Reports each beep to the app.
    static let beepListener = """
        (function () {
          if (window.__clarityBeep) return; window.__clarityBeep = true;
          function post(m) { try { window.webkit.messageHandlers.clarity.postMessage(m); } catch (e) {} }
          var Orig = window.RTCPeerConnection;
          if (!Orig) return;
          var ctx = null;
          function listen(stream) {
            try {
              if (!ctx) ctx = new (window.AudioContext || window.webkitAudioContext)();
              if (ctx.state === 'suspended') ctx.resume();
              var src = ctx.createMediaStreamSource(stream);
              var an = ctx.createAnalyser(); an.fftSize = 2048; an.smoothingTimeConstant = 0;
              var mute = ctx.createGain(); mute.gain.value = 0;
              src.connect(an); an.connect(mute); mute.connect(ctx.destination);
              var bins = new Float32Array(an.frequencyBinCount), hz = ctx.sampleRate / an.fftSize;
              var lo = Math.floor(300 / hz), hi = Math.ceil(3400 / hz), tLo = Math.floor(400 / hz), tHi = Math.ceil(2000 / hz);
              var run = 0, runFreq = 0, started = Date.now(), stop = false, voiced = 0, quiet = 0, idle = 0, talking = false, vStart = 0, peakDb = -120;
              post({ kind: 'audio', text: 'listening to the other side for the voicemail beep (' + ctx.sampleRate + ' Hz)' });
              // The other side, as 16 kHz samples, for the whole call: call screeners (first 90 s)
              // and the live transcript the Help me button sends to the coach.
              post({ kind: 'callAudio' });
              samples(src, mute, stream, 'pcm');
              var timer = setInterval(function () {
                var tr = stream.getAudioTracks()[0];
                if (!tr || tr.readyState === 'ended') { clearInterval(timer); return; }
                an.getFloatFrequencyData(bins);
                var total = 0, peak = 0, at = 0, i, p;
                for (i = lo; i <= hi; i++) { p = Math.pow(10, bins[i] / 10); total += p; if (i >= tLo && i <= tHi && p > peak) { peak = p; at = i; } }
                var near = 0;
                for (i = Math.max(lo, at - 2); i <= Math.min(hi, at + 2); i++) near += Math.pow(10, bins[i] / 10);
                var tone = total > 1e-9 && bins[at] > -70 && near / total > 0.8;
                var f = at * hz;
                if (tone && (run === 0 || Math.abs(f - runFreq) <= 60)) { if (run === 0) runFreq = f; run++; }
                else {
                  var secs = run * 0.02;
                  if (secs >= 0.25 && secs <= 1.5) post({ kind: 'beep', freq: runFreq, secs: secs });
                  run = tone ? 1 : 0; runFreq = f;
                }
                // Voice then a pause: someone said something short ("Hello?", "Smith Law").
                // Faster than waiting for transcribed words.
                var db = 10 * Math.log10(total / (hi - lo + 1) + 1e-12);
                if (db > -58 && !tone) { voiced += 20; quiet = 0; if (voiced >= 200 && !talking) { talking = true; vStart = Date.now(); } }
                else if (talking) {
                  quiet += 20;
                  if (quiet >= 550) { post({ kind: 'themVoice', ms: Date.now() - vStart - quiet, db: Math.round(peakDb) }); talking = false; voiced = 0; quiet = 0; peakDb = -120; }
                } else if (++idle > 15) { voiced = 0; idle = 0; }
                if (talking && db > peakDb) peakDb = db;
              }, 20);
            } catch (e) { post({ kind: 'audio', text: 'could not listen for the beep: ' + e }); }
          }
          // Sends a stream's audio to the app as 16 kHz mono 16-bit samples until the call ends.
          function samples(src, mute, stream, kind) {
            try {
              var proc = ctx.createScriptProcessor(4096, 1, 1);
              src.connect(proc); proc.connect(mute);
              proc.onaudioprocess = function (e) {
                var tr = stream.getAudioTracks()[0];
                if (!tr || tr.readyState === 'ended') { proc.disconnect(); return; }
                var input = e.inputBuffer.getChannelData(0), ratio = ctx.sampleRate / 16000;
                var n = Math.floor(input.length / ratio), out = new Int16Array(n);
                for (var j = 0; j < n; j++) { var v = input[Math.floor(j * ratio)]; out[j] = Math.max(-1, Math.min(1, v)) * 32767; }
                var bytes = new Uint8Array(out.buffer), bin = '';
                for (var k = 0; k < bytes.length; k++) bin += String.fromCharCode(bytes[k]);
                post({ kind: kind, b64: btoa(bin) });
              };
            } catch (e) {}
          }
          // The rep's side: about a second of voice on the mic means they're talking to someone.
          function watchRep(stream) {
            try {
              if (!ctx) ctx = new (window.AudioContext || window.webkitAudioContext)();
              var src = ctx.createMediaStreamSource(stream);
              var an = ctx.createAnalyser(); an.fftSize = 1024;
              var mute = ctx.createGain(); mute.gain.value = 0;
              src.connect(an); an.connect(mute); mute.connect(ctx.destination);
              // The rep's words too, for the live transcript (Help me).
              post({ kind: 'repAudio' });
              samples(src, mute, stream, 'pcmRep');
              var buf = new Float32Array(an.fftSize), loud = 0, told = false;
              var t = setInterval(function () {
                var tr = stream.getAudioTracks()[0];
                if (!tr || tr.readyState === 'ended') { clearInterval(t); return; }
                an.getFloatTimeDomainData(buf);
                var sum = 0; for (var i = 0; i < buf.length; i++) sum += buf[i] * buf[i];
                var rms = Math.sqrt(sum / buf.length);
                if (rms > 0.02) loud++; else if (loud > 0) loud -= 0.25;
                if (loud >= 20 && !told) { told = true; post({ kind: 'repSpeech' }); }
              }, 50);
            } catch (e) {}
          }
          // ---- Debug: every step of the call audio and the AI agent goes to the app's log. ----
          function dbg(area, text) { post({ kind: 'dbg', area: area, text: String(text), frame: location.host + location.pathname }); }
          dbg('rtc', 'audio hooks loaded in this frame (top=' + (window.top === window) + ')');
          var pcs = [], nextID = 1;
          function trackInfo(t) { return t ? (t.kind + ' id=' + String(t.id).slice(0, 8) + ' label="' + t.label + '" state=' + t.readyState + ' enabled=' + t.enabled + ' muted=' + t.muted) : 'none'; }
          function watchPC(pc, name) {
            pc.addEventListener('connectionstatechange', function () { dbg('rtc', name + ' connection: ' + pc.connectionState); });
            pc.addEventListener('iceconnectionstatechange', function () { dbg('rtc', name + ' ICE: ' + pc.iceConnectionState); });
            pc.addEventListener('signalingstatechange', function () { dbg('rtc', name + ' signaling: ' + pc.signalingState); });
            pc.addEventListener('icegatheringstatechange', function () { dbg('rtc', name + ' ICE gathering: ' + pc.iceGatheringState); });
          }
          // The call's outgoing audio sender: from addTrack if Aircall used it, else found on any call connection.
          function callSender() {
            var c = window.__clarityCall || {};
            if (c.sender) return c.sender;
            for (var i = pcs.length - 1; i >= 0; i--) {
              if (pcs[i].pc.connectionState === 'closed') continue;
              var ss = pcs[i].pc.getSenders();
              for (var k = 0; k < ss.length; k++) {
                if ((ss[k].track && ss[k].track.kind === 'audio') || (!ss[k].track && ss[k].dtmf !== undefined)) {
                  dbg('route', 'found the call audio sender on ' + pcs[i].name + ' via getSenders (track ' + trackInfo(ss[k].track) + ')');
                  c.sender = ss[k]; if (ss[k].track) c.mic = ss[k].track; window.__clarityCall = c; return ss[k];
                }
              }
            }
            return null;
          }
          function statsLine(pc, label) {
            if (!pc || pc.connectionState === 'closed') return;
            pc.getStats().then(function (r) {
              var out = [];
              r.forEach(function (x) {
                if (x.kind !== 'audio' && x.mediaType !== 'audio') return;
                if (x.type === 'outbound-rtp') out.push('sent ' + x.bytesSent + 'B/' + x.packetsSent + 'pk');
                if (x.type === 'inbound-rtp') out.push('got ' + x.bytesReceived + 'B/' + x.packetsReceived + 'pk lost=' + x.packetsLost + (x.audioLevel !== undefined ? ' level=' + x.audioLevel.toFixed(3) : ''));
                if (x.type === 'media-source') out.push('source level=' + (x.audioLevel !== undefined ? x.audioLevel.toFixed(3) : '?'));
              });
              dbg('stats', label + ': ' + (out.join(' | ') || 'no audio stats'));
            }).catch(function (e) { dbg('stats', label + ' stats failed: ' + e); });
          }
          var Hooked = function (a, b) {
            var pc = new Orig(a, b);
            var name = 'call#' + (nextID++);
            pcs.push({ pc: pc, name: name });
            dbg('rtc', name + ' created (Aircall opened a call connection)');
            watchPC(pc, name);
            var add = pc.addTrack;
            pc.addTrack = function (track) {
              dbg('rtc', name + ' addTrack ' + trackInfo(track));
              try { if (track && track.kind === 'audio') watchRep(new MediaStream([track])); } catch (e) {}
              var sender = add.apply(pc, arguments);
              try { if (track && track.kind === 'audio') { window.__clarityCall = window.__clarityCall || {}; window.__clarityCall.sender = sender; window.__clarityCall.mic = track; if (window.__clarityRepMuted) track.enabled = false; dbg('route', 'call audio sender saved from addTrack'); } } catch (e) {}
              return sender;
            };
            var addT = pc.addTransceiver;
            if (addT) pc.addTransceiver = function (t, init) {
              dbg('rtc', name + ' addTransceiver ' + (typeof t === 'string' ? t : trackInfo(t)) + ' dir=' + (init && init.direction));
              var tr = addT.apply(pc, arguments);
              try { if (t && t.kind === 'audio') { window.__clarityCall = window.__clarityCall || {}; window.__clarityCall.sender = tr.sender; window.__clarityCall.mic = t; if (window.__clarityRepMuted) t.enabled = false; dbg('route', 'call audio sender saved from addTransceiver'); } } catch (e) {}
              return tr;
            };
            if (pc.addStream) { var addS = pc.addStream; pc.addStream = function (st) { dbg('rtc', name + ' addStream (old API) tracks=' + st.getTracks().length); return addS.apply(pc, arguments); }; }
            pc.addEventListener('track', function (ev) {
              dbg('rtc', name + ' remote track ' + trackInfo(ev.track) + ' streams=' + (ev.streams ? ev.streams.length : 0));
              if (ev.track && ev.track.kind === 'audio') {
                var st = ev.streams && ev.streams[0] ? ev.streams[0] : new MediaStream([ev.track]);
                window.__clarityCall = window.__clarityCall || {}; window.__clarityCall.remote = st;
                dbg('route', "saved the other side's audio (for the AI to hear)");
                ev.track.addEventListener('mute', function () { dbg('rtc', name + ' remote audio muted'); });
                ev.track.addEventListener('unmute', function () { dbg('rtc', name + ' remote audio unmuted'); });
                ev.track.addEventListener('ended', function () { dbg('rtc', name + ' remote audio ended'); });
                listen(st);
              }
            });
            return pc;
          };
          // The AI agent: OpenAI's realtime voice joins the call. The prospect's audio goes to it;
          // its voice goes out on the call in place of the mic, and plays in the rep's ears too.
          window.__clarityAI = {
            pc: null, audio: null, dc: null, statsTimer: null, counts: {},
            start: function (key, url) {
              var call = window.__clarityCall || {};
              var sender = callSender();
              dbg('ai', 'start: sender=' + (sender ? 'yes (now sending ' + trackInfo(sender.track) + ')' : 'NO') + ' remote=' + (call.remote ? 'yes (' + call.remote.getAudioTracks().length + ' audio tracks, ' + trackInfo(call.remote.getAudioTracks()[0]) + ')' : 'NO') + ' callConnections=' + pcs.length);
              if (!sender) return Promise.resolve('no call audio sender found (Aircall connection not seen in this frame)');
              if (!call.remote) return Promise.resolve('no audio from the other side yet');
              var self = this; self.stop(true);
              var pc = new Orig();
              self.pc = pc; self.counts = {};
              watchPC(pc, 'openai');
              var their = call.remote.getAudioTracks()[0];
              pc.addTrack(their, call.remote);
              dbg('route', "sending the other side's audio to OpenAI: " + trackInfo(their));
              pc.ontrack = function (ev) {
                var t = ev.track;
                dbg('route', 'OpenAI voice track arrived: ' + trackInfo(t));
                t.addEventListener('unmute', function () { dbg('route', 'OpenAI voice track unmuted (audio flowing)'); });
                t.addEventListener('mute', function () { dbg('route', 'OpenAI voice track muted'); });
                sender.replaceTrack(t).then(function () {
                  dbg('route', 'replaceTrack OK: the call now sends ' + trackInfo(sender.track));
                }, function (e) { dbg('route', 'replaceTrack FAILED: ' + e); post({ kind: 'ai', text: 'could not put the AI voice on the call: ' + e }); });
                try {
                  var a = new Audio(); a.autoplay = true; a.srcObject = new MediaStream([t]); self.audio = a;
                  var p = a.play(); if (p) p.then(function () { dbg('route', 'AI voice playing in your ears'); }, function (e) { dbg('route', 'AI voice local playback blocked: ' + e); });
                } catch (e) { dbg('route', 'local playback error: ' + e); }
              };
              var dc = pc.createDataChannel('oai-events'); self.dc = dc;
              dc.onopen = function () { dbg('ai', 'data channel open: asking the agent to speak first'); dc.send(JSON.stringify({ type: 'response.create' })); };
              dc.onclose = function () { dbg('ai', 'data channel closed'); };
              dc.onerror = function (e) { dbg('ai', 'data channel error: ' + (e && e.error ? e.error.message : e)); };
              dc.onmessage = function (e) {
                try {
                  var m = JSON.parse(e.data);
                  var t = m.type || '?';
                  if (/delta$/.test(t)) {
                    self.counts[t] = (self.counts[t] || 0) + 1;
                    if (t === 'response.output_audio_transcript.delta' || t === 'response.audio_transcript.delta') return;
                    if (self.counts[t] === 1) dbg('openai', t + ' (first; more are counted, not logged)');
                    return;
                  }
                  var extra = '';
                  if (t === 'error') { extra = ' ' + JSON.stringify(m.error); post({ kind: 'ai', text: 'agent error: ' + JSON.stringify(m.error) }); }
                  else if (/transcript.*done|transcription.completed/.test(t)) extra = ' "' + (m.transcript || '') + '"';
                  else if (t === 'session.created' || t === 'session.updated') extra = ' model=' + (m.session && m.session.model) + ' voice=' + (m.session && m.session.audio && m.session.audio.output ? m.session.audio.output.voice : (m.session && m.session.voice));
                  else if (t === 'response.done') extra = ' status=' + (m.response && m.response.status) + (m.response && m.response.status_details ? ' ' + JSON.stringify(m.response.status_details) : '');
                  else if (t === 'rate_limits.updated') extra = '';
                  dbg('openai', t + extra);
                  if (t === 'response.function_call_arguments.done') post({ kind: 'aiTool', name: m.name, id: m.call_id, args: m.arguments });
                } catch (x) { dbg('openai', 'bad message: ' + x); }
              };
              self.statsTimer = setInterval(function () {
                statsLine(pc, 'openai link');
                var c = window.__clarityCall || {};
                for (var i = 0; i < pcs.length; i++) statsLine(pcs[i].pc, pcs[i].name + ' (Aircall)');
                if (c.sender) dbg('stats', 'call is sending: ' + trackInfo(c.sender.track));
              }, 2000);
              dbg('ai', 'creating offer for OpenAI');
              return pc.createOffer().then(function (o) { return pc.setLocalDescription(o).then(function () { return o; }); })
                .then(function (o) {
                  dbg('ai', 'POST offer to ' + url + ' (' + o.sdp.length + ' chars)');
                  return fetch(url, { method: 'POST', body: o.sdp, headers: { Authorization: 'Bearer ' + key, 'Content-Type': 'application/sdp' } });
                })
                .then(function (r) { return r.text().then(function (t) { dbg('ai', 'OpenAI answered HTTP ' + r.status + (r.ok ? '' : ': ' + t.slice(0, 300))); if (!r.ok) throw new Error(r.status + ' ' + t.slice(0, 200)); return t; }); })
                .then(function (sdp) { return pc.setRemoteDescription({ type: 'answer', sdp: sdp }); })
                .then(function () { dbg('ai', 'connected to OpenAI, waiting for its voice'); return 'ok'; }, function (e) { dbg('ai', 'start failed: ' + e); self.stop(); return 'failed: ' + e; });
            },
            // GPT-Live: build the connection offer here; the app sends it to OpenAI with the key.
            // Office background sound, mixed only into what the other person hears. The AI never hears
            // it (its input is the other side's audio), and the rep hears the AI without it.
            ambience: null, amb: null,
            mixAmbience: function (aiTrack) {
              var self = this;
              var amount = self.micAmount || 0, tone = self.toneAmount || 0, room = self.roomAmount || 0;
              if (!self.ambience && amount <= 0 && tone <= 0 && room <= 0) { dbg('ambience', 'all voice tuning off'); return aiTrack; }
              try {
                var ctx2 = new (window.AudioContext || window.webkitAudioContext)();
                if (ctx2.state === 'suspended') ctx2.resume();
                var dest = ctx2.createMediaStreamDestination();
                var state = { ctx: ctx2, stop: false, timers: [] };
                self.amb = state;
                var voice = ctx2.createMediaStreamSource(new MediaStream([aiTrack]));
                // Chain: voice -> mic gain -> treble shelf -> tone EQ -> call, plus a quiet room echo
                // branch. Gains and filters only, so the voice itself gets no added delay.
                var g = ctx2.createGain();
                var shelf = ctx2.createBiquadFilter(); shelf.type = 'highshelf'; shelf.frequency.value = 3500; shelf.gain.value = 0;
                var body = ctx2.createBiquadFilter(); body.type = 'peaking'; body.frequency.value = 900; body.Q.value = 0.7; body.gain.value = 0;
                var air = ctx2.createBiquadFilter(); air.type = 'highshelf'; air.frequency.value = 6000; air.gain.value = 0;
                voice.connect(g); g.connect(shelf); shelf.connect(body); body.connect(air); air.connect(dest);
                if (room > 0) {
                  // Small room: 0.35 s of decaying noise as the echo, mixed well under the voice.
                  var len = Math.floor(ctx2.sampleRate * 0.35), ir = ctx2.createBuffer(2, len, ctx2.sampleRate);
                  for (var ch = 0; ch < 2; ch++) { var d = ir.getChannelData(ch); for (var i2 = 0; i2 < len; i2++) d[i2] = (Math.random() * 2 - 1) * Math.pow(1 - i2 / len, 3); }
                  var conv = ctx2.createConvolver(); conv.buffer = ir;
                  var wet = ctx2.createGain(); wet.gain.value = room;
                  air.connect(conv); conv.connect(wet); wet.connect(dest);
                  dbg('ambience', 'room acoustics on: echo level ' + room.toFixed(2));
                }
                if (amount > 0 || tone > 0) {
                  // Mic movement: slow random drift plus an occasional dip (like leaning back), with a
                  // little less treble when quieter. Tone: a separate slow wander in body and air.
                  var drift = 0, target = 0, dip = 0, dipUntil = 0, nextDip = ctx2.currentTime + 6 + Math.random() * 14;
                  var tb = 0, tbT = 0, ta = 0, taT = 0;
                  var tick = function () {
                    if (state.stop) return;
                    var now = ctx2.currentTime;
                    if (Math.random() < 0.12) target = (Math.random() * 2 - 1) * 1.5 * amount;
                    drift += (target - drift) * 0.08;
                    if (amount > 0 && now >= nextDip && dip === 0) { dip = -(3 + Math.random()) * amount; dipUntil = now + 1 + Math.random() * 2.5; }
                    if (dip !== 0 && now >= dipUntil) { dip = 0; nextDip = now + 8 + Math.random() * 22; }
                    var db = drift + dip, tc = dip !== 0 ? 0.5 : 0.8;
                    g.gain.setTargetAtTime(Math.pow(10, db / 20), now, tc);
                    shelf.gain.setTargetAtTime(Math.min(0, db) * 0.9, now, tc);
                    if (Math.random() < 0.08) tbT = (Math.random() * 2 - 1) * tone;
                    if (Math.random() < 0.08) taT = (Math.random() * 2 - 1) * tone;
                    tb += (tbT - tb) * 0.05; ta += (taT - ta) * 0.05;
                    body.gain.setTargetAtTime(tb, now, 1.2); air.gain.setTargetAtTime(ta, now, 1.2);
                    state.timers.push(setTimeout(tick, 150 + Math.random() * 200));
                  };
                  tick();
                  dbg('ambience', 'mic movement ±' + (1.5 * amount).toFixed(1) + ' dB (dips ' + (3 * amount).toFixed(1) + '-' + (4 * amount).toFixed(1) + '), tone wander ±' + tone.toFixed(1) + ' dB');
                }
                // Proof of what goes out: the level of the mixed audio (voice + office sound) every second.
                try {
                  var meter = ctx2.createAnalyser(); meter.fftSize = 2048;
                  var mute2 = ctx2.createGain(); mute2.gain.value = 0;
                  ctx2.createMediaStreamSource(dest.stream).connect(meter); meter.connect(mute2); mute2.connect(ctx2.destination);
                  var mb = new Float32Array(meter.fftSize), peak = -120, sum = 0, n = 0;
                  state.timers.push(setInterval(function () {
                    meter.getFloatTimeDomainData(mb);
                    var e = 0; for (var i = 0; i < mb.length; i++) e += mb[i] * mb[i];
                    var db = 10 * Math.log10(e / mb.length + 1e-12); sum += db; n++; if (db > peak) peak = db;
                    if (n >= 10) { dbg('outlevel', 'sending to the call: avg ' + (sum / n).toFixed(0) + ' dB, peak ' + peak.toFixed(0) + ' dB'); sum = 0; n = 0; peak = -120; }
                  }, 100));
                } catch (e) { dbg('outlevel', 'meter failed: ' + e); }
                if (!self.ambience) return dest.stream.getAudioTracks()[0];
                var lp = ctx2.createBiquadFilter(); lp.type = 'lowpass'; lp.frequency.value = 3500;
                var vol = ctx2.createGain(); vol.gain.value = self.ambienceGain;
                lp.connect(vol); vol.connect(dest);
                var bin = atob(self.ambience), bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                ctx2.decodeAudioData(bytes.buffer, function (buf) {
                  var fade = 4, dur = buf.duration;
                  dbg('ambience', 'playing ' + dur.toFixed(0) + 's loop, low-pass 3500 Hz, gain ' + self.ambienceGain.toFixed(3) + ', 4s crossfade');
                  // Equal-power curves: the two copies overlap without a volume dip.
                  var up = new Float32Array(64), down = new Float32Array(64);
                  for (var k = 0; k < 64; k++) { up[k] = Math.sin(k / 63 * Math.PI / 2); down[k] = Math.cos(k / 63 * Math.PI / 2); }
                  var len = Math.max(fade * 3, dur * 0.6); // shorter than the clip so the start point can move
                  function play(at) {
                    if (state.stop) return;
                    // Each pass starts somewhere new in the clip, so the loop point keeps moving.
                    var offset = Math.random() * Math.max(0, dur - len);
                    var src = ctx2.createBufferSource(); src.buffer = buf;
                    var g = ctx2.createGain();
                    g.gain.value = 0;
                    g.gain.setValueCurveAtTime(up, at, fade);
                    g.gain.setValueCurveAtTime(down, at + len - fade, fade);
                    src.connect(g); g.connect(lp); src.start(at, offset); src.stop(at + len);
                    var next = at + len - fade;
                    state.timers.push(setTimeout(function () { play(next); }, Math.max(0, (next - ctx2.currentTime - 2) * 1000)));
                  }
                  play(ctx2.currentTime + 0.05);
                }, function (e) { dbg('ambience', 'could not decode: ' + e); });
                return dest.stream.getAudioTracks()[0];
              } catch (e) { dbg('ambience', 'mix failed, sending the AI voice alone: ' + e); return aiTrack; }
            },
            // Writes one spoken turn to the AI call record.
            flushTx: function () {
              var text = (this.txBuf || '').split('  ').join(' ').trim();
              if (text) dbg('aicall', this.txWho + ': ' + text);
              this.txBuf = ''; this.txWho = null;
            },
            stopAmbience: function () {
              var a = this.amb; this.amb = null;
              if (!a) return;
              a.stop = true; a.timers.forEach(function (t) { clearTimeout(t); clearInterval(t); });
              try { a.ctx.close(); } catch (e) {}
            },
            // Puts the AI's voice on the call (in place of the mic).
            putOn: function () {
              var s = this.outSender, o = this.outTrack;
              if (!s || !o) return;
              s.replaceTrack(o).then(function () { dbg('route', 'replaceTrack OK: the call now sends ' + trackInfo(s.track)); },
                function (e) { dbg('route', 'replaceTrack FAILED: ' + e); post({ kind: 'ai', text: 'could not put the AI voice on the call: ' + e }); });
            },
            // Standby over: a person answered. speak = nobody has talked yet, so the AI says hello.
            release: function (speak) {
              this.held = false;
              if (this.audio) this.audio.muted = false;
              this.putOn();
              if (speak && this.dc && this.dc.readyState === 'open') this.dc.send(JSON.stringify({ type: 'response.create' }));
              return 'released';
            },
            // An instruction from the app (not heard on the call), then the AI answers it out loud.
            instruct: function (text) {
              if (!this.dc || this.dc.readyState !== 'open') return 'no channel';
              this.dc.send(JSON.stringify({ type: 'conversation.item.create', item: { type: 'message', role: 'system', content: [{ type: 'input_text', text: text }] } }));
              this.dc.send(JSON.stringify({ type: 'response.create' }));
              dbg('ai', 'app told the AI: ' + text.slice(0, 120));
              return 'sent';
            },
            prepare: function () {
              var call = window.__clarityCall || {};
              var sender = callSender();
              dbg('ai', 'live prepare: sender=' + (sender ? 'yes (' + trackInfo(sender.track) + ')' : 'NO') + ' remote=' + (call.remote ? 'yes (' + trackInfo(call.remote.getAudioTracks()[0]) + ')' : 'NO') + ' callConnections=' + pcs.length);
              if (!sender) return Promise.resolve('ERR no call audio sender found');
              if (!call.remote) return Promise.resolve('ERR no audio from the other side yet');
              var self = this; self.stop(true); self.live = true;
              var pc = new Orig(); self.pc = pc; self.counts = {};
              watchPC(pc, 'openai');
              var their = call.remote.getAudioTracks()[0];
              pc.addTrack(their, call.remote);
              dbg('route', "sending the other side's audio to GPT-Live: " + trackInfo(their));
              pc.ontrack = function (ev) {
                var t = ev.track;
                dbg('route', 'GPT-Live voice track arrived: ' + trackInfo(t));
                t.addEventListener('unmute', function () { dbg('route', 'GPT-Live voice unmuted (audio flowing)'); });
                self.outTrack = self.mixAmbience(t); self.outSender = sender;
                if (self.held) dbg('route', 'AI on standby: connected but silent until a person is heard');
                else self.putOn();
                try { var a = new Audio(); a.autoplay = true; a.muted = !!self.held; a.srcObject = new MediaStream([t]); self.audio = a;
                  var p = a.play(); if (p) p.then(function () { dbg('route', 'AI voice playing in your ears'); }, function (e) { dbg('route', 'local playback blocked: ' + e); }); } catch (e) {}
              };
              var dc = pc.createDataChannel('oai-events'); self.dc = dc;
              dc.onopen = function () { dbg('ai', 'live event channel open'); };
              dc.onclose = function () { dbg('ai', 'live event channel closed'); };
              dc.onmessage = function (e) {
                try {
                  var m = JSON.parse(e.data), t = m.type || '?';
                  if (t === 'response.event' && m.event) {
                    var ne = m.event, nt = ne.type || '?';
                    if (/delta$/.test(nt)) { self.counts['backend ' + nt] = (self.counts['backend ' + nt] || 0) + 1; return; }
                    if (nt === 'response.output_text.done') dbg('openai', 'backend said: ' + String(ne.text || '').slice(0, 300));
                    dbg('openai', 'backend ' + nt + (ne.item ? ' item=' + ne.item.type + (ne.item.name ? ' ' + ne.item.name : '') : ''));
                    if (nt === 'response.output_item.done' && ne.item && ne.item.type === 'function_call')
                      post({ kind: 'aiTool', name: ne.item.name, id: ne.item.call_id, args: ne.item.arguments });
                    return;
                  }
                  if (t === 'session.output_transcript.delta' || t === 'session.input_transcript.delta') {
                    var who = /output/.test(t) ? 'AI' : 'Them', piece = m.delta || m.text || m.transcript || '';
                    if (self.txWho && self.txWho !== who) self.flushTx();
                    self.txWho = who; self.txBuf = (self.txBuf || '') + piece;
                    clearTimeout(self.txT); self.txT = setTimeout(function () { self.flushTx(); }, 1500);
                  }
                  if (/delta$/.test(t)) { self.counts[t] = (self.counts[t] || 0) + 1; if (self.counts[t] === 1) dbg('openai', t + ' (first; more are counted)'); return; }
                  var extra = '';
                  if (t === 'error' || /rejected|failed/.test(t)) { extra = ' ' + JSON.stringify(m.error || m).slice(0, 400); post({ kind: 'ai', text: 'agent error: ' + extra }); }
                  else if (/transcript/.test(t) && (m.transcript || m.text)) extra = ' "' + (m.transcript || m.text) + '"';
                  else if (t === 'session.started') extra = ' id=' + (m.session && m.session.id);
                  dbg('openai', t + extra);
                } catch (x) { dbg('openai', 'bad message: ' + x); }
              };
              self.statsTimer = setInterval(function () {
                statsLine(pc, 'openai link');
                for (var i = 0; i < pcs.length; i++) statsLine(pcs[i].pc, pcs[i].name + ' (Aircall)');
                var c = window.__clarityCall || {}; if (c.sender) dbg('stats', 'call is sending: ' + trackInfo(c.sender.track));
              }, 2000);
              return pc.createOffer().then(function (o) { return pc.setLocalDescription(o); }).then(function () {
                if (pc.iceGatheringState === 'complete') return;
                return new Promise(function (res) {
                  var to = setTimeout(res, 10000);
                  pc.addEventListener('icegatheringstatechange', function () { if (pc.iceGatheringState === 'complete') { clearTimeout(to); res(); } });
                });
              }).then(function () { dbg('ai', 'live offer ready (' + pc.localDescription.sdp.length + ' chars)'); return pc.localDescription.sdp; },
                function (e) { self.stop(); return 'ERR ' + e; });
            },
            answer: function (sdp) {
              var self = this;
              if (!self.pc) return Promise.resolve('ERR no connection');
              return self.pc.setRemoteDescription({ type: 'answer', sdp: sdp }).then(function () { dbg('ai', 'GPT-Live connected, waiting for session.started'); return 'ok'; },
                function (e) { self.stop(); return 'ERR ' + e; });
            },
            reply: function (id, out) {
              if (!this.dc) { dbg('ai', 'tool reply dropped: no data channel'); return; }
              dbg('ai', 'tool reply: ' + out);
              if (this.live) this.dc.send(JSON.stringify({ type: 'response.item.create', event_id: 'tool_' + id, item: { type: 'function_call_output', call_id: id, output: out } }));
              else this.dc.send(JSON.stringify({ type: 'conversation.item.create', item: { type: 'function_call_output', call_id: id, output: out } }));
              this.dc.send(JSON.stringify({ type: 'response.create' }));
            },
            // The rep takes over: their mic goes back on the call, the agent hangs up.
            stop: function (quiet) {
              var call = window.__clarityCall || {};
              try { clearTimeout(this.txT); this.flushTx(); } catch (e) {}
              try { if (call.sender && call.mic) call.sender.replaceTrack(call.mic).then(function () { if (!quiet) dbg('route', 'your mic is back on the call'); }); } catch (e) { dbg('route', 'mic restore failed: ' + e); }
              try { if (this.live && this.dc && this.dc.readyState === 'open') this.dc.send(JSON.stringify({ type: 'session.close' })); } catch (e) {}
              try { var oldPC = this.pc; if (oldPC) setTimeout(function () { try { oldPC.close(); } catch (e) {} }, this.live ? 1500 : 0); } catch (e) {}
              this.live = false;
              try { if (this.audio) { this.audio.srcObject = null; } } catch (e) {}
              if (this.statsTimer) clearInterval(this.statsTimer);
              this.stopAmbience();
              if (!quiet && this.pc) dbg('ai', 'stopped. counts: ' + JSON.stringify(this.counts));
              this.pc = null; this.audio = null; this.dc = null; this.statsTimer = null;
              return 'stopped';
            },
            status: function () {
              var c = window.__clarityCall || {};
              return 'frame=' + location.host + ' connections=' + pcs.length + ' sender=' + (callSender() ? 'yes' : 'no') + ' remote=' + (c.remote ? 'yes' : 'no') + ' agent=' + (this.pc ? this.pc.connectionState : 'off');
            }
          };
          Hooked.prototype = Orig.prototype;
          for (var k in Orig) { try { Hooked[k] = Orig[k]; } catch (e) {} }
          window.RTCPeerConnection = Hooked;
        })();
        """

    /// One audio path for the whole session. A Bluetooth headset switches into "call mode" (a
    /// different codec and a lower sample rate) the moment any app opens its microphone, and
    /// back when it's released, which makes voices jump in pitch and quality between calls. So the
    /// headset's mic is never opened: every mic request from Aircall goes to the Mac's built-in
    /// microphone, and the headset stays in its normal high-quality mode, one codec and one sample
    /// rate, for every call. (A Mac with no built-in mic uses the default mic.)
    static let builtInMicOnly = """
        (function () {
          var md = navigator.mediaDevices;
          if (!md || !md.getUserMedia || window.__clarityMic) return;
          window.__clarityMic = true;
          var gum = md.getUserMedia.bind(md), KEY = 'clarityBuiltInMicId', builtIn = null, finding = null;
          // Every mic request, without exception: no echo cancellation / noise suppression / auto gain.
          // Voice processing ties input and output together and puts Bluetooth output into 16 kHz call mode.
          var PLAIN = { echoCancellation: false, noiseSuppression: false, autoGainControl: false };
          try { builtIn = localStorage.getItem(KEY); } catch (e) {}
          var OWN = /built-?in|macbook|imac|mac mini|mac studio|mac pro/i;
          var HEADSET = /bluetooth|airpods|headset|headphone|beats|bose|jabra|plantronics|poly|usb/i;
          function pick(list) {
            var d = list.filter(function (d) { return d.kind === 'audioinput' && d.label && OWN.test(d.label) && !HEADSET.test(d.label); })[0];
            return d ? d.deviceId : null;
          }
          function find() {
            if (builtIn) return Promise.resolve(builtIn);
            if (finding) return finding;
            finding = md.enumerateDevices().then(function (list) {
              var id = pick(list);
              if (id) return id;
              // Device names stay hidden until the page has used the mic once: ask once, let go at once.
              return gum({ audio: PLAIN }).then(function (s) { s.getTracks().forEach(function (t) { t.stop(); }); return md.enumerateDevices(); }).then(pick);
            }).then(function (id) {
              builtIn = id; finding = null;
              try { if (id) localStorage.setItem(KEY, id); } catch (e) {}
              return id;
            }, function () { finding = null; return null; });
            return finding;
          }
          function log(t) { try { window.webkit.messageHandlers.clarity.postMessage({ kind: 'audio', text: t }); } catch (e) {} }
          md.getUserMedia = function (c) {
            if (!c || !c.audio) return gum(c);
            return find().then(function (id) {
              var out = {}, aud = {}, k;
              for (k in c) out[k] = c[k];
              if (typeof c.audio === 'object') for (k in c.audio) aud[k] = c.audio[k];
              // No voice processing: echo cancellation runs input and output through one voice unit,
              // and with Bluetooth output that forces the headphones into 16 kHz call mode even
              // though their mic isn't used. Headphones don't echo, so it isn't needed.
              aud.echoCancellation = false; aud.noiseSuppression = false; aud.autoGainControl = false;
              if (id) aud.deviceId = { exact: id };
              out.audio = aud;
              return gum(out).then(function (s) {
                var t = s.getAudioTracks()[0];
                log('call mic: ' + (t ? t.label : '?') + ', echo cancellation off' + (id ? '' : ' (built-in mic not found)'));
                return s;
              }).catch(function () {
                // The saved mic is gone: forget it, and ask for any mic, still without voice processing.
                try { localStorage.removeItem(KEY); } catch (e) {}
                builtIn = null;
                var again = {}, a2 = {}, k2;
                for (k2 in out) again[k2] = out[k2];
                for (k2 in aud) if (k2 !== 'deviceId') a2[k2] = aud[k2];
                again.audio = a2;
                log('built-in mic not available: using the default mic, echo cancellation still off');
                return gum(again);
              });
            });
          };
          // One audio mode for the whole session. WebKit runs every microphone through Apple's
          // voice-processing unit, and macOS puts Bluetooth output into call mode (16 kHz) whenever
          // that unit runs. Opening and closing the mic per call is what made the headphones switch
          // (and tones drop an octave) at every call. So one mic stream is opened when the app
          // starts and held until it quits: the headphones switch once at launch, never during calls.
          var held = null, holding = false, holdFails = 0;
          function live(s) { return s && s.getAudioTracks().some(function (t) { return t.readyState === 'live'; }); }
          function hold() {
            if (holding || holdFails >= 5 || live(held)) return;
            holding = true;
            find().then(function (id) {
              var a = Object.assign({}, PLAIN); if (id) a.deviceId = { exact: id };
              return gum({ audio: a });
            }).then(function (s) {
              holding = false; holdFails = 0; held = s;
              var t = s.getAudioTracks()[0];
              log('holding one mic stream for the whole session (' + (t ? t.label : '?') + '): no audio mode switches during calls');
            }).catch(function (e) { holding = false; holdFails++; log('could not hold the session mic: ' + e); });
          }
          setTimeout(hold, 800);
          setInterval(hold, 4000);
          // Aircall can't turn voice processing back on mid-call either.
          try {
            var ac = MediaStreamTrack.prototype.applyConstraints;
            MediaStreamTrack.prototype.applyConstraints = function (c) {
              if (this.kind === 'audio' && c) { c = Object.assign({}, c, PLAIN); }
              return ac.call(this, c);
            };
          } catch (e) {}
          if (md.addEventListener) md.addEventListener('devicechange', function () {
            md.enumerateDevices().then(function (list) {
              if (builtIn && !list.some(function (d) { return d.deviceId === builtIn; })) { builtIn = null; try { localStorage.removeItem(KEY); } catch (e) {} }
            });
          });
        })();
        """

    /// Is Aircall's red Hang up button on the phone's screen (a call is up)? nil = couldn't tell.
    func hangUpButtonVisible() async -> Bool? {
        let js = #"""
        (function () {
          function deep(root, out) {
            root.querySelectorAll('button,[role=button]').forEach(function (b) { out.push(b); });
            root.querySelectorAll('*').forEach(function (e) { if (e.shadowRoot) deep(e.shadowRoot, out); });
            return out;
          }
          var re = /hang[ _-]?up|end[ _-]?call|end the call/i;
          var bs = deep(document, []);
          for (var i = 0; i < bs.length; i++) {
            var b = bs[i];
            if (!b.getClientRects().length || b.disabled) continue;
            var t = (b.textContent || '').trim();
            var words = [b.getAttribute('aria-label'), b.getAttribute('title'), b.getAttribute('data-test'),
                         b.getAttribute('data-testid'), t.length < 30 ? t : ''].join(' ');
            if (re.test(words)) return 'yes';
          }
          return 'no';
        })()
        """#
        guard let r = try? await webView.evaluateJavaScript(js) as? String else { return nil }
        return r == "yes"
    }

    /// Clicks Aircall's red Hang up button. True if it found one.
    /// Starts the AI agent on the current call (key: a short-lived OpenAI key). nil = it's talking.
    func startAgent(key: String, url: String) async -> String? {
        let frame = callFrame
        Log.add("ai", "starting in \(frame == nil ? "main page (no call frame seen yet)" : (frame!.isMainFrame ? "main page" : "frame \(frame!.request.url?.host ?? "?")"))")
        let js = "if (!window.__clarityAI) return 'hooks not loaded in this frame'; return await window.__clarityAI.start(k, u);"
        do {
            let r = try await webView.callAsyncJavaScript(js, arguments: ["k": key, "u": url], in: frame, contentWorld: .page) as? String
            Log.add("ai", "start returned: \(r ?? "nil")")
            return r == "ok" ? nil : (r ?? "the phone didn't answer")
        } catch {
            Log.add("ai", "start threw: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// The office background clip, base64, loaded once.
    private lazy var ambienceB64: String = {
        guard let url = Bundle.main.url(forResource: "office-ambience", withExtension: "mp3"), let d = try? Data(contentsOf: url) else { return "" }
        return d.base64EncodedString()
    }()

    /// GPT-Live step 1: the phone builds a connection offer. Returns the SDP, or "ERR ...".
    /// `ambience`: background volume (0 = off).
    /// Tells the live AI something mid call (the other side doesn't hear it) and has it answer out loud.
    func instructAgent(_ text: String) async -> Bool {
        let r = try? await webView.callAsyncJavaScript("return window.__clarityAI ? window.__clarityAI.instruct(t) : 'none';", arguments: ["t": text], in: callFrame, contentWorld: .page)
        return (r as? String) == "sent"
    }

    func releaseAgent(speak: Bool) async {
        _ = try? await webView.callAsyncJavaScript("return window.__clarityAI ? window.__clarityAI.release(s) : 'none';", arguments: ["s": speak], in: callFrame, contentWorld: .page)
    }

    func liveOffer(ambience: Double, micMovement: Double, tone: Double, room: Double, held: Bool = false) async -> String {
        let b64 = ambience > 0 ? ambienceB64 : ""
        if ambience > 0 && b64.isEmpty { Log.add("ambience", "office-ambience.mp3 not found in the app") }
        let js = "if (!window.__clarityAI) return 'ERR hooks not loaded in this frame'; window.__clarityAI.ambience = a || null; window.__clarityAI.ambienceGain = g; window.__clarityAI.micAmount = m; window.__clarityAI.toneAmount = t; window.__clarityAI.roomAmount = r; window.__clarityAI.held = h; return await window.__clarityAI.prepare();"
        do { return (try await webView.callAsyncJavaScript(js, arguments: ["a": b64, "g": ambience, "m": micMovement, "t": tone, "r": room, "h": held], in: callFrame, contentWorld: .page) as? String) ?? "ERR no answer" }
        catch { return "ERR \(error.localizedDescription)" }
    }

    /// GPT-Live step 2: hand OpenAI's answer to the phone. nil = connected.
    func liveAnswer(_ sdp: String) async -> String? {
        let r = try? await webView.callAsyncJavaScript("return await window.__clarityAI.answer(s);", arguments: ["s": sdp], in: callFrame, contentWorld: .page) as? String
        return r == "ok" ? nil : (r ?? "no answer from the phone")
    }

    /// One line on what the hooks can see right now (for the debug panel).
    func agentStatus() async -> String {
        let r = try? await webView.callAsyncJavaScript("return window.__clarityAI ? window.__clarityAI.status() : 'hooks not loaded';", arguments: [:], in: callFrame, contentWorld: .page) as? String
        return r ?? "no answer from the phone"
    }

    /// The rep takes over: mic back on the call, agent off.
    /// AI calls: the rep's mic is off on the call until they take over (the AI voice is a separate
    /// track, so it still goes out). Applies to the call now and to the next call's mic.
    func muteRep(_ on: Bool) async {
        // Aircall can turn its own mic track back on when the call connects, so while muted we
        // keep forcing it off every quarter second (only the mic: the AI's voice is a separate track).
        let js = """
        window.__clarityRepMuted = \(on);
        clearInterval(window.__clarityMuteT);
        if (\(on)) window.__clarityMuteT = setInterval(function () {
          var m = (window.__clarityCall || {}).mic;
          if (m && m.enabled) { m.enabled = false; try { window.webkit.messageHandlers.clarity.postMessage({ kind: 'dbg', area: 'route', text: 'Aircall turned your mic back on: muted it again' }); } catch (e) {} }
        }, 250);
        var c = window.__clarityCall || {}; if (c.mic) c.mic.enabled = \(!on);
        return c.mic ? 'mic ' + (c.mic.enabled ? 'on' : 'off') : 'no call yet';
        """
        let r = try? await webView.callAsyncJavaScript(js, arguments: [:], in: callFrame, contentWorld: .page)
        Log.add("route", "your mic \(on ? "muted for the AI" : "back on") (\(r.map { "\($0)" } ?? "?"))")
    }

    /// Presses phone keys on the call (real keypad tones, like tapping Aircall's keypad).
    func pressKeys(_ keys: String) async -> Bool {
        let js = "var c = window.__clarityCall || {}; var s = c.sender; if (!s || !s.dtmf) return 'no dtmf'; s.dtmf.insertTones(k, 160, 90); return 'ok';"
        let r = try? await webView.callAsyncJavaScript(js, arguments: ["k": keys], in: callFrame, contentWorld: .page)
        let ok = (r as? String) == "ok"
        Log.add("menu", "pressed \(keys): \(ok ? "tones sent" : "FAILED (\(r.map { "\($0)" } ?? "no answer"))")")
        return ok
    }

    func stopAgent() async {
        _ = try? await webView.callAsyncJavaScript("return window.__clarityAI ? window.__clarityAI.stop() : 'none';", arguments: [:], in: callFrame, contentWorld: .page)
    }

    func hangUp() async -> Bool { await click(#"/hang[ _-]?up|end[ _-]?call|end the call/"#, avoid: "/^$/") }

    /// Drops the recorded voicemail called `name` (Aircall's arrow next to the drop button lists
    /// them). If that menu can't be found, drops Aircall's default message.
    func dropVoicemail(named name: String) async -> Bool {
        let quoted = name.lowercased().replacingOccurrences(of: "'", with: "\\'")
        // 1. Open the list of recorded drops (the arrow half of the split button).
        if await click(#"/voice[ _-]?mail|vm[ _-]?drop|drop/"#, avoid: "/hang|mute|hold|keypad|transfer/", needsMenu: true) {
            try? await Task.sleep(for: .milliseconds(500))
            // 2. Click the one whose text is the name.
            let js = """
            (function () {
              function deep(root, out) {
                root.querySelectorAll('*').forEach(function (e) { out.push(e); if (e.shadowRoot) deep(e.shadowRoot, out); });
                return out;
              }
              var all = deep(document, []);
              for (var i = 0; i < all.length; i++) {
                var e = all[i];
                if (!e.getClientRects().length || e.children.length > 3) continue;
                if ((e.textContent || '').trim().toLowerCase() === '\(quoted)') {
                  (e.closest('button,[role=option],[role=menuitem],li') || e).click(); return 'yes';
                }
              }
              return 'no';
            })()
            """
            if ((try? await webView.evaluateJavaScript(js)) as? String) == "yes" { return true }
        }
        // Fallback: the main drop button (Aircall's default message).
        return await click(#"/voice[ _-]?mail|vm[ _-]?drop|drop/"#, avoid: #"/chevron|arrow|dropdown|caret|expand|menu|hang|mute|hold|keypad|transfer/"#)
    }

    /// Clicks the first visible button matching `pattern`. `needsMenu`: only a button that opens
    /// a menu (an arrow half); otherwise never one.
    @discardableResult
    private func click(_ pattern: String, avoid: String, needsMenu: Bool = false) async -> Bool {
        let js = """
        (function () {
          function deep(root, out) {
            root.querySelectorAll('button,[role=button]').forEach(function (b) { out.push(b); });
            root.querySelectorAll('*').forEach(function (e) { if (e.shadowRoot) deep(e.shadowRoot, out); });
            return out;
          }
          var want = \(pattern)i, avoid = \(avoid)i;
          var bs = deep(document, []);
          for (var i = 0; i < bs.length; i++) {
            var b = bs[i];
            if (!b.getClientRects().length || b.disabled) continue;
            var t = (b.textContent || '').trim();
            var words = [b.getAttribute('aria-label'), b.getAttribute('title'), b.getAttribute('data-test'),
                         b.getAttribute('data-testid'), t.length < 30 ? t : ''].join(' ');
            var menu = b.getAttribute('aria-haspopup') === 'true' || b.getAttribute('aria-haspopup') === 'menu' || b.getAttribute('aria-haspopup') === 'listbox';
            if (want.test(words) && !avoid.test(words) && menu === \(needsMenu)) { b.click(); return 'yes'; }
          }
          return 'no';
        })()
        """
        return ((try? await webView.evaluateJavaScript(js)) as? String) == "yes"
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host.hasSuffix("aircall.io") ? .grant : .deny)
    }

    /// Sign-in pop-ups ("Sign in with Google") open in a small window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 640), configuration: configuration)
        popup.customUserAgent = webView.customUserAgent
        popup.uiDelegate = self
        let w = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Sign in"
        w.contentView = popup
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        popups.append(w)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.removeAll { w in
            guard w.contentView === webView else { return false }
            w.close()
            return true
        }
    }
}

/// The phone, `width` wide.
struct AircallPane: View {
    let width: CGFloat
    var body: some View { AircallPhoneView().frame(width: width) }
}

struct AircallPhoneView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { AircallPhone.shared.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
