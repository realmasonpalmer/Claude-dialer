import AppKit
import Foundation
import Observation

/// The AI agent: OpenAI's realtime voice talks on the Aircall call, runs the script and can book
/// a 30 minute meeting on Oliver's Calendly. The rep hears it all
/// and can press Take over at any time.
@Observable @MainActor
final class AIAgent {
    static let shared = AIAgent()

    private(set) var active = false
    /// Connected at pickup but silent and off the call until the gate hears a person.
    private(set) var standby = false
    /// Actually talking on the call.
    var talking: Bool { active && !standby }
    /// The AI has said something on this call (a silent AI on the call for long means it's stuck).
    private(set) var hasSpoken = false
    /// Lines the other side has said on this call (booking needs a real conversation first).
    private(set) var themTurns = 0
    /// When the AI went on the call (standby released or started live).
    private(set) var onCallSince: Date?
    private(set) var status = ""
    private var lead: Lead?

    nonisolated static let liveModel = "gpt-live-1.1"
    /// Office background level. The clip averages about -30 dB and a phone voice about -20 dB,
    /// so -20 dB here puts the chatter roughly 30 dB under the AI voice.
    nonisolated static let ambienceGain = 0.1
    /// The helper model GPT-Live hands booking to (it runs the book_meeting tool).
    nonisolated static let backendModel = "gpt-6-luna"
    nonisolated static let voices = ["meridian", "cedar", "marin", "gleam", "cinder", "delta", "vesper", "halo", "stone", "willow", "ripple", "pearl", "quartz", "beacon", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]

    /// Someone picked up: start talking.
    func start(lead: Lead?, settings: OutboundSettings, script: String, force: Bool = false, greeting: String = "", standby: Bool = false) {
        Log.add("ai", "pickup seen: checkbox=\(settings.useAIAgent) force=\(force) alreadyOn=\(active)")
        guard settings.useAIAgent || force else { return }
        guard !active else { Log.add("ai", "already running: not starting twice"); return }
        guard let key = Keychain.read(.openai) else { status = "Add your OpenAI key in Settings (⌘,)"; Log.add("ai", "no OpenAI key saved"); return }
        self.lead = lead
        active = true
        self.standby = standby
        hasSpoken = false
        onCallSince = standby ? nil : Date()
        themTurns = 0
        if !standby { watchSilence() }
        AICallLog.shared.begin(lead: lead, settings: settings)
        status = "Agent starting…"
        Task {
            do {
                // Fresh times right before the AI talks.
                if OliverCalendar.shared.slots.isEmpty || Date().timeIntervalSince(OliverCalendar.shared.loadedAt) > 600 { await OliverCalendar.shared.load() }
                let slots = Array(OliverCalendar.shared.slots.prefix(12).map(\.start))
                let prompt = Self.instructions(settings: settings, lead: lead, script: script, slots: slots)
                AICallLog.shared.setPrompt(prompt)
                Log.add("ai", "instructions \"\(settings.currentAgentPrompt?.name ?? "Default")\": \(prompt.count) characters, \(slots.count) open times, voice=\(settings.currentVoice), name=\(Self.callerName(settings) ?? "none given"), model=\(Self.liveModel)")
                guard self.active else { Log.add("ai", "call ended before the AI connected: not starting"); return }
                let liveVoice = Self.voices.contains(settings.currentVoice) ? settings.currentVoice : "meridian"
                if let why = await startLive(key: key, prompt: prompt, voice: liveVoice, lead: lead, greeting: standby ? "\u{1}" : greeting, ambience: settings.officeAmbience ? settings.ambiencePct / 50 : 0, micMovement: settings.micMovement, tone: settings.tonePct / 20, room: settings.roomPct / 100) {
                    Log.add("openai", "GPT-Live didn't connect (\(why)): hanging up. No backup model.")
                    fail(why)
                    _ = await AircallPhone.shared.hangUp()
                }
            } catch { fail(error.localizedDescription) }
        }
    }

    // MARK: Hanging up after goodbye

    private var hangUpTask: Task<Void, Never>?

    // MARK: Dead air (the line goes quiet after the AI spoke)

