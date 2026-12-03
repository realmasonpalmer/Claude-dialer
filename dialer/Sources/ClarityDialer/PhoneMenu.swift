import Foundation

/// AI calls that reach an automated phone menu: the AI never talks to it. The app listens to the
/// menu, Claude picks the key that gets to the person (or a real human), the app presses it with
/// keypad tones, then listens again. A live person answering starts the AI as usual.
@MainActor
enum PhoneMenu {
    struct Choice: Decodable {
        var action: String   // press / wait / hang_up
        var keys: String     // digits, * or #, like "2" or "0" or "5462#"
        var why: String
    }

    /// Asks Claude which keys to press for this menu.
    static func choose(menu: String, lead: Lead, tried: [String]) async throws -> Choice {
        guard let key = Keychain.read(.anthropic) else { throw URLError(.userAuthenticationRequired) }
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["press", "wait", "hang_up"]],
                "keys": ["type": "string"],
                "why": ["type": "string"],
            ],
            "required": ["action", "keys", "why"],
            "additionalProperties": false,
        ]
        let f = FollowUps.get(lead.id)
        let target = [lead.name, lead.title].filter { !$0.isEmpty }.joined(separator: ", ")
        let user = """
        We are trying to reach: \(target.isEmpty ? "whoever runs operations" : target) at \(lead.company).
        \(f?.directLine.isEmpty == false ? "Known direct line or extension: \(f!.directLine)\n" : "")\
        Keys already pressed on this call: \(tried.isEmpty ? "none" : tried.joined(separator: ", "))

        What the phone menu has said so far:
        "\(menu)"
        """
        let system = """
        You navigate automated phone menus to reach a live person. Pick the next keys to press.
        - Best: the person's extension if known, or dial-by-name (letters on the keypad, last name first unless the menu says otherwise, \
        usually 3 or 4 letters then # if the menu says so).
        - Next best: the operator, receptionist or front desk (often 0), or "all other inquiries", or new clients / intake for a law firm.
        - Never pick billing, payments, existing case, Spanish, or directory listings you'd have to read through.
        - "wait" if the menu hasn't finished listing options yet and nothing useful has been offered, or it says to stay on the line.
        - "hang_up" only if there's no way to reach a person (closed, mailbox only) or the same menu has repeated after 3 tries.
        - keys: only 0-9, * and #. Empty unless action is press.
        """
        let body: [String: Any] = [
            "model": "claude-opus-5-5",
            "max_tokens": 1000,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["stop_reason"] as? String) != "refusal",
              let text = ((json["content"] as? [[String: Any]]) ?? []).last(where: { ($0["type"] as? String) == "text" })?["text"] as? String
        else { throw URLError(.badServerResponse) }
        var c = try JSONDecoder().decode(Choice.self, from: Data(text.utf8))
        c.keys = c.keys.filter { "0123456789*#".contains($0) }
        return c
    }
}
