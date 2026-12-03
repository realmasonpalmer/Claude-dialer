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

    /// The full instructions the AI was given, so a grader can tie results to the script version.
    func setPrompt(_ text: String) { prompt = text }
    private var ending: Task<Void, Never>?

    func begin(lead: Lead?, settings: OutboundSettings = OutboundSettings()) {
        if started != nil { save() }
        self.settings = settings
        ending?.cancel(); ending = nil
        self.lead = lead; started = Date(); lines = []; booked = nil; prompt = ""
    }

    /// Called from Log for every line while a call is being recorded.
    func capture(_ entry: String) {
        guard started != nil else { return }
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
    func discard() { ending?.cancel(); started = nil; lines = [] }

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

        TRANSCRIPT
        \(lines.isEmpty ? "(no transcript captured)" : lines.joined(separator: "\n"))

        INSTRUCTIONS THE AI WAS GIVEN
        \(prompt)

        """
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("\(f.string(from: start)) \(safe).txt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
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
