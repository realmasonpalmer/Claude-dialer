import Foundation
import Observation

/// The Help me button. Sends the whole call so far to Claude Opus and shows one thing to say
/// right now to move the call toward a meeting. Runs only when the rep presses the button.
@Observable @MainActor
final class CallCoach {
    static let shared = CallCoach()

    enum Status: Equatable { case idle, thinking, done, failed(String) }

    private(set) var status: Status = .idle
    /// The words to say (streams in as Claude writes them).
    private(set) var say = ""
    /// One short line on why.
    private(set) var why = ""
    private var task: Task<Void, Never>?

    var isThinking: Bool { status == .thinking }
    var hasCard: Bool { status != .idle }

    /// A new call: clear the last answer.
    func clear() {
        task?.cancel()
        task = nil
        status = .idle
        say = ""
        why = ""
    }

    func help(lead: Lead?, script: String, rep: String, transcript: String) {
        task?.cancel()
        say = ""
        why = ""
        guard let key = Keychain.read(.anthropic) else {
            status = .failed("Add your Anthropic API key in Settings (⌘,) to use Help me.")
            return
        }
        status = .thinking
        let prompt = Self.prompt(lead: lead, script: script, rep: rep, transcript: transcript)
        Log.add("coach", "help pressed: sending \(transcript.count) characters of transcript to Opus")
        let started = Date()
        task = Task { [weak self] in
            do {
                try await Self.stream(prompt: prompt, key: key) { text in self?.show(text) }
                guard let self, !Task.isCancelled else { return }
                if say.isEmpty { status = .failed("The coach came back empty. Press Help me again.") } else { status = .done }
                Log.add("coach", "answer in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            } catch {
                guard let self, !Task.isCancelled else { return }
                Log.add("coach", "failed: \(error.localizedDescription)")
                status = .failed("The coach couldn't answer (\(error.localizedDescription)). Press Help me again.")
            }
        }
    }

    /// Splits Claude's text ("SAY: ... WHY: ...") into the two parts as it streams in.
    private func show(_ text: String) {
        let parts = Self.parse(text)
        say = parts.say
        why = parts.why
    }

    nonisolated static func parse(_ text: String) -> (say: String, why: String) {
        var body = text
        if let r = body.range(of: "SAY:") { body = String(body[r.upperBound...]) }
        var why = ""
        // One line only.
        if let nl = body.trimmingCharacters(in: .whitespacesAndNewlines).firstIndex(of: "\n") {
            body = String(body.trimmingCharacters(in: .whitespacesAndNewlines)[..<nl])
        }
        if let r = body.range(of: "WHY:") {
            why = String(body[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            body = String(body[..<r.lowerBound])
        }
        return (body.trimmingCharacters(in: .whitespacesAndNewlines), why)
    }

    // MARK: Prompt

    nonisolated static let system = """
    You are an elite cold-call coach listening to a live call, whispering in the rep's ear. The rep \
    tapped you because they need a nudge right now. The one goal of the call is a booked meeting.

    Read the whole call and decide the single best next move to steer it toward a meeting from \
    where it is right now. Think about the whole arc, not only the last line: what they care about, \
    what's been tried, how warm they are, and whether it's time to ask.

    Reply with one whisper: the move, plus at most a few key words to say. Like a coach in an earpiece.
    Examples of the style:
    Ask for the meeting. "Tuesday at 2 or Thursday at 10?"
    Acknowledge, then ask: "What would make 15 minutes worth it?"
    Dig in: "What happens if reps keep doing it by hand?"
    Lock it in. Get their email for the invite.
    Get the name of who owns sales ops.
    Mirror "too busy", then go quiet.
    Exit warm. Ask when to circle back.

    Rules:
    - One line, 15 words or fewer. No labels, no explanation, no feedback on the call.
    - Plain words. Glanceable. The rep should not have to think.
    - Quoted words are for saying out loud, short and natural.
    - The transcript is rough live speech recognition. Work out what was really meant.
    - Only use facts from the script and the call.
    """

    nonisolated static func prompt(lead: Lead?, script: String, rep: String, transcript: String) -> String {
        var who: [String] = []
        if let lead {
            who.append("Name: \(lead.name)")
            if !lead.title.isEmpty { who.append("Title: \(lead.title)") }
            if !lead.company.isEmpty { who.append("Company: \(lead.company)") }
            let place = [lead.city, lead.state].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            if !place.isEmpty { who.append("Location: \(place)") }
        }
        let call = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        <rep>\(rep.isEmpty ? "the rep" : rep)</rep>

        <person_being_called>
        \(who.isEmpty ? "Unknown" : who.joined(separator: "\n"))
        </person_being_called>

        <call_script>
        \(script.isEmpty ? "(no script loaded)" : script)
        </call_script>

        <call_so_far>
        \(call.isEmpty ? "(nothing transcribed yet: the call just started, or the words didn't come through)" : call)
        </call_so_far>

        Whisper the next move.
        """
    }

    // MARK: Claude

    /// Streams Claude's answer, calling `onText` with everything written so far.
    /// Tries fast mode first; if that request is refused, sends a plain one.
    static func stream(prompt: String, key: String, onText: @escaping @MainActor (String) -> Void) async throws {
        do {
            try await send(prompt: prompt, key: key, fast: true, onText: onText)
        } catch CoachError.rejected(let code) {
            Log.add("coach", "fast request refused (\(code)): retrying at normal speed")
            try await send(prompt: prompt, key: key, fast: false, onText: onText)
        }
    }

    enum CoachError: LocalizedError {
        case rejected(Int)
        case refused
        var errorDescription: String? {
            switch self {
            case .rejected(let code): return "error \(code)"
            case .refused: return "Claude declined"
            }
        }
    }

    private static func send(prompt: String, key: String, fast: Bool, onText: @escaping @MainActor (String) -> Void) async throws {
        var body: [String: Any] = [
            "model": "claude-opus-5-5",
            "max_tokens": 2000,
            "stream": true,
            // Low effort keeps the answer coming in a few seconds while the prospect waits.
            "output_config": ["effort": "low"],
            "system": system,
            "messages": [["role": "user", "content": prompt]],
        ]
        if fast {
            body["speed"] = "fast"
            body["fallbacks"] = "default"
        }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if fast { req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var detail = ""
            for try await line in bytes.lines { detail += line; if detail.count > 400 { break } }
            Log.add("coach", "HTTP \(code): \(detail.prefix(300))")
            throw CoachError.rejected(code)
        }
        var text = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = json["type"] as? String else { continue }
            switch type {
            case "content_block_delta":
                if let delta = json["delta"] as? [String: Any], (delta["type"] as? String) == "text_delta",
                   let piece = delta["text"] as? String {
                    text += piece
                    let snapshot = text
                    onText(snapshot)
                }
            case "message_delta":
                if let d = json["delta"] as? [String: Any], (d["stop_reason"] as? String) == "refusal" { throw CoachError.refused }
            case "error":
                let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "stream error"
                Log.add("coach", "stream error: \(msg)")
                throw CoachError.rejected(0)
            default:
                break
            }
        }
    }
}
