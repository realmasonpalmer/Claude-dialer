import Foundation

/// Research before a call: finds the person to ask for at the firm. Claude searches the web and reads
/// the firm's site (a few cents a firm). Without an Anthropic key, a free reader scans the site for titles.
enum WebsiteReader {
    struct Found: Codable, Equatable, Sendable {
        var firstName: String
        var fullName: String
        var title: String
        var source: String
    }

    /// Best titles first. The first match on the site wins.
    static let titles = [
        "firm administrator", "director of administration", "chief operating officer", "coo",
        "director of operations", "operations director", "operations manager", "office manager",
        "office administrator", "practice manager", "intake manager", "director of intake",
        "managing partner", "managing attorney", "managing member", "founding partner", "founding attorney",
        "founder", "principal attorney", "owner", "president", "partner",
    ]

    static let pageWords = ["team", "attorney", "lawyer", "staff", "people", "about", "our-firm", "our firm",
                            "professionals", "leadership", "who-we-are", "who we are", "bios", "partners"]

    private static let freeMail: Set<String> = ["gmail.com", "yahoo.com", "hotmail.com", "outlook.com", "aol.com",
                                                "icloud.com", "me.com", "msn.com", "live.com", "comcast.net", "att.net", "proton.me"]

    // MARK: Saved results (so each firm is only read once)