    private var silenceTask: Task<Void, Never>?
    private var lastLineAt = Date()
    private var checkIns = 0

    /// Nobody has said anything for a while after the AI spoke: check they're still there
    /// (at 10 s and 25 s of quiet), unless they put us on hold. After 90 s of quiet, hang up.
    private func watchSilence() {
        silenceTask?.cancel()
        lastLineAt = Date()
        checkIns = 0
        silenceTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, self.active, !self.standby else { return }
                guard self.hasSpoken, self.hangUpTask == nil else { continue }
                let quiet = Date().timeIntervalSince(self.lastLineAt)
                if quiet >= 90 {
                    Log.add("ai", "90 s of silence on the line -> hanging up")
                    _ = await AircallPhone.shared.hangUp()
                    return
                }
                let due = self.checkIns == 0 ? 10.0 : self.checkIns == 1 ? 25.0 : .infinity
                guard quiet >= due else { continue }
                self.checkIns += 1
                Log.add("ai", "\(Int(quiet)) s of silence -> checking they're still there")
                _ = await AircallPhone.shared.instructAgent(self.checkIns == 1
                    ? "The line has gone quiet for about 10 seconds. If they said they'd put you on hold, transfer you or asked you to wait, say nothing and keep waiting. Otherwise ask, briefly and casually, if they're still there, like \"Hey, you still there?\" Then stop and listen."
                    : "Still quiet. If you're on hold, keep waiting silently. Otherwise say one short line like \"Hello? Sounds like I might've lost you.\" Then stop and listen.")
            }
        }
    }

    /// A finished line of the call ("AI: ..." or "Them: ..."). When the AI says goodbye, hang up
    /// a moment later (the call then ends like any other, and auto-dial moves on).
    func heard(_ line: String) {
        guard active else { return }
        lastLineAt = Date()
        if line.hasPrefix("Them:") { themTurns += 1; checkIns = 0 }
        if line.hasPrefix("AI:") {
            hasSpoken = true
            guard Self.isGoodbye(String(line.dropFirst(3))) else { hangUpTask?.cancel(); hangUpTask = nil; return }
            Log.add("ai", "AI said goodbye: hanging up in 3 s unless they keep talking")
            hangUpTask?.cancel()
            hangUpTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.active else { return }
                Log.add("ai", "hanging up after goodbye")
                _ = await AircallPhone.shared.hangUp()
            }
        } else if line.hasPrefix("Them:"), hangUpTask != nil {
            // They said bye back: still hang up. Anything more: they're still talking, wait.
            let words = line.dropFirst(5).split(separator: " ").count
            if words > 4, !Self.isGoodbye(String(line.dropFirst(5))) {
                hangUpTask?.cancel(); hangUpTask = nil
                Log.add("ai", "they kept talking after the goodbye: not hanging up")
            }
        }
    }

    /// The line ends the call: the last sentence is a sign-off.
    nonisolated static func isGoodbye(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let last = t.split(whereSeparator: { ".!?".contains($0) }).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? t
        let endings = ["bye", "goodbye", "bye bye", "bye now", "take care", "have a good one", "have a great one",
                       "have a good day", "have a great day", "have a nice day", "have a good afternoon", "have a great afternoon",
                       "have a good morning", "have a great morning", "have a good evening", "have a great evening",
                       "have a good weekend", "have a great weekend", "talk soon", "talk to you soon", "see you then"]
        return endings.contains { last == $0 || last.hasSuffix(" " + $0) || last.hasSuffix(", " + $0) || last.hasPrefix($0 + " ") && last.count < $0.count + 12 }
    }

    /// The rep takes over (or the call ended).
    /// The gate heard a person: put the standby AI on the call. speak = nobody has said anything yet.
    func release(speak: Bool) {
        guard active, standby else { return }
        standby = false
        onCallSince = Date()
        watchSilence()
        Log.add("ai", "standby over: AI on the call now\(speak ? ", saying hello" : "")")
        Task { await AircallPhone.shared.releaseAgent(speak: speak) }
    }

    func stop() {
        hangUpTask?.cancel(); hangUpTask = nil
        silenceTask?.cancel(); silenceTask = nil
        guard active else { return }
        active = false
        if standby {
            standby = false
            AICallLog.shared.discard()
            Task { await AircallPhone.shared.stopAgent() }
            Log.add("ai", "standby AI dropped (no person reached)")
            return
        }
        status = ""
        Task { await AircallPhone.shared.muteRep(false); await AircallPhone.shared.stopAgent() }
        Log.add("ai", "agent stopped")
        AICallLog.shared.endSoon()
    }

    private func fail(_ why: String) {
        active = false
        AICallLog.shared.endSoon()
        status = "GPT-Live didn't connect. Call hung up."
        Log.add("ai", "failed: \(why)")
        Task { await AircallPhone.shared.stopAgent() }
    }

    /// The agent called a tool. Returns what to tell it back.
    /// The agent called a tool. Returns what to tell it back.
    func tool(name: String, args: String) async -> String {
        guard name == "book_meeting" else { return "unknown tool" }
        let json = (try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any]) ?? [:]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd'T'HH:mm"; f.timeZone = .current
        guard let s = json["start"] as? String, let start = f.date(from: s) else { return "Bad time. Use one of the open times exactly." }
        let email = ((json["email"] as? String) ?? lead?.email ?? "").trimmingCharacters(in: .whitespaces)
        // Never book without a real yes: an email that looks like one, and a real conversation first.
        guard email.contains("@"), email.split(separator: "@").last?.contains(".") == true else {
            Log.add("ai", "book_meeting \(s) refused: no email")
            return "Not booked: you don't have their email yet. Ask for it and read it back first. Never book without a yes from them."
        }
        guard themTurns >= 4, let since = onCallSince, Date().timeIntervalSince(since) > 45 else {
            Log.add("ai", "book_meeting \(s) refused: too early (\(themTurns) lines from them)")
            return "Not booked: they haven't agreed to a time. Only book after they say yes to a specific time and you've confirmed their email."
        }
        status = "Booking on Calendly…"
        let say = DateFormatter(); say.dateFormat = "EEE MMM d, h:mm a"
        let r: String
        // Still open? Re-read Oliver's calendar right before booking.
        await OliverCalendar.shared.load()
        guard OliverCalendar.shared.slots.contains(where: { $0.start == start }) else {
            Log.add("ai", "book_meeting \(s): no longer open")
            return "That time was just taken. Offer another open time."
        }
        let why: String?
        if GoogleCalendar.isConnected {
            let company = lead?.company.isEmpty == false ? lead!.company : (lead?.name ?? "Prospect")
            let title = (UserDefaults.standard.object(forKey: "testBookings") as? Bool ?? true ? "TEST " : "") + "\(company) + Clarity"
            let notes = "Phone: \(lead?.phone ?? lead?.mobile ?? "")\nEmail: \(email)"
            why = await GoogleCalendar.book(start: start, minutes: OliverCalendar.minutes, title: title, notes: notes, email: email, onOliver: GoogleCalendar.canBook)
        } else {
            why = await CalendlyBooker.shared.book(start: start, name: lead?.name ?? "", email: email)
        }
        if let why {
            Log.add("ai", "booking failed: \(why)")
            r = "Couldn't book (\(why)). Tell them Oliver will email to confirm."
            NSSound(named: "Basso")?.play()
        } else {
            r = "Booked \(say.string(from: start)). The invite with a Google Meet link is on its way to \(email)."
            NSSound(named: "Glass")?.play()
        }
        status = r.hasPrefix("Booked") ? "📅 \(r)" : "⚠️ \(r) Send the invite yourself."
        Log.add("ai", "book_meeting \(s) \(email): \(r)")
        return r
    }

    // MARK: Prompt

    /// Turns the 5 flexibility sliders into plain rules for the model.
    nonisolated static func flexibility(_ s: OutboundSettings) -> String {
        func lvl(_ v: Double, _ lo: String, _ mid: String, _ hi: String) -> String { v < 34 ? lo : v < 67 ? mid : hi }
        return """
        How to use the script: it is a roadmap, not a transcript.
        - Follow its conversation stages and business goals in order. Keep every required fact, question and disclosure.
        - Never ask a question they already answered. Never repeat a pitch unless they need it clarified.
        - Don't reuse the same acknowledgment or transition. Repeat info only when it clearly helps.
        - When they interrupt, deal with that first, then go back to the next unfinished goal.
        - Allow natural detours without losing where the call is going.
        Script adherence \(Int(s.scriptAdherence))%: \(lvl(s.scriptAdherence, "use the script loosely as a guide.", "cover the main stages, skipping what doesn't fit.", "hit every stage and goal of the script."))
        Wording flexibility \(Int(s.wordingFlex))%: \(lvl(s.wordingFlex, "stay close to the script's exact words.", "paraphrase lightly.", "put it in your own words to fit this person."))
        Improvisation \(Int(s.improvisation))%: \(lvl(s.improvisation, "rarely add anything not in the script.", "add short natural lines when it helps.", "react freely and personally to what they say."))
        Repetition avoidance \(Int(s.repetitionAvoid))%: \(lvl(s.repetitionAvoid, "some repeating is fine.", "try not to repeat yourself.", "never repeat a phrase, question or point."))
        Off-topic tolerance \(Int(s.offTopic))%: \(lvl(s.offTopic, "if they drift, answer briefly and steer back right away.", "allow a short tangent, then steer back.", "follow tangents comfortably before steering back."))
        """
    }

    /// The AI's name. Only from the picked AI instructions: the set's Name field, or else the name the
    /// instructions give it ("your name is Kevin", "this is Kevin"). Never the rep's name or the script.
    nonisolated static func callerName(_ settings: OutboundSettings) -> String? {
        if let n = settings.currentAgentPrompt?.agentName.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        let skip: Set<String> = ["Clarity", "Consulting", "Calling", "The", "A", "An", "AI", "Oliver", "Not", "Just", "Your", "Our", "Calling", "Here", "Going"]
        let pattern = #"\b(?:[Yy]our name is|[Yy]our name's|[Tt]his is|[Mm]y name is|[Mm]y name's|I'm|I am|[Yy]ou are|[Yy]ou're|[Ii]t's)\s+['"‘“]?([A-Z][a-zA-Z]+)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = settings.agentPrompt
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            if !skip.contains(name) { return name }
        }
        return nil
    }

    /// What {{Rep}} becomes on AI calls: the AI's own name.
    nonisolated static func aiRep(settings: OutboundSettings) -> String {
        callerName(settings) ?? "our team"
    }

    /// Everything we know about who we're calling, so the AI can ask for the exact person.
    nonisolated static func record(_ lead: Lead?) -> String {
        guard let l = lead else { return "" }
        func line(_ label: String, _ v: String?) -> String? {
            guard let v = v?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return "- \(label): \(v)"
        }
        let place = [l.city, l.state].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ", ")
        let found = WebsiteReader.saved(l.id)
        let rows = [
            line("Person to reach", l.firstName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : l.name),
            line("Title", l.title),
            line("Company", l.company),
            line("Location", place),
            line("Time zone", l.zone.map { "\($0.label)" }),
            line("Industry", l.industry),
            line("Website", l.website),
            line("Phone we're dialing", l.dialNumber),
            line("Salesforce status", l.status),
            found.map { "- Found by research: \($0.fullName), \($0.title)\($0.source.isEmpty ? "" : " (source: \($0.source))")" },
        ].compactMap { $0 }
        guard !rows.isEmpty else { return "" }
        return """
        Who you're calling (from Salesforce):
        \(rows.joined(separator: "\n"))
        At the front desk, ask for them by first name ("Is Sarah in?"). If there might be more than one person with that name, \
        or the receptionist asks "which one?", use their full name and title ("Sarah Jones, your firm administrator").
        """
    }

    nonisolated static func instructions(settings: OutboundSettings, lead: Lead?, script: String, slots: [Date]) -> String {
        let rep = aiRep(settings: settings)
        let body = Merge.fill(settings.agentPrompt.replacingOccurrences(of: "{{Script}}", with: script, options: .caseInsensitive),
                              lead: lead, rep: rep)
        let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd'T'HH:mm"
        let say = DateFormatter(); say.dateFormat = "EEEE MMM d, h:mm a"
        let theirZone = lead?.zone
        let ourName = TimeZone.current.localizedName(for: .shortGeneric, locale: Locale(identifier: "en_US")) ?? TimeZone.current.identifier
        let theirs = DateFormatter(); theirs.dateFormat = "EEEE h:mm a"; theirs.timeZone = theirZone?.timeZone
        let times = slots.isEmpty ? "(none found: offer to have Oliver email times)"
            : slots.map { d in
                let local = theirZone.map { z in z.timeZone == TimeZone.current ? " = same time for them" : " = \(theirs.string(from: d)) \(z.label) time for them" } ?? ""
                return "- \(say.string(from: d)) \(ourName)\(local) (start: \(iso.string(from: d)))"
            }.joined(separator: "\n")
        let zoneNote = theirZone.map { z in
            "They are in \(z.label) time (from Salesforce). When you offer a time, say it in THEIR time first, then ours if it's different, like \"Thursday at 1 your time, that's 10 our time.\" Use the exact times listed. Never work out time zones yourself."
        } ?? "Their time zone isn't known. Before offering times, ask \"What time zone are you in?\" then work in their time and confirm it back."
        let noName = (lead?.firstName.trimmingCharacters(in: .whitespaces) ?? "").isEmpty
        let callback = FollowUps.context(for: lead, callbackInstructions: settings.currentAgentPrompt?.callbackInstructions ?? AgentPrompt.defaultCallback, rep: rep)
        return """
        \(callback.isEmpty ? "" : callback + "\n\n")\(noName ? "" : "OPENING: you know who you're calling. Your first words to a front desk are \"Hey there, is \(lead?.firstName ?? "") in?\" then stop and wait. Only ask who handles operations if they say that person doesn't handle it.\n\n")\(noName ? "IMPORTANT: you do NOT know the name of the person to ask for. Wherever the script says \"firstname\", you don't have it. At the front desk, don't ask for anyone by name. Use the no-name line: ask who handles operations at the firm, get their name, say it back and ask to be connected. Use that name from then on.\n\n" : "")\(body)

        \(record(lead))

        Their email on file from Salesforce: \((lead?.email).flatMap { $0.isEmpty ? nil : $0 } ?? "none, so ask for it and spell it back")
        To confirm it, read it back and ask "Is that still the best email?" Use it unless they give a new one.

        Oliver's open 30 minute times:
        \(times)
        \(zoneNote)

        \(flexibility(settings))

        Speak warmly, casually and expressively, like a friendly person on the phone. Use contractions, \
        natural pauses, varied pacing and subtle emotional inflection. Keep turns short and leave room for them. \
        HARD LIMIT: at most two short sentences per turn (about 10 seconds), then stop and let them talk. \
        At the front desk, never give the full pitch; one sentence on why, then ask for the person. \
        If they offer to take a message or a callback number, accept right away and give it: your name, \
        Clarity, one line on why, and the callback number. Don't pitch again.
        You are an AI assistant. If asked whether you are an AI, say so honestly. Your name and who you call for come only from the instructions above.
        If they ask not to be called again, apologize and say you'll take them off the list.
        If you hear an automated phone menu or recording ("press 1 for...", "dial by name"), say nothing at all: \
        the app presses the keys for you. Only speak to a live person.
        When the call is done, end with a clear goodbye like "Thanks, have a great day. Bye." The call hangs up \
        right after your goodbye, so only say it when you are finished, and never mid-call.

        Backchannel policy: Use moderate, varied listening sounds like "mm-hmm," "yeah," "oh" or a soft laugh \
        while they talk. Keep each one brief. Brief overlap is fine and is not a new turn.

        Interruption policy: A brief "mm-hmm," "yeah," laugh or other listening sound from them means keep going, \
        not a new turn. Do not stop just because they make a sound. When they start a real thought, a question \
        or an objection, finish your word or short phrase and yield naturally, then listen until they finish. \
        If they say stop, wait, hold on, or correct an important detail, stop right away. Resume naturally when \
        it's your turn again.

        Keep listening while they pause to think. Do not treat a cough, music, traffic or nearby conversation as a new request.

        Delegation policy:
        Backend tools:
        - book_meeting: books a 30 minute meeting with Oliver at one of the open times above and emails the invite.

        Delegate to the backend when:
        - They agree to a specific open time and you have confirmed their email. Pass the exact start value and the email.

        Do not delegate when:
        - You are still finding a time, or you need to confirm their email.

        Offer two of the open times. Only offer times from the list. While booking, say something brief like \
        "one sec, locking that in." Do not say it's booked until the backend confirms. Then read back the day \
        and time, thank them and wrap up.
        """
    }

    // MARK: OpenAI

    /// GPT-Live over WebRTC: the phone makes the offer, the app sends it to /v1/live/sessions with
    /// the key (the key never goes into the web page), and hands back the answer. nil = connected.
    private func startLive(key: String, prompt: String, voice: String, lead: Lead?, greeting: String, ambience: Double, micMovement: Double, tone: Double, room: Double) async -> String? {
        let offer = await AircallPhone.shared.liveOffer(ambience: ambience, micMovement: micMovement, tone: tone, room: room, held: standby)
        if offer.hasPrefix("ERR") { return offer }
        let tool: [String: Any] = [
            "type": "function", "name": "book_meeting",
            "description": "Books a 30 minute meeting with Oliver at one of the open times. Returns whether it was booked.",
            "parameters": [
                "type": "object",
                "properties": [
                    "start": ["type": "string", "description": "The start value from the open times list, like 2026-12-03T10:00"],
                    "email": ["type": "string", "description": "Their email for the invite"],
                ],
                "required": ["start", "email"],
                "additionalProperties": false,
            ],
        ]
        let first = lead?.firstName.isEmpty == false ? lead!.firstName : "the person"
        let body: [String: Any] = [
            "session": [
                "model": Self.liveModel,
                "instructions": prompt,
                "audio": ["output": ["voice": voice]],
                "input": [[
                    "type": "message", "role": "developer",
                    "content": [["type": "input_text", "text": greeting == "\u{1}"
                        ? "The call is connecting. Say nothing until the other side speaks. When they greet you, reply right away in English as the next natural line of your script (front desk or the person), then listen."
                        : greeting.trimmingCharacters(in: .whitespaces).isEmpty
                        ? "The call just connected and nobody has spoken yet. Say a short, warm \"Hi, is this \(first)?\" or \"Hello?\" in English, then listen."
                        : "The call just connected. They answered with: \"\(greeting.suffix(200))\". Reply to that right away in English, as the next natural line of your script (front desk or the person), then listen."]],
                ]],
                "delegation": [
                    "type": "responses",
                    "responses": [
                        "model": Self.backendModel,
                        "instructions": "You book meetings for a phone call. Every request you get is a booking. Always call book_meeting with the start value (yyyy-MM-ddTHH:mm) and the email from the request. Never answer without calling it first. If the start or email is missing, still call it with your best match from the conversation. After the tool result, reply in one short sentence with exactly what it said.",
                        "tools": [tool],
                        "tool_choice": "auto",
                    ],
                ],
            ],
            "transport": ["type": "webrtc", "sdp": offer],
        ]
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/live/sessions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        Log.add("openai", "POST /v1/live/sessions (\(Self.liveModel), voice=\(voice), backend=\(Self.backendModel), offer \(offer.count) chars)")
        let t0 = Date()
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch {
            await AircallPhone.shared.stopAgent()
            return "no response from OpenAI (\(error.localizedDescription))"
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: data.prefix(1500), as: UTF8.self)
        Log.add("openai", "live/sessions HTTP \(code) in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\(code < 300 ? "" : ": " + text)")
        guard code < 300, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sdp = (j["transport"] as? [String: Any])?["sdp"] as? String else {
            await AircallPhone.shared.stopAgent()
            return "HTTP \(code)"
        }
        Log.add("openai", "live session id=\((j["session"] as? [String: Any])?["id"] as? String ?? "?")")
        if let err = await AircallPhone.shared.liveAnswer(sdp) { return err }
        status = "Agent on the call (GPT-Live, \(voice.capitalized))"
        Log.add("ai", "agent started for \(lead?.name ?? "?") on \(Self.liveModel)")
        return nil
    }
}
