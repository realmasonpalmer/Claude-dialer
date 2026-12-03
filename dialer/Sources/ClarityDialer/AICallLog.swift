import AppKit
import Foundation

/// Saves every AI agent call as a text file: who, when, how long, the back-and-forth and
/// whether it booked. Files live in ~/Documents/Clarity Dialer/AI Calls/.
@MainActor
final class AICallLog {
    static let shared = AICallLog()
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Clarity Dialer/AI Calls")
    private var lead: Lead?
    private var started: Date?
    private var lines: [String] = []
    private var booked: String?
    private var prompt = ""
    private var settings = OutboundSettings()
    /// Every app log line during the call, with its time (gate, audio, OpenAI, Salesforce...).
    private var events: [(Date, String)] = []
    /// The last saved file and when: follow-up results that land after saving are added to it.
    private var lastFile: URL?
    private var lastSaved = Date.distantPast

    /// The full instructions the AI was given, so a grader can tie results to the script version.
    func setPrompt(_ text: String) { prompt = text }
    private var ending: Task<Void, Never>?

    func begin(lead: Lead?, settings: OutboundSettings = OutboundSettings()) {
        if started != nil { save() }
        self.settings = settings
        ending?.cancel(); ending = nil
        self.lead = lead; started = Date(); lines = []; booked = nil; prompt = ""; events = []
    }

    /// Called from Log for every line while a call is being recorded.
    func capture(_ entry: String) {
        // Follow-up results (Salesforce, callback, email) arrive after the file is saved.
        if started == nil {
            if entry.hasPrefix("[followup] ") || entry.hasPrefix("[google] "), let f = lastFile, Date().timeIntervalSince(lastSaved) < 180,
               let h = try? FileHandle(forWritingTo: f), let d = "\(Self.clock.string(from: Date()))  \(entry)\n".data(using: .utf8) {
                h.seekToEndOfFile(); h.write(d); try? h.close()
            }
            return
        }
        if !entry.hasPrefix("[stats] "), !entry.hasPrefix("[outlevel] ") { events.append((Date(), entry)) }
        let time = Date().formatted(date: .omitted, time: .standard)
        if entry.hasPrefix("[aicall] ") {
            lines.append("\(time)  \(entry.dropFirst(9))")
        } else if entry.hasPrefix("[ai] book_meeting ") {
            booked = String(entry.dropFirst(18))
            lines.append("\(time)  [booking] \(booked!)")
        } else if entry.hasPrefix("[google] ") || entry.hasPrefix("[ai] agent error") || entry.hasPrefix("[ai] take over") {
            lines.append("\(time)  \(entry)")
        }
    }

    /// Standby that never reached a person (voicemail, menu, you took it): no record, no follow-up.
    func discard() { ending?.cancel(); started = nil; lines = []; events = [] }

    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    /// Seconds from the first event matching `a` to the first matching `b` after it.
    private func gap(_ a: String, _ b: String) -> String {
        guard let s = events.first(where: { $0.1.contains(a) })?.0,
              let e = events.first(where: { $0.0 >= s && $0.1.contains(b) })?.0 else { return "n/a" }
        return String(format: "%.2f s", e.timeIntervalSince(s))
    }

    private func settingsText() -> String {
        let s = settings, p = s.currentAgentPrompt
        var dump = ""
        if let data = try? JSONEncoder().encode(s), var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            obj["agentPrompts"] = nil
            if let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) { dump = String(decoding: pretty, as: UTF8.self) }
        }
        return """
        Instruction set: \(p?.name ?? "Default")
        AI name: \(AIAgent.callerName(s) ?? "none given")
        Voice: \(s.currentVoice)
        Model: \(AIAgent.liveModel) (booking helper: \(AIAgent.backendModel))
        Research first: \(p?.researchFirst == true ? "yes" : "no")
        Callback instructions: \(p?.callbackInstructions ?? "")
        Office ambience: \(s.officeAmbience ? "on, \(Int(s.ambiencePct))%" : "off")
        Mic movement: \(s.micMovement)   Tone wander: \(Int(s.tonePct))%   Room echo: \(Int(s.roomPct))%
        Script adherence \(Int(s.scriptAdherence))%, wording flex \(Int(s.wordingFlex))%, improvisation \(Int(s.improvisation))%, repetition avoid \(Int(s.repetitionAvoid))%, off topic \(Int(s.offTopic))%
        AI follow-up: \(s.aiFollowUp ? "on" : "off"), email: \(s.followUpEmail)
        Voicemail drop: \(s.voicemailDrop ? "on" : "off"), call twice: \(s.callTwice ? "on" : "off")
        App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))

        All settings:
        \(dump)
        """
    }

    /// The last spoken words arrive a moment after the call ends, so wait before saving.
    func endSoon() {
        guard started != nil else { return }
        ending?.cancel()
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func save() {
        guard let start = started else { return }
        started = nil
        let mins = Int(Date().timeIntervalSince(start) / 60), secs = Int(Date().timeIntervalSince(start)) % 60
        let name = lead?.name ?? "Unknown"
        let text = """
        AI call: \(name)\(lead?.company.isEmpty == false ? " at \(lead!.company)" : "")
        When: \(start.formatted(date: .abbreviated, time: .shortened))
        Length: \(mins)m \(secs)s
        Phone: \(lead?.phone ?? lead?.mobile ?? "")
        Email: \(lead?.email ?? "")
        Booked: \(booked ?? "no")
        Title: \(lead?.title ?? "")   Status: \(lead?.status ?? "")   State: \(lead?.state ?? "")   Zone: \(lead?.zone.map { "\($0)" } ?? "")

        TIMING
        Gate opened -> person detected: \(gap("gate: listening", "gate: human"))
        Person detected -> AI on the call: \(gap("gate: human", "standby over"))\(events.contains { $0.1.contains("standby over") } ? "" : " (not on standby: \(gap("gate: human", "agent started")) to connect)")
        Person detected -> AI's first words: \(gap("gate: human", "output_transcript.delta"))
        Why the AI started: \(events.first { $0.1.contains("gate: human") }.map { String($0.1.dropFirst(5)) } ?? "n/a")

        SETTINGS
        \(settingsText())

        TRANSCRIPT
        \(lines.isEmpty ? "(no transcript captured)" : lines.joined(separator: "\n"))

        INSTRUCTIONS THE AI WAS GIVEN
        \(prompt)

        EVENT LOG (everything the app did during the call)
        \(events.map { "\(Self.clock.string(from: $0.0))  \($0.1)" }.joined(separator: "\n"))

        FOLLOW-UP (added when it finishes)

        """
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("\(f.string(from: start)) \(safe).txt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            lastFile = url; lastSaved = Date(); events = []
            Log.add("ai", "call saved to AI Calls/\(url.lastPathComponent)")
            if let lead, settings.aiFollowUp { FollowUps.process(lead: lead, transcript: lines.joined(separator: "\n"), booked: booked, settings: settings) }
        } catch {
            Log.add("ai", "couldn't save the call record: \(error.localizedDescription)")
        }
        lines = []; lead = nil
    }

    func reveal() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}