    private static let key = "websiteResearch"
    static func saved(_ leadID: String) -> Found? {
        guard let d = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Found].self, from: d) else { return nil }
        return all[leadID]
    }
    static func save(_ f: Found, for leadID: String) {
        var all: [String: Found] = [:]
        if let d = UserDefaults.standard.data(forKey: key), let old = try? JSONDecoder().decode([String: Found].self, from: d) { all = old }
        all[leadID] = f
        if let d = try? JSONEncoder().encode(all) { UserDefaults.standard.set(d, forKey: key) }
    }

    // MARK: Research

    /// The site to read: the Website field, else the domain of a work email.
    static func site(for lead: Lead) -> URL? {
        var raw = lead.website?.trimmingCharacters(in: .whitespaces) ?? ""
        if raw.isEmpty, let email = lead.email, let at = email.lastIndex(of: "@") {
            let domain = email[email.index(after: at)...].lowercased()
            if !freeMail.contains(domain) { raw = domain }
        }
        guard !raw.isEmpty else { return nil }
        if !raw.lowercased().hasPrefix("http") { raw = "https://" + raw }
        return URL(string: raw)
    }

    // MARK: Running ahead

    /// Research already started, by lead. Started when a lead comes up so it's usually done by dial time.
    @MainActor private static var running: [String: Task<Found?, Never>] = [:]

    /// Start looking someone up in the background (no-op if already saved or running).
    @MainActor static func prefetch(_ lead: Lead) {
        guard lead.firstName.trimmingCharacters(in: .whitespaces).isEmpty,
              saved(lead.id) == nil, running[lead.id] == nil else { return }
        running[lead.id] = Task { @MainActor in
            let f = await lookUp(lead)
            if let f { save(f, for: lead.id) }
            return f
        }
    }

    /// The answer for this lead: saved, or waits for the lookup (started now if needed).
    @MainActor static func research(_ lead: Lead) async -> Found? {
        if let f = saved(lead.id) { return f }
        prefetch(lead)
        guard let task = running[lead.id] else { return nil }
        // Don't hold the dial forever: 60 seconds at most.
        let f = await withTaskGroup(of: Found?.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: .seconds(60)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        running[lead.id] = nil
        return f
    }

    /// Claude searches the web and reads the firm's site. Without an Anthropic key, the free reader runs instead.
    @MainActor private static func lookUp(_ lead: Lead) async -> Found? {
        if let key = Keychain.read(.anthropic) {
            Log.add("research", "\(lead.company): asking Claude to find who to call")
            do {
                if let f = try await askClaude(lead, key: key) { return f }
                Log.add("research", "\(lead.company): Claude found no one it was sure of")
                return nil
            } catch {
                Log.add("research", "\(lead.company): Claude lookup failed (\(error.localizedDescription)), trying the free reader")
            }
        }
        guard let home = site(for: lead) else {
            Log.add("research", "\(lead.company): no website or work email in Salesforce, skipping")
            return nil
        }
        Log.add("research", "\(lead.company): reading \(home.absoluteString)")
        return await read(home)
    }

    static let claudePrompt = """
    You find the one best person to cold call at a company, so a caller can ask the front desk for them by name. \
    The call offers a short lunch and learn on how the firm uses AI for intake, admin and technology.

    Use web search and web fetch. Check the firm's own website (team, attorneys, staff, about pages) first, \
    then the state bar directory, then LinkedIn search results.

    Pick ONE person by firm size:
    - 1 to 10 lawyers: the managing partner or founding partner.
    - 10 to 50 lawyers: the firm administrator or office manager (managing partner if none is listed).
    - 50+ lawyers: the COO, director of operations or IT director.
    - Intake-heavy practices (injury, family, immigration): an intake manager is a good backup.
    For a company that isn't a law firm, pick whoever runs operations (COO, operations director, office manager, owner).

    Only use a name you saw on a real page for THIS company at THIS location. Never guess. \
    If you're not sure, return empty strings and confidence "low".
    Return only the JSON.
    """

    private static func askClaude(_ lead: Lead, key: String) async throws -> Found? {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "firstName": ["type": "string"], "lastName": ["type": "string"], "title": ["type": "string"],
                "sourceURL": ["type": "string"], "confidence": ["type": "string", "enum": ["high", "medium", "low"]],
                "notes": ["type": "string"],
            ],
            "required": ["firstName", "lastName", "title", "sourceURL", "confidence", "notes"],
            "additionalProperties": false,
        ]
        let facts = [
            "Company: \(lead.company)",
            lead.city.map { "City: \($0)" }, lead.state.map { "State: \($0)" },
            lead.website.flatMap { $0.isEmpty ? nil : "Website: \($0)" },
            lead.email.flatMap { $0.isEmpty ? nil : "Email on file: \($0)" },
            lead.phone.map { "Main phone: \($0)" },
            lead.industry.map { "Industry: \($0)" },
        ].compactMap { $0 }.joined(separator: "\n")
        var messages: [[String: Any]] = [["role": "user", "content": facts]]
        var body: [String: Any] = [
            "model": "claude-opus-5-5",
            "max_tokens": 16000,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
            "system": claudePrompt,
            "tools": [
                ["type": "web_search_20260209", "name": "web_search", "max_uses": 5],
                ["type": "web_fetch_20260209", "name": "web_fetch", "max_uses": 6],
            ],
        ]
        // Long searches can pause partway: send the reply back to let it finish (a few times at most).
        for _ in 0..<4 {
            body["messages"] = messages
            var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 120
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "research", code: (response as? HTTPURLResponse)?.statusCode ?? 0,
                              userInfo: [NSLocalizedDescriptionKey: String(data: data.prefix(300), encoding: .utf8) ?? "bad reply"])
            }
            let stop = json["stop_reason"] as? String
            let content = (json["content"] as? [[String: Any]]) ?? []
            if stop == "pause_turn" { messages.append(["role": "assistant", "content": content]); continue }
            guard stop != "refusal",
                  let text = content.last(where: { ($0["type"] as? String) == "text" })?["text"] as? String,
                  let r = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String] else { return nil }
            let first = (r["firstName"] ?? "").trimmingCharacters(in: .whitespaces)
            guard !first.isEmpty, r["confidence"] != "low" else { return nil }
            let full = [first, r["lastName"] ?? ""].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return Found(firstName: first, fullName: full, title: (r["title"] ?? "") + (r["confidence"] == "medium" ? " (medium confidence)" : ""),
                         source: r["sourceURL"] ?? "")
        }
        return nil
    }

    private static func read(_ home: URL) async -> Found? {
        guard let homeHTML = await fetch(home) else { return nil }
        var pages: [(URL, String)] = [(home, homeHTML)]
        for link in links(in: homeHTML, base: home).prefix(6) where !Task.isCancelled {
            if let html = await fetch(link) { pages.append((link, html)) }
        }
        // Best title across all pages wins.
        var best: (rank: Int, found: Found)?
        for (url, html) in pages {
            if let (rank, f) = bestPerson(in: text(of: html), source: url.absoluteString), rank < (best?.rank ?? .max) {
                best = (rank, f)
            }
        }
        return best?.found
    }

    private static func fetch(_ url: URL) async -> String? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode ?? 0 < 400 else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Same-site links that look like team or about pages.
    static func links(in html: String, base: URL) -> [URL] {
        let regex = try! NSRegularExpression(pattern: #"<a\b[^>]*href\s*=\s*["']([^"'#]+)["'][^>]*>(.*?)</a>"#,
                                             options: [.caseInsensitive, .dotMatchesLineSeparators])
        var out: [URL] = []
        for m in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let h = Range(m.range(at: 1), in: html), let t = Range(m.range(at: 2), in: html),
                  let url = URL(string: String(html[h]), relativeTo: base)?.absoluteURL,
                  url.host?.replacingOccurrences(of: "www.", with: "") == base.host?.replacingOccurrences(of: "www.", with: "")
            else { continue }
            let hay = (url.path + " " + html[t]).lowercased()
            if pageWords.contains(where: { hay.contains($0) }), !out.contains(url), url != base { out.append(url) }
        }
        return out
    }

    /// The page as plain text lines.
    static func text(of html: String) -> [String] {
        var s = html
        for tag in ["script", "style", "noscript", "svg"] {
            s = s.replacingOccurrences(of: "<\(tag)\\b.*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "<(br|/p|/div|/h[1-6]|/li|/td|/span|/a|/strong|/b|/em)\\b[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (a, b) in [("&amp;", "&"), ("&nbsp;", " "), ("&#39;", "'"), ("&rsquo;", "'"), ("&quot;", "\""), ("&ndash;", "-"), ("&mdash;", "-")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        return s.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
    }

    /// Finds lines that hold a title and a name on the same line or the line before.
    static func bestPerson(in lines: [String], source: String) -> (Int, Found)? {
        var best: (Int, Found)?
        for (i, line) in lines.enumerated() where line.count < 120 {
            let low = line.lowercased()
            guard let rank = titles.firstIndex(where: { hasWord(low, $0) }), rank < (best?.0 ?? .max) else { continue }
            // "Jane Smith, Firm Administrator" or "Jane Smith | Managing Partner"
            let sameLine = line.components(separatedBy: CharacterSet(charactersIn: ",|-–:")).first.map { $0.trimmingCharacters(in: .whitespaces) }
            let candidates = [sameLine, i > 0 ? lines[i - 1] : nil, i > 1 ? lines[i - 2] : nil].compactMap { $0 }
            guard let name = candidates.first(where: isName) else { continue }
            let clean = name.replacingOccurrences(of: #",?\s*(Esq\.?|J\.D\.|Jr\.?|Sr\.?|III|II)$"#, with: "", options: .regularExpression)
            let words = clean.split(separator: " ").map(String.init).filter { !["mr.", "ms.", "mrs.", "dr.", "attorney"].contains($0.lowercased()) }
            guard let first = words.first, first.count > 1, !first.hasSuffix(".") else { continue }
            best = (rank, Found(firstName: first, fullName: words.joined(separator: " "), title: titles[rank].capitalized, source: source))
        }
        return best
    }

    private static func hasWord(_ text: String, _ word: String) -> Bool {
        text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: word))\\b", options: .regularExpression) != nil
    }

    /// 2 to 4 capitalized words, letters only, not a title or a heading.
    static func isName(_ s: String) -> Bool {
        let words = s.split(separator: " ")
        guard (2...5).contains(words.count), s.count < 45 else { return false }
        let low = s.lowercased()
        if titles.contains(where: { hasWord(low, $0) }) { return false }
        for bad in ["law", "firm", "group", "llp", "llc", "p.c.", "our", "team", "attorneys", "contact", "about", "practice", "office", "the "] where low.contains(bad) { return false }
        return words.allSatisfy { w in
            guard let c = w.first, c.isUppercase else { return false }
            return w.allSatisfy { $0.isLetter || ".'-,".contains($0) }
        }
    }
}
