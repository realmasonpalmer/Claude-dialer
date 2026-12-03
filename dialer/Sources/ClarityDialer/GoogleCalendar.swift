import CryptoKit
import Foundation

/// Books meetings straight onto Oliver's Google Calendar (the rep signs in once with an account
/// that can edit it). Google emails the invite, with a Google Meet link, to the prospect.
enum GoogleCalendar {
    static let calendarID = "oliver@clarityconsulting.io"
    static var isConnected: Bool { Keychain.read(.googleRefresh) != nil }
    /// Google said this account can add events to Oliver's calendar (from the last access check).
    static var canBook: Bool {
        get { isConnected && UserDefaults.standard.bool(forKey: "googleCanBook") }
        set { UserDefaults.standard.set(newValue, forKey: "googleCanBook") }
    }

    struct GError: LocalizedError { let message: String; var errorDescription: String? { message } }

    @MainActor
    static func signIn(clientID: String, secret: String) async throws {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URL
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: LoopbackLogin.redirectURI),
            .init(name: "scope", value: "https://www.googleapis.com/auth/calendar.events https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.freebusy https://www.googleapis.com/auth/gmail.compose"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        let callback = try await LoopbackLogin.run(url: c.url!)
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let code = items.first(where: { $0.name == "code" })?.value else {
            throw GError(message: "Google didn't finish the sign-in (\(items.first(where: { $0.name == "error" })?.value ?? "no code")).")
        }
        let t = try await token([
            "grant_type": "authorization_code", "code": code, "client_id": clientID, "client_secret": secret,
            "redirect_uri": LoopbackLogin.redirectURI, "code_verifier": verifier,
        ])
        guard let refresh = t["refresh_token"] as? String else { throw GError(message: "Google gave no long-term sign-in. Try again.") }
        Keychain.save(clientID, for: .googleClientID)
        Keychain.save(secret, for: .googleSecret)
        Keychain.save(refresh, for: .googleRefresh)
        Log.add("google", "signed in to Google Calendar")
    }

    static func signOut() { for k in [Keychain.Key.googleRefresh] { Keychain.save(nil, for: k) } }

