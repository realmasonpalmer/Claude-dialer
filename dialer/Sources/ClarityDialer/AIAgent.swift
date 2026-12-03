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
    private(set) var status = ""
    private var lead: Lead?

    nonisolated static let model = "gpt-live-1.1"
    /// Used if OpenAI turns down the main model name.
    nonisolated static let backupModel = "gpt-realtime"
    nonisolated static let voices = ["cedar", "marin", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]

    /// Someone picked up: start talking.
    func start(lead: Lead?, settings: OutboundSettings, script: String, force: Bool = false) {
        Log.add("ai", "pickup seen: checkbox=\(settings.useAIAgent) force=\(force) alreadyOn=\(active)")
        guard settings.useAIAgent || force else { return }
        guard !active else { Log.add("ai", "already running: not starting twice"); return }
        guard let key = Keychain.read(.openai) else { status = "Add your OpenAI key in Settings (⌘,)"; Log.add("ai", "no OpenAI key saved"); return }
        self.lead = lead
        active = true
        status = "Agent starting…"
        let slots = OliverCalendar.shared.slots.prefix(12).map(\.start)
        let prompt = Self.instructions(settings: settings, lead: lead, script: script, slots: Array(slots))
        Log.add("ai", "instructions: \(prompt.count) characters, \(slots.count) open times, voice=\(settings.agentVoice), model=\(Self.model)")
        Task {
            do {
                let voice = Self.voices.contains(settings.agentVoice) ? settings.agentVoice : "cedar"
                await Self.probeLive(key: key, instructions: prompt, voice: settings.agentVoice)
                var lastError = ""
                for model in [Self.model, Self.backupModel] {
                    let t0 = Date()
                    Log.add("openai", "asking OpenAI for a short-lived key (\(model))")
                    let secret: String
                    do { secret = try await Self.clientSecret(key: key, instructions: prompt, voice: voice, model: model) } catch {
                        lastError = error.localizedDescription
                        if lastError.contains("model") { Log.add("openai", "\(model) turned down: trying the next one"); continue }
                        throw error
                    }
                    Log.add("openai", "got the short-lived key in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s (\(secret.prefix(6))…)")
                    guard let err = await AircallPhone.shared.startAgent(key: secret, url: "https://api.openai.com/v1/realtime/calls") else {
                        status = "Agent on the call (\(model))"
                        Log.add("ai", "agent started for \(lead?.name ?? "?") on \(model)")
                        return
                    }
                    lastError = err
                    if err.contains("invalid_model") || err.contains("not supported in realtime") {
                        Log.add("openai", "\(model) not allowed for live calls: trying the next one")
                        continue
                    }
                    break
                }
                fail(lastError)
            } catch { fail(error.localizedDescription) }
        }
    }

    /// The rep takes over (or the call ended).
    func stop() {
        guard active else { return }
        active = false
        status = ""
        Task { await AircallPhone.shared.stopAgent() }
        Log.add("ai", "agent stopped")
    }

    private func fail(_ why: String) {
        active = false
        status = "Agent couldn't start. You're on."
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
        let email = (json["email"] as? String) ?? lead?.email ?? ""
        status = "Booking on Calendly…"
        let say = DateFormatter(); say.dateFormat = "EEE MMM d, h:mm a"
        let r: String
        if let why = await CalendlyBooker.shared.book(start: start, name: lead?.name ?? "", email: email) {
            Log.add("ai", "calendly failed: \(why)")
            r = "Couldn't book (\(why)). Tell them Oliver will email to confirm."
            NSSound(named: "Basso")?.play()
        } else {
            r = "Booked \(say.string(from: start)). Calendly is emailing the invite to \(email)."
            NSSound(named: "Glass")?.play()
        }
        status = r.hasPrefix("Booked") ? "📅 \(r)" : "⚠️ \(r) Send the invite yourself."
        Log.add("ai", "book_meeting \(s) \(email): \(r)")
        return r
    }

    // MARK: Prompt

    nonisolated static func instructions(settings: OutboundSettings, lead: Lead?, script: String, slots: [Date]) -> String {
        let body = Merge.fill(settings.agentPrompt.replacingOccurrences(of: "{{Script}}", with: script, options: .caseInsensitive),
                              lead: lead, rep: settings.repName)
        let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd'T'HH:mm"
        let say = DateFormatter(); say.dateFormat = "EEEE MMM d, h:mm a"
        let times = slots.isEmpty ? "(none found: offer to have Oliver email times)"
            : slots.map { "- \(say.string(from: $0)) (start: \(iso.string(from: $0)))" }.joined(separator: "\n")
        return """
        \(body)

        Oliver's open 30 minute times (\(TimeZone.current.identifier)):
        \(times)

        Rules:
        - You are an AI assistant calling for Clarity. If asked, say so honestly.
        - Talk like a real person: short, warm, one question at a time. Let them talk.
        - Offer two of the open times. When they pick one, confirm their email, say \"one sec, locking that in\", then call book_meeting.
        - Only book a time from the list. After booking, read back the day and time, thank them and wrap up.
        - If they ask to stop calling, apologize and say you'll take them off the list.
        """
    }

    // MARK: OpenAI

    /// Asks the Live API (gpt-live-1.1) for a session and logs exactly what comes back, so we
    /// learn its format. Doesn't affect the call.
    nonisolated static func probeLive(key: String, instructions: String, voice: String) async {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/live/sessions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": "gpt-live-1.1", "instructions": "test", "voice": voice])
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            await Log.add("openai", "LIVE API probe /v1/live/sessions HTTP \(code): \(String(decoding: data.prefix(1500), as: UTF8.self))")
        } catch {
            await Log.add("openai", "LIVE API probe failed: \(error.localizedDescription)")
        }
    }

    nonisolated static func clientSecret(key: String, instructions: String, voice: String, model: String) async throws -> String {
        let tool: [String: Any] = [
            "type": "function", "name": "book_meeting",
            "description": "Books a 30 minute meeting with Oliver at one of the open times.",
            "parameters": [
                "type": "object",
                "properties": [
                    "start": ["type": "string", "description": "The start value from the open times list, like 2026-12-03T10:00"],
                    "email": ["type": "string", "description": "Their email for the invite"],
                ],
                "required": ["start", "email"],
            ],
        ]
        let body: [String: Any] = ["session": [
            "type": "realtime", "model": model, "instructions": instructions,
            "audio": ["output": ["voice": voice]], "tools": [tool],
        ]]
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/realtime/client_secrets")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        await Log.add("openai", "client_secrets (\(model)) HTTP \(code)\(code == 200 ? "" : ": " + String(decoding: data.prefix(400), as: UTF8.self))")
        guard code == 200, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = (j["value"] as? String) ?? ((j["client_secret"] as? [String: Any])?["value"] as? String) else {
            throw NSError(domain: "OpenAI", code: code, userInfo: [NSLocalizedDescriptionKey: "OpenAI \(code): \(String(decoding: data.prefix(300), as: UTF8.self))"])
        }
        return v
    }
}
