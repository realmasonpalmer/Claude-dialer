import Foundation

/// Free research before a call: reads the firm's own website (team, attorneys, staff, about pages)
/// and picks the person who most likely runs how the firm operates. No paid services, no AI.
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

    /// Reads the site and returns the best person, or nil. Gives up after about 15 seconds.
    @MainActor static func research(_ lead: Lead) async -> Found? {
        guard let home = site(for: lead) else {
            Log.add("research", "\(lead.company): no website or work email in Salesforce, skipping")
            return nil
        }
        Log.add("research", "\(lead.company): reading \(home.absoluteString)")
        return await withTaskGroup(of: Found?.self) { group in
            group.addTask { await read(home) }
            group.addTask { try? await Task.sleep(for: .seconds(15)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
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