    private static func token(_ form: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: ok) ?? "")" }.joined(separator: "&").data(using: .utf8)
        let (d, r) = try await URLSession.shared.data(for: req)
        let j = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            throw GError(message: "Google sign-in failed: \((j["error_description"] as? String) ?? (j["error"] as? String) ?? "unknown")")
        }
        return j
    }

    private static func accessToken() async throws -> String {
        guard let refresh = Keychain.read(.googleRefresh), let id = Keychain.read(.googleClientID), let secret = Keychain.read(.googleSecret) else {
            throw GError(message: "Connect Google Calendar in Settings.")
        }
        let t = try await token(["grant_type": "refresh_token", "refresh_token": refresh, "client_id": id, "client_secret": secret])
        guard let a = t["access_token"] as? String else { throw GError(message: "Google gave no access token.") }
        return a
    }

    /// A plain email from the signed-in Google account: sent now, or saved as a Gmail draft.
    /// Needs the Gmail permission: sign in to Google again in Settings once after updating.
    static func email(to: String, subject: String, body: String, sendNow: Bool) async throws {
        let token = try await accessToken()
        let mime = "To: \(to)\r\nSubject: \(subject)\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n\(body)"
        let raw = Data(mime.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let url = sendNow ? "https://gmail.googleapis.com/gmail/v1/users/me/messages/send" : "https://gmail.googleapis.com/gmail/v1/users/me/drafts"
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = sendNow ? ["raw": raw] : ["message": ["raw": raw]]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, r) = try await URLSession.shared.data(for: req)
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            let why = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw GError(message: why.contains("insufficient") || why.contains("PERMISSION")
                ? "Gmail needs permission: sign in to Google again in Settings." : "Gmail error: \(why)")
        }
    }

    /// Oliver's busy times, live from Google (includes invites he hasn't answered yet).
    static func busy(from: Date, to: Date) async throws -> [DateInterval] {
        let token = try await accessToken()
        let iso = ISO8601DateFormatter()
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/freeBusy")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "timeMin": iso.string(from: from), "timeMax": iso.string(from: to), "items": [["id": calendarID]],
        ])
        let (d, r) = try await URLSession.shared.data(for: req)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        let j = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        guard code == 200, let cal = (j["calendars"] as? [String: Any])?[calendarID] as? [String: Any] else {
            throw GError(message: "freeBusy HTTP \(code): \(String(decoding: d.prefix(300), as: UTF8.self))")
        }
        if let errs = cal["errors"] as? [[String: Any]], !errs.isEmpty { throw GError(message: "freeBusy: \(errs)") }
        return ((cal["busy"] as? [[String: Any]]) ?? []).compactMap { b in
            guard let s = (b["start"] as? String).flatMap(iso.date), let e = (b["end"] as? String).flatMap(iso.date), e > s else { return nil }
            return DateInterval(start: s, end: e)
        }
    }

    /// Checks the signed-in account can add events to Oliver's calendar. Returns a short line for Settings.
    static func checkAccess() async -> String {
        do {
            let token = try await accessToken()
            let cal = calendarID.replacingOccurrences(of: "@", with: "%40")
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList/\(cal)")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            let j = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
            await Log.add("google", "access check HTTP \(code): role=\(j["accessRole"] as? String ?? "?")\(code == 200 ? "" : " " + String(decoding: d.prefix(300), as: UTF8.self))")
            if code == 403 || code == 401 {
                // Older sign-in without the calendar-list permission: check by reading one of Oliver's events instead.
                var r2 = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/calendars/\(cal)/events?maxResults=1")!)
                r2.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (d2, x2) = try await URLSession.shared.data(for: r2)
                let c2 = (x2 as? HTTPURLResponse)?.statusCode ?? 0
                await Log.add("google", "events check HTTP \(c2)\(c2 == 200 ? "" : " " + String(decoding: d2.prefix(300), as: UTF8.self))")
                if c2 == 200 { return "✓ Connected to \(calendarID). Click Sign in again once to allow live free times." }
                return "Google refused (HTTP \(c2)). See [google] in Live log."
            }
            if code == 404 { return "This account doesn't have Oliver's calendar added. Add it in Google Calendar first." }
            guard code == 200 else { return "Couldn't check (HTTP \(code)). Try Sign in again." }
            switch j["accessRole"] as? String {
            case "owner", "writer": canBook = true; return "✓ Can book on \(calendarID)"
            case let role?: canBook = false; return "Only \(role) access to \(calendarID). Ask Oliver for \"Make changes to events.\""
            default: return "Couldn't read your access level."
            }
        } catch { return error.localizedDescription }
    }

    /// nil = booked (Google emails the invite). Otherwise why not.
    /// onOliver: put it straight on his calendar (needs edit access). Otherwise it goes on the
    /// signed-in rep's own calendar with Oliver and the prospect invited.
    /// Always invites the prospect and mason@. Oliver too, unless the event is already on his calendar.
    static func attendees(email: String, onOliver: Bool) -> [[String: String]] {
        var seen = Set<String>(), out: [[String: String]] = []
        let list = [email] + (onOliver ? [] : [calendarID]) + ["mason@clarityconsulting.io"]
        for e in list where !e.isEmpty && seen.insert(e.lowercased()).inserted { out.append(["email": e]) }
        return out
    }

    static func book(start: Date, minutes: Int, title: String, notes: String, email: String, onOliver: Bool) async -> String? {
        do {
            let token = try await accessToken()
            let iso = ISO8601DateFormatter()
            let body: [String: Any] = [
                "summary": title,
                "description": notes,
                "start": ["dateTime": iso.string(from: start)],
                "end": ["dateTime": iso.string(from: start.addingTimeInterval(Double(minutes * 60)))],
                "attendees": attendees(email: email, onOliver: onOliver),
                "conferenceData": ["createRequest": ["requestId": UUID().uuidString, "conferenceSolutionKey": ["type": "hangoutsMeet"]]],
            ]
            let target = onOliver ? calendarID : "primary"
            let cal = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "@"))) ?? target
            await Log.add("google", "booking on \(onOliver ? "Oliver's calendar" : "your calendar, inviting Oliver") for \(email)")
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/calendars/\(cal)/events?sendUpdates=all&conferenceDataVersion=1")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            await Log.add("google", "create event HTTP \(code)\(code == 200 ? "" : ": " + String(decoding: d.prefix(400), as: UTF8.self))")
            return code == 200 ? nil : "Google said HTTP \(code)"
        } catch {
            await Log.add("google", "booking failed: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }
}
