import Foundation
import WebKit

/// Books a meeting on Oliver's Calendly with plain clicks in a hidden browser window, so Calendly
/// sends the real invite. Used by the AI agent's book_meeting tool. No AI here: fixed steps.
@MainActor
final class CalendlyBooker {
    static let shared = CalendlyBooker()

    /// The Calendly event link (one meeting type, like https://calendly.com/clarity_consulting/30min).
    var eventURL: String { (UserDefaults.standard.string(forKey: "calendlyEventURL") ?? "").trimmingCharacters(in: .whitespaces) }

    private lazy var web: WKWebView = {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default()
        let v = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 900), configuration: c)
        v.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        return v
    }()

    /// Open times read from inside a Calendly page, the way its own booking page asks.
    func timesInPage(_ link: String) async throws -> [Date] {
        guard let u = URL(string: link), u.pathComponents.count >= 3 else { throw URLError(.badURL) }
        web.load(URLRequest(url: u))
        for _ in 0..<30 where web.isLoading { try? await Task.sleep(nanoseconds: 300_000_000) }
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let js = """
        const l = await (await fetch('/api/booking/event_types/lookup?event_type_slug=' + s + '&profile_slug=' + p)).json();
        if (!l.uuid) return JSON.stringify({ error: 'no meeting found: ' + JSON.stringify(l).slice(0, 200) });
        const r = await fetch('/api/booking/event_types/' + l.uuid + '/calendar/range?timezone=' + encodeURIComponent(tz) + '&diagnostics=false&range_start=' + a + '&range_end=' + b);
        return JSON.stringify(await r.json());
        """
        let raw = try await web.callAsyncJavaScript(js, arguments: [
            "p": u.pathComponents[1], "s": u.pathComponents[2], "tz": TimeZone.current.identifier,
            "a": day.string(from: Date()), "b": day.string(from: Date().addingTimeInterval(9 * 86400)),
        ], contentWorld: .page) as? String ?? ""
        guard let j = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        if let e = j["error"] as? String { throw NSError(domain: "Calendly", code: 0, userInfo: [NSLocalizedDescriptionKey: e]) }
        return OliverCalendar.parseSpots(j)
    }

    /// nil = booked. Otherwise why not.
    func book(start: Date, name: String, email: String) async -> String? {
        guard !eventURL.isEmpty else { return "no Calendly event link in Settings" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        var c = URLComponents(string: eventURL.hasSuffix("/") ? eventURL + f.string(from: start) : eventURL + "/" + f.string(from: start))
        c?.queryItems = [URLQueryItem(name: "name", value: name), URLQueryItem(name: "email", value: email)]
        guard let url = c?.url else { return "bad Calendly link" }
        Log.add("ai", "calendly: opening \(url.absoluteString)")
        web.load(URLRequest(url: url))
        var clicked = false
        for _ in 0..<40 { // up to 20 seconds
            try? await Task.sleep(nanoseconds: 500_000_000)
            let r = (try? await web.callAsyncJavaScript(Self.step, arguments: ["n": name, "e": email, "clicked": clicked], contentWorld: .page) as? String) ?? ""
            switch r {
            case "done": return nil
            case "taken": return "that time was just taken"
            case "clicked": clicked = true
            default: break
            }
        }
        return clicked ? "Calendly didn't confirm in time" : "Calendly's page didn't load the form"
    }

    /// One pass over the page: fill the form, click Schedule, or spot the confirmation.
    private static let step = """
    var t = (document.body && document.body.innerText || '').toLowerCase();
    if (location.href.indexOf('/invitees/') >= 0 || t.indexOf('you are scheduled') >= 0 || t.indexOf('confirmed') >= 0 && clicked) return 'done';
    if (t.indexOf('no longer available') >= 0 || t.indexOf('not available') >= 0 && !clicked) return 'taken';
    if (clicked) return 'waiting';
    function set(el, v) {
      if (!el || el.value) return;
      var s = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set; s.call(el, v);
      el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
    }
    set(document.querySelector('input[name="full_name"], input[name="name"]'), n);
    set(document.querySelector('input[type="email"], input[name="email"]'), e);
    var b = document.querySelector('button[type="submit"]');
    if (!b) return 'loading';
    b.click();
    return 'clicked';
    """
}
