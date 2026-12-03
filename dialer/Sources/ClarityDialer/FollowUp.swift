import Foundation

//// After an AI call: Claude reads the transcript, adds notes to the call's Salesforce Task, fills in blank
/// fields, sets when to call back (kept in the app), and drafts an email.
/// The next AI call to that person gets the history, so it can open with "it's [the AI's name] again".
struct FollowUp: Codable, Equatable, Sendable {
    var leadID: String
    var callBackAt: Date?
    var gatekeeper: String = ""
    var bestTime: String = ""
    var contactName: String = ""
    var email: String = ""
    var directLine: String = ""
    /// One line per AI call, newest last: "Dec 3: front desk said Aaron's in meetings..."
    var history: [String] = []
    var emailed = false
    /// Done with this person: wrong number, not interested, asked not to be called. No more calls.
    var closed = false
}

enum FollowUps {
    private static let key = "aiFollowUps"

    static func all() -> [String: FollowUp] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let v = try? JSONDecoder().decode([String: FollowUp].self, from: d) else { return [:] }
        return v
    }
    static func get(_ leadID: String) -> FollowUp? { all()[History.key(leadID)] }
    static func put(_ f: FollowUp) {
        var a = all(); a[History.key(f.leadID)] = f
        if let d = try? JSONEncoder().encode(a) { UserDefaults.standard.set(d, forKey: key) }
    }
    /// The callback time has come (or passed).
    static func isDue(_ leadID: String, now: Date = Date()) -> Bool {
        guard let at = get(leadID)?.callBackAt else { return false }
        return at <= now
    }

    // MARK: After the call

    struct Wrap: Decodable {
        var summary: String
        var outcome: String          // reached / gatekeeper / voicemail / no_answer / booked / not_interested / wrong_person
        var contactFirstName: String
        var contactLastName: String
        var contactTitle: String
        var email: String
        var directLine: String
        var gatekeeperName: String
        var bestTime: String         // early_morning / mid_morning / midday / afternoon / end_of_day / unknown
        var callBack: Bool
        var doNotCall: Bool          // they asked not to be called again
        var sendEmail: Bool
        var emailSubject: String
        var emailBody: String
    }

    @MainActor static func process(lead: Lead, transcript: String, booked: String?, settings: OutboundSettings) {
        guard Keychain.read(.anthropic) != nil, !transcript.isEmpty else { return }
        Task {
            do {
                let w = try await wrapUp(lead: lead, transcript: transcript, booked: booked, rep: settings.repName, agent: AIAgent.callerName(settings) ?? "the AI caller")
                await apply(w, lead: lead, booked: booked != nil, settings: settings)
            } catch {
                Log.add("followup", "\(lead.name): wrap-up failed: \(error.localizedDescription)")
            }
        }
    }

    @MainActor private static func apply(_ w: Wrap, lead: Lead, booked: Bool, settings: OutboundSettings) async {
        var f = get(lead.id) ?? FollowUp(leadID: lead.id)
        let day = Date().formatted(.dateTime.month(.abbreviated).day())
        f.history.append("\(day): \(w.summary)")
        if !w.gatekeeperName.isEmpty { f.gatekeeper = w.gatekeeperName }
        if !w.email.isEmpty { f.email = w.email }
        if !w.directLine.isEmpty { f.directLine = w.directLine }
        if w.bestTime != "unknown" { f.bestTime = w.bestTime }
        let name = [w.contactFirstName, w.contactLastName].filter { !$0.isEmpty }.joined(separator: " ")
        if !name.isEmpty { f.contactName = name }
        let done = booked || w.doNotCall || ["booked", "not_interested", "wrong_person", "wrong_number"].contains(w.outcome)
        if w.doNotCall || ["not_interested", "wrong_person", "wrong_number"].contains(w.outcome) { f.closed = true }
        f.callBackAt = done || !w.callBack ? nil : callbackTime(bestTime: f.bestTime, zone: lead.zone)
        put(f)
        Log.add("followup", "\(lead.name): \(w.outcome). \(w.summary)\(f.callBackAt.map { " Call back \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "")")

        // Salesforce: the notes, blank fields filled, and the callback as an open Task.
        var note = "AI call summary: \(w.summary)"
        if !w.gatekeeperName.isEmpty { note += "\nFront desk: \(w.gatekeeperName)" }
        if !f.bestTime.isEmpty { note += "\nBest time: \(f.bestTime.replacingOccurrences(of: "_", with: " "))" }
        if !w.directLine.isEmpty { note += "\nDirect line: \(w.directLine)" }
        if !w.email.isEmpty, w.email.caseInsensitiveCompare(lead.email ?? "") != .orderedSame {
            note += "\nEmail heard on call: \(w.email)" + ((lead.email ?? "").isEmpty ? "" : " (Salesforce has \(lead.email!), not changed)")
        }
        if let at = f.callBackAt { note += "\nNext AI callback: \(at.formatted(date: .abbreviated, time: .shortened))" }
        do {
            if !(try await Salesforce.appendToCallTask(whoID: lead.id, text: note)) { Log.add("followup", "no call Task found today to add notes to") }
        } catch { Log.add("followup", "notes to Salesforce failed: \(error.localizedDescription)") }
        var fill: [String: String] = [:]
        if (lead.email ?? "").isEmpty, !w.email.isEmpty { fill["Email"] = w.email }
        if lead.firstName.isEmpty, !w.contactFirstName.isEmpty { fill["FirstName"] = w.contactFirstName }
        if lead.object == .lead, !w.contactLastName.isEmpty, lead.firstName.isEmpty { fill["LastName"] = w.contactLastName }
        if lead.title.isEmpty, !w.contactTitle.isEmpty { fill["Title"] = w.contactTitle }
        if !fill.isEmpty {
            do { try await Salesforce.fillBlanks(lead, fill); Log.add("followup", "filled in Salesforce: \(fill.keys.sorted().joined(separator: ", "))") }
            catch { Log.add("followup", "filling Salesforce fields failed: \(error.localizedDescription)") }
        }
        // Dead ends: wrong number or wrong person -> Unqualified; declined -> Not Interested.
        if !w.doNotCall, lead.object == .lead, ["not_interested", "wrong_person", "wrong_number"].contains(w.outcome) {
            let status = w.outcome == "not_interested" ? "Not Interested" : "Unqualified"
            do {
                try await Salesforce.setStatus(lead, to: status)
                Log.add("followup", "\(lead.name): \(w.outcome.replacingOccurrences(of: "_", with: " ")) -> \(status) in Salesforce, no more calls")
            } catch { Log.add("followup", "status update failed: \(error.localizedDescription)") }
            return
        }

        // They don't want calls: Not Interested + Do Not Call.
        if w.doNotCall {
            do {
                if lead.object == .lead { try await Salesforce.setStatus(lead, to: "Not Interested") }
                try await Salesforce.setDoNotCall(lead)
                Log.add("followup", "\(lead.name): asked not to be called. Set Not Interested and Do Not Call in Salesforce.")
            } catch { Log.add("followup", "Do Not Call update failed: \(error.localizedDescription)") }
            return
        }

        // The follow-up email.
        let to = !w.email.isEmpty ? w.email : (lead.email ?? "")
        guard w.sendEmail, !done, !to.isEmpty, !f.emailed, settings.followUpEmail != .off,
              !w.emailSubject.isEmpty, !w.emailBody.isEmpty else { return }
        do {
            try await GoogleCalendar.email(to: to, subject: w.emailSubject, body: w.emailBody, sendNow: settings.followUpEmail == .send)
            f.emailed = true
            put(f)
            Log.add("followup", "email \(settings.followUpEmail == .send ? "sent" : "drafted in Gmail") to \(to)")
        } catch {
            Log.add("followup", "email failed: \(error.localizedDescription)")
        }
    }

    /// Next business day at their best time, in their time zone (mid-morning if unknown).
    static func callbackTime(bestTime: String, zone: CallZone?, now: Date = Date()) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone?.timeZone ?? .current
        let (h, m): (Int, Int) = switch bestTime {
            case "early_morning": (8, 30)
            case "midday": (12, 0)
            case "afternoon": (14, 0)
            case "end_of_day": (16, 15)
            default: (10, 0)
        }
        var day = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))!
        while cal.isDateInWeekend(day) { day = cal.date(byAdding: .day, value: 1, to: day)! }
        return cal.date(bySettingHour: h, minute: m, second: 0, of: day)!
    }

    // MARK: Claude

    @MainActor private static func wrapUp(lead: Lead, transcript: String, booked: String?, rep: String, agent: String) async throws -> Wrap {
        guard let key = Keychain.read(.anthropic) else { throw URLError(.userAuthenticationRequired) }
        let str: [String: Any] = ["type": "string"]
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "summary": str,
                "outcome": ["type": "string", "enum": ["reached", "gatekeeper", "voicemail", "no_answer", "booked", "not_interested", "wrong_person", "wrong_number"]],
                "contactFirstName": str, "contactLastName": str, "contactTitle": str,
                "email": str, "directLine": str, "gatekeeperName": str,
                "bestTime": ["type": "string", "enum": ["early_morning", "mid_morning", "midday", "afternoon", "end_of_day", "unknown"]],
                "callBack": ["type": "boolean"], "doNotCall": ["type": "boolean"], "sendEmail": ["type": "boolean"],
                "emailSubject": str, "emailBody": str,
            ],
            "required": ["summary", "outcome", "contactFirstName", "contactLastName", "contactTitle", "email", "directLine",
                         "gatekeeperName", "bestTime", "callBack", "doNotCall", "sendEmail", "emailSubject", "emailBody"],
            "additionalProperties": false,
        ]
        if OliverCalendar.shared.slots.isEmpty { await OliverCalendar.shared.load() }
        let slots = OliverCalendar.shared.slots.prefix(6).map(\.start)
        let f = DateFormatter(); f.dateFormat = "EEEE MMM d 'at' h:mm a zzz"; f.timeZone = lead.zone?.timeZone ?? .current
        let times = slots.map { "- " + f.string(from: $0) }.joined(separator: "\n")
        let user = """
        Lead in Salesforce: \(lead.name), \(lead.title), \(lead.company), \(lead.city ?? "") \(lead.state ?? ""). \
        Email on file: \(lead.email ?? "none"). Website: \(lead.website ?? "unknown").
        Booked on this call: \(booked ?? "no").
        Oliver's next open times, in their time zone:
        \(times.isEmpty ? "(none)" : times)

        <transcript>
        \(transcript)
        </transcript>
        """
        let system = """
        You wrap up an AI sales call (the AI caller is "\(agent)", calling for Clarity Consulting; \
        the offer is a 20 minute lunch and learn for law firms on AI for intake and admin, and we buy lunch). \
        Speaker labels in the transcript can be wrong: work out who is who from what they say.

        - summary: 1 to 2 plain sentences a sales rep can scan.
        - Contact fields: the person we want to reach (not the receptionist). Empty if not said.
        - email: spell it exactly as confirmed on the call (letters spelled out win). If the domain sounds like the \
        firm's website domain, use the website's spelling. Empty if none was given.
        - gatekeeperName: the receptionist's name if they said it.
        - bestTime: when the front desk or the person said is best.
        - outcome "wrong_number": we reached a different business, or they say the person/firm we asked for isn't there \
        and never was (not "he's out today", not "he left the firm but someone else handles it").
        - outcome "wrong_person": the person we asked for isn't the right contact and nobody better was given.
        - outcome "not_interested": they clearly declined the offer.
        - doNotCall: true only if someone clearly asked us not to call again, to take them off the list, or said \
        they're not interested and don't want a callback. A busy "not now" is not doNotCall.
        - callBack: true unless booked, not interested, wrong person or asked not to be called.
        - sendEmail: true if we got an email for the person and they didn't book or decline.
        - emailSubject / emailBody: a short, warm, plain email from \(rep.isEmpty ? "Mason" : rep) at Clarity Consulting \
        to the person (not the receptionist). Mention you called and spoke with their front desk (by name if known). \
        One line on the lunch and learn. Offer exactly 2 of Oliver's open times above, in their time zone. \
        Under 90 words. No em dashes. Sign off with just the first name. Empty strings if sendEmail is false.
        """
        let body: [String: Any] = [
            "model": "claude-opus-5-5",
            "max_tokens": 4000,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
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
        return try JSONDecoder().decode(Wrap.self, from: Data(text.utf8))
    }

    // MARK: For the next AI call

    /// What the AI should know when calling this person again.
    static func context(for lead: Lead?, callbackInstructions: String, rep: String) -> String {
        guard let lead, let f = get(lead.id), !f.history.isEmpty else { return "" }
        var lines = ["This is NOT the first call. Call number \(f.history.count + 1) to this firm. What happened before:"]
        lines += f.history.suffix(4).map { "- \($0)" }
        if !f.gatekeeper.isEmpty { lines.append("The front desk person last time was \(f.gatekeeper). If they answer, greet them by name.") }
        if f.emailed { lines.append("We emailed \(f.contactName.isEmpty ? "them" : f.contactName) after the last call.") }
        if !f.directLine.isEmpty { lines.append("Their direct line: \(f.directLine).") }
        lines.append("")
        lines.append(Merge.fill(callbackInstructions, lead: lead, rep: rep))
        return lines.joined(separator: "\n")
    }
}
