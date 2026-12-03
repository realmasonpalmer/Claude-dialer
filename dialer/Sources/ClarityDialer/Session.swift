import AppKit
import Foundation
import Observation

/// The phone side of a call. Live: Aircall's API + the in-app Aircall phone. Tests: a fake.
@MainActor protocol Phone {
    func dial(_ to: String, user: Int, number: Int) async throws
    func latestCall(user: Int, number: Int, since: Date) async throws -> Aircall.Call?
    func sendText(_ body: String, to: String, from number: Int) async throws
    func hangUp() async -> Bool
    func dropVoicemail(named: String) async -> Bool
    /// The phone's own screen shows a call in progress (nil = can't tell).
    func callInProgress() async -> Bool?
}

/// The CRM side. Live: Salesforce's REST API. Tests: a fake.
@MainActor protocol CRM {
    func leads(of view: Salesforce.ListView) async throws -> [Lead]
    func callHistory(_ ids: [String]) async throws -> [String: [Date]]
    func statuses(_ object: SFObject) async -> [String]
    func logCall(_ a: Attempt) async throws -> String
    func setStatus(leadID: String, to value: String) async throws
}

struct LivePhone: Phone {
    func dial(_ to: String, user: Int, number: Int) async throws { try await Aircall.dial(to, user: user, number: number) }
    func latestCall(user: Int, number: Int, since: Date) async throws -> Aircall.Call? {
        try await Aircall.latestCall(user: user, number: number, since: since)
    }
    func sendText(_ body: String, to: String, from number: Int) async throws { try await Aircall.sendText(body, to: to, from: number) }
    func hangUp() async -> Bool { await AircallPhone.shared.hangUp() }
    func dropVoicemail(named: String) async -> Bool { await AircallPhone.shared.dropVoicemail(named: named) }
    func callInProgress() async -> Bool? { await AircallPhone.shared.hangUpButtonVisible() }
}

struct LiveCRM: CRM {
    func leads(of view: Salesforce.ListView) async throws -> [Lead] { try await Salesforce.leads(of: view) }
    func callHistory(_ ids: [String]) async throws -> [String: [Date]] { try await Salesforce.callHistory(ids) }
    func statuses(_ object: SFObject) async -> [String] { await Salesforce.statuses(object) }
    func logCall(_ a: Attempt) async throws -> String { try await Salesforce.logCall(a) }
    func setStatus(leadID: String, to value: String) async throws { try await Salesforce.setStatus(leadID: leadID, to: value) }
}

/// Where the dialer is. One value; the UI is a function of it.
enum CallState: Equatable {
    case idle               // no list loaded
    case loading
    case ready              // showing a person, waiting for the rep
    case countdown(Int)     // auto-dial in N seconds
    case dialing
    case live
    case wrapUp             // call over: pick an outcome
    case finished           // nobody left to call
}

struct SkippedLead: Identifiable {
    var lead: Lead
    let reason: Skip
    var id: String { lead.id }
}

/// The dialer. The only object with behavior: every change goes through `go(_:)`, which cancels
/// whatever the last state was doing. Rules decide; Store records; Phone and CRM do I/O.
@Observable @MainActor
final class Session {
    let store: Store
    private let phone: Phone
    private let crm: CRM
    /// Seconds between Aircall status checks while a call is up.
    var pollInterval: Duration = .milliseconds(1500)
    /// Give up waiting for Aircall to report the call after this long.
    var dialTimeout: TimeInterval = 45

    private(set) var state: CallState = .idle
    private(set) var list: Salesforce.ListView?
    private(set) var queue: [Lead] = []
    private(set) var index = 0
    private(set) var skipped: [SkippedLead] = []
    private(set) var history = History()
    private(set) var attempt: Attempt?
    private(set) var statusOptions: [String] = []
    var message: String?
    /// Auto-dialing is off until the rep presses Start auto-dialing; Stop turns it off again
    /// (the current call finishes, then it stays on the next person).
    private(set) var paused = true

    private var task: Task<Void, Never>?
    private var voicemailDropped = false
    /// Real phone and Salesforce (false in tests: no Chrome, no LinkedIn).
    private let isLive: Bool
    /// This call reached voicemail and was hung up at the beep to redial (call twice).
    private var hungUpAtBeep = false

    init(store: Store, phone: Phone? = nil, crm: CRM? = nil) {
        self.store = store
        self.phone = phone ?? LivePhone()
        self.crm = crm ?? LiveCRM()
        isLive = phone == nil
        if phone == nil {
            AircallPhone.shared.onBeep = { [weak self] f, secs in self?.heardBeep(freq: f, seconds: secs) }
            AircallPhone.shared.onThemVoice = { [weak self] ms, db in self?.gateVoice(ms: ms, db: db) }
            AircallPhone.shared.onRepSpeech = { [weak self] in self?.repSpeaking() }
            ScreenerListener.shared.onText = { [weak self] text in self?.otherSideSaid(text) }
            // The call transcript is the reliable ear (the second recognizer often hears nothing).
            LiveTranscript.shared.onThem = { [weak self] line in
                guard let self else { return }
                self.themLines.append(line)
                self.otherSideSaid(self.themLines.joined(separator: " "))
            }
            spaceForHelp()
        }
    }

    var lead: Lead? { queue.indices.contains(index) ? queue[index] : nil }
    var remaining: Int { max(0, queue.count - index) }
    var settings: OutboundSettings { store.settings }

    private func go(_ s: CallState) {
        task?.cancel()
        task = nil
        if s != state { Log.add("call", "\(state) -> \(s)" + (lead.map { " (\($0.name))" } ?? "")) }
        state = s
    }

    // MARK: List

    /// The list loaded last, reopened at launch.
    static var lastList: Salesforce.ListView? {
        get { UserDefaults.standard.data(forKey: "lastList").flatMap { try? JSONDecoder().decode(Salesforce.ListView.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "lastList") }
    }

    /// The list last opened for Leads or for Contacts (the tabs reopen it).
    static func lastList(for object: SFObject) -> Salesforce.ListView? {
        UserDefaults.standard.data(forKey: "lastList-\(object.rawValue)").flatMap { try? JSONDecoder().decode(Salesforce.ListView.self, from: $0) }
    }

    func load(_ view: Salesforce.ListView) async {
        go(.loading)
        list = view
        Self.lastList = view
        UserDefaults.standard.set(try? JSONEncoder().encode(view), forKey: "lastList-\(view.object.rawValue)")
        message = nil
        do {
            let leads = try await crm.leads(of: view)
            let sf = (try? await crm.callHistory(leads.map(\.id))) ?? [:]
            history = History(salesforce: sf, attempts: store.attempts)
            statusOptions = await crm.statuses(view.object)
            var callable: [Lead] = []
            skipped = []
            var callbacks: [Lead] = []
            for l in leads {
                if FollowUps.get(l.id)?.closed == true { skipped.append(SkippedLead(lead: l, reason: .finished)); continue }
                if FollowUps.isDue(l.id), Self.callbackOK(Rules.skip(l, settings, history)) { callbacks.append(l); continue }
                if let why = Rules.skip(l, settings, history) { skipped.append(SkippedLead(lead: l, reason: why)) } else { callable.append(l) }
            }
            // AI callbacks whose time has come go first.
            queue = callbacks + Rules.order(callable, settings, history)
            if !callbacks.isEmpty { Log.add("followup", "\(callbacks.count) callback(s) due: \(callbacks.map(\.name).joined(separator: ", "))") }
            index = 0
            go(queue.isEmpty ? .finished : .ready)
            if isLive { startSequenceTexts() }
            leadShown()
        } catch {
            message = error.localizedDescription
            // Don't keep showing the old list's people as if they were this list.
            queue = []
            skipped = []
            index = 0
            go(.idle)
        }
    }

    // MARK: Calling

    func call(isRedial: Bool = false) {
        guard let lead, [.ready, .wrapUp].contains(state) || isCountdown || isRedial else { return }
        guard let number = lead.dialNumber else { return advance() }
        let dialsToday = history.dates(lead.id).filter { Calendar.current.isDateInToday($0) }.count
        // Contacts: no daily limit, call as often as you like.
        guard lead.object == .contact || dialsToday < Rules.maxDialsPerDay else {
            message = "\(lead.name) was already called \(dialsToday) times today. Moving on."
            return advance()
        }
        guard let user = settings.aircallUserID, let from = settings.fromNumberID else {
            message = "Pick your Aircall user and number in Settings."
            return go(.ready)
        }
        if var f = FollowUps.get(lead.id), f.callBackAt.map({ $0 <= Date() }) == true {
            f.callBackAt = nil // being called now; the wrap-up sets the next one
            FollowUps.put(f)
        }
        let fresh = Attempt(
            leadID: lead.id, leadName: lead.name, listID: list?.id ?? "", listName: list?.label ?? "",
            scriptID: store.script?.id, scriptName: store.script?.name ?? "",
            attemptNumber: history.dates(lead.id).count + 1, isRedial: isRedial,
            fromNumber: settings.fromNumberDigits, leadZone: lead.zone, dialedAt: Date(),
            statusBefore: lead.status)
        var started = fresh
        started.cadenceStep = todayStep(for: lead)
        started.linkedInSent = linkedInSentToday(lead)
        let a = started
        attempt = a
        voicemailDropped = false
        hungUpAtBeep = false
        repSpoke = false
        screened = false
        phoneTree = false
        menuTask?.cancel(); menuTask = nil; menuKeys = []; menuStarted = nil
        stallTask?.cancel(); stallTask = nil; aiVoicemailPending = false
        badNumber = false
        vmAt = nil
        closeGate()
        vmTask?.cancel(); vmTask = nil
        heardText = ""
        themLines = []
        heardAt = .distantPast
        beepAt = nil
        if isLive { LiveTranscript.shared.reset() }
        CallCoach.shared.clear()
        if isLive, !ScreenerListener.authorized {
            Log.add("call", "speech recognition is NOT allowed: the app can't tell voicemail from a person, so it won't hang up or drop by itself (System Settings > Privacy & Security > Speech Recognition)")
        }
        message = nil
        store.save(a)
        history.add(lead.id, at: a.dialedAt)
        go(.dialing)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                await self.researchIfNeeded(lead)
                // AI calls: your mic stays off on the call unless you take over.
                if self.settings.useAIAgent { await AircallPhone.shared.muteRep(true) }
                guard !Task.isCancelled else { return }
                Log.add("call", "dialing \(lead.name) \(number)\(isRedial ? " (call twice: 2nd dial)" : "")")
                // Right after a call, Aircall can still have the line busy for a few seconds (wrap-up):
                // keep trying for ~20 s instead of giving up on the second call.
                var tries = 0
                while true {
                    do { try await phone.dial(number, user: user, number: from); break } catch {
                        tries += 1
                        guard tries < 8, error.localizedDescription.contains("Available"), !Task.isCancelled else { throw error }
                        Log.add("call", "Aircall line still busy from the last call, retrying in 2.5s (try \(tries))")
                        try? await Task.sleep(for: .milliseconds(2500))
                    }
                }
            } catch {
                Log.add("call", "dial failed: \(error.localizedDescription)")
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                return go(.ready)
            }
            await watch(user: user, number: from, since: a.dialedAt)
        }
    }

    /// The picked AI instructions say "research first" and we don't know who to ask for:
    /// read the firm's website and fill in the first name before dialing.
    private func researchIfNeeded(_ lead: Lead) async {
        guard settings.useAIAgent, settings.currentAgentPrompt?.researchFirst == true,
              lead.firstName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if WebsiteReader.saved(lead.id) == nil { message = "Looking up who to ask for at \(lead.company)..." }
        let found = await WebsiteReader.research(lead)
        message = nil
        guard let f = found else {
            Log.add("research", "\(lead.company): no name found, the AI will ask the front desk")
            return
        }
        Log.add("research", "\(lead.company): ask for \(f.fullName) (\(f.title)) from \(f.source)")
        if let i = queue.firstIndex(where: { $0.id == lead.id }) { queue[i].firstName = f.firstName; queue[i].name = f.fullName; queue[i].title = f.title }
    }

    /// Look up the next few people in the background so the dial doesn't wait.
    private func prefetchResearch() {
        guard settings.useAIAgent, settings.currentAgentPrompt?.researchFirst == true else { return }
        for l in queue.dropFirst(index).prefix(3) { WebsiteReader.prefetch(l) }
    }

    private var isCountdown: Bool { if case .countdown = state { return true } else { return false } }

    /// Follows the call in Aircall until it's over.
    private func watch(user: Int, number: Int, since: Date) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled, attempt != nil else { return }
            // Aircall's list can still show the call before this one: never take it for this call.
            let c = (try? await phone.latestCall(user: user, number: number, since: since)).flatMap { $0 }
                .flatMap { finishedCallIDs.contains($0.id) ? nil : $0 }
            guard !Task.isCancelled, var a = attempt else { return }
            guard let c else {
                if Date().timeIntervalSince(since) > dialTimeout {
                    // Never give up on a call that's still up (on hold with a screener, a long ring):
                    // only when Aircall's own phone shows no call either.
                    if await phone.callInProgress() == true {
                        if Int(Date().timeIntervalSince(since)) % 30 < 2 { Log.add("call", "Aircall's server hasn't listed the call yet, but the phone shows it's still up: waiting") }
                        continue
                    }
                    Log.add("call", "no call reported by Aircall after \(Int(dialTimeout))s and none on the phone: logging no answer")
                    message = "Aircall didn't report this call; logged as no answer. Change it under Last call if needed."
                    a.endedAt = Date()
                    attempt = a
                    return log(.noAnswer)
                }
                continue
            }
            if a.aircallCallID == nil || (c.answeredAt != nil) != (a.answeredAt != nil) || c.isOver {
                Log.add("aircall", "call \(c.id): status=\(c.status) answered=\(c.answeredAt != nil)")
            }
            let firstSight = a.aircallCallID == nil
            a.aircallCallID = c.id
            a.answeredAt = c.answeredAt
            attempt = a
            // The call exists and is ringing: connect the AI now, silent and off the call, so it is
            // ready (and hears the whole greeting) the moment someone picks up. It says nothing
            // until the gate hears a person speak.
            if firstSight, c.answeredAt == nil, state == .dialing, isLive, settings.useAIAgent,
               menuStarted == nil, !AIAgent.shared.active {
                Log.add("ai", "ringing: connecting the AI now (silent, off the call) so it's ready at pickup")
                AIAgent.shared.start(lead: lead, settings: settings, script: aiScript(), standby: true)
            }
            if c.answeredAt != nil, state == .dialing {
                state = .live
                if isLive, settings.useAIAgent { openGate() }
            }
            if c.isOver {
                a.endedAt = c.endedAt ?? Date()
                a.needsSync = true
                attempt = a
                store.save(a)
                syncNow() // in Salesforce the moment the call ends, before any wrap-up
                return callEnded(answered: c.answeredAt != nil)
            }
        }
    }

    /// Every call logs itself and moves on, so auto-dialing never waits on the rep.
    /// The outcome can be changed afterwards under Last call (`amend`).
    /// Aircall calls already finished in this session (so a later dial never reuses one).
    private var finishedCallIDs: Set<Int> = []

    private func callEnded(answered: Bool) {
        if let id = attempt?.aircallCallID { finishedCallIDs.insert(id) }
        vmTask?.cancel(); vmTask = nil
        closeGate()
        ScreenerListener.shared.end()
        AIAgent.shared.stop()
        if settings.useAIAgent { Task { await AircallPhone.shared.muteRep(false) } }
        if isLive { LiveTranscript.shared.stop() }
        Log.add("call", "call ended: answered=\(answered) heard=\"\(heardText.suffix(80))\" voicemail=\(vmAt != nil) dropped=\(voicemailDropped) screener=\(screened) phoneMenu=\(phoneTree) badNumber=\(badNumber) youSpoke=\(repSpoke)")
        if badNumber { return log(.badNumber) }
        if voicemailDropped || vmAt != nil { return log(.voicemail) }
        if phoneTree { return log(.noAnswer) }
        log(answered ? .connected : .noAnswer)
    }

    // MARK: Help me (the coach)

    /// Spacebar = Help me, any time during a call. Typing still works: a space typed into a text box
    /// (the script editor, Settings) or into the Aircall phone stays a space.
    private func spaceForHelp() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 49,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  state == .live || state == .dialing else { return event }
            let typing = event.window?.firstResponder.map { $0 is NSText || $0 is NSTextView || String(describing: type(of: $0)).contains("WK") } ?? false
            if typing { return event }
            if !event.isARepeat, !CallCoach.shared.isThinking { askCoach() }
            return nil
        }
    }

    /// Sends the call so far to the coach for one thing to say next.
    /// Debug panel: start the AI on this call even if the checkbox is off.
    func startAgentNow() {
        AIAgent.shared.start(lead: lead, settings: settings, script: aiScript(), force: true)
    }

    func askCoach() {
        let script = store.script?.render(for: lead, rep: settings.repName) ?? ""
        CallCoach.shared.help(lead: lead, script: script, rep: settings.repName, transcript: LiveTranscript.shared.text)
    }

    // MARK: What answered (Live Coach's rules: words decide, the beep only times the drop)

    private var repSpoke = false
    private var screened = false
    private var phoneTree = false
    private var badNumber = false
    /// When voicemail words were heard.
    private var vmAt: Date?
    private var vmTask: Task<Void, Never>?
    /// Everything the other side has said so far, and when it last changed.
    private var heardText = ""
    private var themLines: [String] = []
    private var heardAt = Date.distantPast
    private var beepAt: Date?

    private var onCall: Bool { state == .live || state == .dialing }

    /// The rep is talking (to a person, a gatekeeper or a screener).
    func repSpeaking() {
        guard onCall, !repSpoke else { return }
        repSpoke = true
        attempt?.repSpoke = true
        if gateOpen { closeGate("you're talking, so the AI stays off") }
        Log.add("call", "you're talking: from here only words no person says count as voicemail")
    }

    /// New words from the other side. The one place that decides what answered.
    func otherSideSaid(_ text: String) {
        guard onCall else { return }
        heardText = text
        heardAt = Date()
        guard !screened, vmAt == nil, !badNumber, !phoneTree else { return }
        let early = !repSpoke && Date().timeIntervalSince(attempt?.answeredAt ?? attempt?.dialedAt ?? Date()) < 25
        if BadNumber.detects(text) {
            badNumber = true
            Log.add("call", "bad number: \"\(text.suffix(80))\" -> hanging up")
            return hangUp()
        }
        if Screener.detects(text) {
            screened = true
            attempt?.screenerHeard = true
            if gateOpen { closeGate("call screener, left to you") }
            Log.add("call", "call screener: \"\(text.suffix(80))\" -> waiting for the person")
            message = "Call screener: say your name and reason. The app waits for them."
            return
        }
        if !repSpoke, settings.useAIAgent, Keychain.read(.anthropic) != nil, PhoneTree.detects(text) {
            return menuHeard(text)
        }
        if !repSpoke, PhoneTree.detects(text) {
            phoneTree = true
            Log.add("call", "phone menu: \"\(text.suffix(80))\" -> hanging up, next person")
            return hangUp()
        }
        // Once you've spoken it's a person: only words no person says still mean voicemail.
        // The AI talking to someone counts too: a receptionist saying "want his voicemail?" is a person.
        let person = repSpoke || AIAgent.shared.talking
        let isVoicemail = person ? Voicemail.certain(text) : (Voicemail.detects(text, earlyInCall: early) || Voicemail.longGreeting(text, earlyInCall: early))
        if isVoicemail { voicemailHeard(text) } else if gateOpen { gateHeard(text) }
    }

    // MARK: Voicemail gate (the AI only talks to a real person)

    /// True from pickup until we know who answered.
    private var gateOpen = false
    private var gateTask: Task<Void, Never>?

    /// Pickup seen: listen first, start the AI only for a person.
    private func openGate() {
        closeGate()
        gateOpen = true
        Log.add("ai", "gate: listening to who answered")
        // Connect the AI now, silent and off the call, so it's ready the instant a person speaks.
        if menuStarted == nil, !AIAgent.shared.active {
            AIAgent.shared.start(lead: lead, settings: settings, script: aiScript(), standby: true)
        }
        // After pressing menu keys, silence is hold music or ringing: wait for a voice instead.
        guard menuStarted == nil else { return }
        // The AI never speaks first: it waits for the person to say something. If nobody says
        // anything at all for 25 s, there's no one there: drop the standby AI and hang up.
        gateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard let self, !Task.isCancelled, self.gateOpen, self.heardText.isEmpty, self.onCall else { return }
            Log.add("ai", "gate: nobody said anything for 25 s -> hanging up")
            self.closeGate()
            AIAgent.shared.stop()
            self.hangUp()
        }
    }

    private func closeGate(_ why: String? = nil) {
        if let why, gateOpen {
            Log.add("ai", "gate: \(why)")
            if AIAgent.shared.standby { AIAgent.shared.stop() }
        }
        gateOpen = false
        gateTask?.cancel(); gateTask = nil
    }

    /// A short burst of voice then a pause, straight from the audio (no waiting on speech-to-text).
    /// Up to about 3 s of talking is a person's greeting; longer is likely a recording, so the
    /// transcript decides those.
    private func gateVoice(ms: Double, db: Double) {
        guard gateOpen, menuStarted == nil else { return }
        guard ms <= 3000 else { Log.add("ai", "gate: \(Int(ms)) ms of talking, waiting for the words"); return }
        gateHuman("voice for \(String(format: "%.1f", ms / 1000)) s then a pause, peak \(Int(db)) dB")
    }

    /// Words heard while the gate is open. A short greeting then a pause means a person.
    private func gateHeard(_ text: String) {
        let low = text.lowercased()
        if ["please hold", "your call is important", "connecting you", "transfer your call", "while we connect", "all of our", "next available"].contains(where: { low.contains($0) }) {
            Log.add("ai", "gate: hold message, still waiting for a person")
            return
        }
        let words = text.split(separator: " ").count
        gateTask?.cancel()
        let saidAt = heardAt
        gateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled, self.gateOpen, self.heardAt == saidAt else { return }
            if words <= 12 {
                self.gateHuman("\"\(text.suffix(60))\"")
            } else {
                // Long talking with no voicemail words yet: wait. A recording keeps going.
                Log.add("ai", "gate: long greeting (\(words) words), still listening")
            }
        }
    }

    // MARK: Phone menus on AI calls (the app presses keys; the AI never talks to a menu)

    private var menuKeys: [String] = []
    private var menuTask: Task<Void, Never>?
    private var menuStarted: Date?

    private func menuHeard(_ text: String) {
        guard let lead else { return }
        closeGate()
        if AIAgent.shared.active { Log.add("menu", "phone menu while the AI was talking: stopping the AI"); AIAgent.shared.stop(); Task { try? await Task.sleep(for: .milliseconds(600)); await AircallPhone.shared.muteRep(true) } }
        if menuStarted == nil { menuStarted = Date(); menuKeys = [] }
        guard Date().timeIntervalSince(menuStarted!) < 150, menuKeys.count < 6 else {
            phoneTree = true
            Log.add("menu", "phone menu: couldn't reach a person -> hanging up")
            return hangUp()
        }
        // Let the menu finish its sentence before deciding.
        menuTask?.cancel()
        let saidAt = heardAt
        menuTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard let self, !Task.isCancelled, self.heardAt == saidAt, self.onCall else { return }
            do {
                let c = try await PhoneMenu.choose(menu: String(text.suffix(700)), lead: lead, tried: self.menuKeys)
                guard !Task.isCancelled, self.onCall else { return }
                Log.add("menu", "\(c.action) \(c.keys): \(c.why)")
                switch c.action {
                case "press" where !c.keys.isEmpty:
                    self.menuKeys.append(c.keys)
                    _ = await AircallPhone.shared.pressKeys(c.keys)
                    // Listen fresh: the next thing is another menu, hold music or a person.
                    ScreenerListener.shared.begin()
                    self.heardText = ""
                    self.themLines = []
                    self.openGate()
                case "hang_up":
                    self.phoneTree = true
                    self.hangUp()
                default:
                    break // wait for more of the menu
                }
            } catch {
                Log.add("menu", "couldn't decide (\(error.localizedDescription)): pressing 0 for the operator")
                self.menuKeys.append("0")
                _ = await AircallPhone.shared.pressKeys("0")
                ScreenerListener.shared.begin()
                self.themLines = []
                self.openGate()
            }
        }
    }

    /// The script for the AI: {{Rep}} is the caller the script names (like Kevin), not you.
    private func aiScript() -> String {
        guard let sc = store.script else { return "" }
        let rep = AIAgent.aiRep(settings: settings)
        Log.add("ai", "caller name for {{Rep}}: \(rep)")
        return sc.render(for: lead, rep: rep)
    }

    private func gateHuman(_ why: String) {
        guard onCall else { return }
        closeGate()
        watchForStall()
        if AIAgent.shared.standby {
            Log.add("ai", "gate: human (\(why)) -> AI on")
            AIAgent.shared.release(speak: heardText.isEmpty && why.hasPrefix("silence"))
            return
        }
        Log.add("ai", "gate: human (\(why)) -> starting the AI")
        AIAgent.shared.start(lead: lead, settings: settings, script: aiScript(), greeting: heardText)
    }

    // MARK: Stuck AI (on the call, never speaking)

    private var stallTask: Task<Void, Never>?
    /// Voicemail greeting heard on an AI call: the AI leaves the voicemail at the beep.
    private var aiVoicemailPending = false

    /// The AI is on the call but has said nothing: it is listening to something that isn't a person
    /// (a phone menu the words didn't catch, a recording, ringing). After 15 s of words with no AI
    /// reply, treat the words as a menu; after 60 s of silence from the AI, hang up. Never waits forever.
    private func watchForStall() {
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            var menuTried = false
            while true {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.onCall else { return }
                let ai = AIAgent.shared
                guard ai.talking, !ai.hasSpoken, self.vmAt == nil, !self.repSpoke, !self.screened,
                      self.menuStarted == nil, let since = ai.onCallSince else { return }
                let quiet = Date().timeIntervalSince(since)
                let words = self.themLines.joined(separator: " ").split(separator: " ").count
                if quiet >= 15, words >= 6, !menuTried, self.settings.useAIAgent, Keychain.read(.anthropic) != nil {
                    menuTried = true
                    Log.add("menu", "AI silent \(Int(quiet)) s while the other side talked (\(words) words): treating it as a phone menu")
                    self.menuHeard(self.themLines.joined(separator: " "))
                    return
                }
                if quiet >= 60 {
                    Log.add("call", "AI on the call \(Int(quiet)) s without speaking: stuck, hanging up")
                    self.phoneTree = words >= 6
                    self.hangUp()
                    return
                }
            }
        }
    }

    /// The AI speaks the voicemail from its script, says goodbye (the AI hangs up 3 s after a
    /// goodbye), and the app hangs up anyway after 45 s.
    private func aiLeavesVoicemail() {
        aiVoicemailPending = false
        Task { [weak self] in
            guard let self else { return }
            // Get the AI on the call first: start it if it isn't running, release it if on standby.
            if !AIAgent.shared.active {
                AIAgent.shared.start(lead: self.lead, settings: self.settings, script: self.aiScript(), standby: true)
                for _ in 0..<20 where !AIAgent.shared.active { try? await Task.sleep(for: .milliseconds(250)) }
                try? await Task.sleep(for: .seconds(1.5)) // session connecting
            }
            if AIAgent.shared.standby { AIAgent.shared.release(speak: false); try? await Task.sleep(for: .milliseconds(300)) }
            let ok = await AircallPhone.shared.instructAgent("""
                You reached their voicemail and the beep just played. Leave your voicemail now, \
                using the voicemail script in your instructions, in one short natural message. \
                End with a clear goodbye. Don't wait for a reply.
                """)
            if !ok {
                Log.add("call", "couldn't reach the AI for the voicemail -> hanging up")
                AIAgent.shared.stop()
                return self.hangUp()
            }
            try? await Task.sleep(for: .seconds(45))
            guard self.onCall else { return }
            Log.add("call", "AI voicemail: 45 s passed -> hanging up")
            AIAgent.shared.stop()
            self.hangUp()
        }
    }

    private func voicemailHeard(_ text: String) {
        guard let lead else { return }
        vmAt = Date()
        attempt?.voicemailHeard = true
        // AI calling keeps a standby AI connected: it leaves the voicemail.
        if gateOpen { if settings.useAIAgent { closeGate() } else { closeGate("voicemail, the AI stays off") } }
        let dialsToday = history.dates(lead.id).filter { Calendar.current.isDateInToday($0) }.count
        let action = Rules.onBeep(dialsToday: dialsToday, step: currentStep, settings)
        // AI agent calling: the AI leaves the voicemail (instead of a recording or hanging up),
        // then hangs up once it has said goodbye. Call twice still hangs up to redial.
        var redial = false
        if case .hangUpAndRedial = action { redial = true }
        if settings.useAIAgent, !redial {
            stallTask?.cancel(); stallTask = nil
            if text == "(voicemail beep)" {
                Log.add("call", "voicemail beep -> the AI leaves the voicemail")
                return aiLeavesVoicemail()
            }
            // The greeting is still playing: stay quiet and wait for the beep.
            aiVoicemailPending = true
            Log.add("call", "voicemail greeting: \"\(text.suffix(80))\" -> the AI waits for the beep, then leaves the voicemail")
            if AIAgent.shared.talking {
                Task { _ = await AircallPhone.shared.instructAgent("This is a voicemail greeting, not a person. Say nothing until told the beep played.") }
            }
            // No beep heard (some mailboxes have none): leave it once the greeting has been quiet a while.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard let self, self.onCall, self.aiVoicemailPending else { return }
                self.aiVoicemailPending = false
                Log.add("call", "no beep heard in 20 s -> the AI leaves the voicemail")
                self.aiLeavesVoicemail()
            }
            return
        }
        if AIAgent.shared.active { Log.add("ai", "gate: voicemail heard after the AI started -> stopping the AI"); AIAgent.shared.stop() }
        Log.add("call", "voicemail: \"\(text.suffix(80))\" (dial \(dialsToday) today, callTwice=\(settings.callTwice), drop=\(settings.voicemailDrop)) -> \(action)")
        switch action {
        case .hangUpAndRedial:
            hungUpAtBeep = true
            hangUp()               // call twice: no need to wait for the beep
        case .hangUp:
            hangUp()
        case .dropVoicemail:
            waitThenDrop()
        }
    }

    /// Drop at the right moment, best first: 0.35 s after a beep that followed the greeting (and no
    /// more talking after it); else once the greeting's words stopped (2 s after "...after the tone",
    /// 4 s otherwise). Never before 3 s after the voicemail was recognized, never after 30 s.
    private func waitThenDrop() {
        guard let start = vmAt else { return }
        vmTask?.cancel()
        vmTask = Task { [weak self] in
            var how = "30 s passed"
            while let self, self.onCall, !Task.isCancelled {
                let now = Date(), since = now.timeIntervalSince(start)
                if since >= 30 { break }
                if let b = self.beepAt, b > start.addingTimeInterval(-2), now.timeIntervalSince(b) >= 0.35,
                   self.heardAt <= b.addingTimeInterval(0.5), since >= 1 {
                    how = "beep"; break
                }
                let quiet = now.timeIntervalSince(self.heardAt)
                let endWords = Voicemail.recordingPrompt(self.heardText)
                if since >= 3, (endWords && quiet >= 2) || quiet >= 4 { how = endWords ? "greeting ended (\"after the tone\")" : "greeting went quiet"; break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let self, self.onCall, !Task.isCancelled else { return }
            Log.add("vm", "dropping now: \(how)")
            self.dropVoicemail()
        }
    }

    /// A pure tone on the other side. A single tone never does anything by itself (it only times a
    /// voicemail drop). The busy/disconnected signal (about 0.5 s on, 0.5 s off, repeating) means a
    /// bad number.
    func heardBeep(freq: Double = 0, seconds: Double = 0.5) {
        let now = Date()
        if onCall { beepAt = now }
        // Transferred to voicemail mid AI call: a beep is the recording, not the person.
        if onCall, aiVoicemailPending, !repSpoke, (0.15...1.5).contains(seconds) {
            Log.add("call", "voicemail beep -> the AI leaves the voicemail")
            aiLeavesVoicemail()
        }
        if onCall, AIAgent.shared.talking, !repSpoke, (0.15...1.5).contains(seconds), vmAt == nil {
            Log.add("call", "voicemail beep during the AI call")
            voicemailHeard("(voicemail beep)")
        }
        recentTones.append(now)
        recentTones.removeAll { now.timeIntervalSince($0) > 5 }
        if (0.35...0.7).contains(seconds), Rules.isBusySignal(recentTones) { busySignal() }
    }

    private var recentTones: [Date] = []

    private func busySignal() {
        recentTones = []
        if onCall, attempt != nil {
            guard !badNumber else { return }
            badNumber = true
            Log.add("call", "busy/disconnected signal (repeating tone) -> bad number, hanging up")
            return hangUp()
        }
        // The tone came after the call ended (e.g. while call twice was about to redial): the call
        // that just ended was the bad number. Cancel the redial and take them off the list.
        if let last = lastLogged, Date().timeIntervalSince(last.endedAt ?? last.dialedAt) < 15, last.outcome != .badNumber {
            Log.add("call", "busy/disconnected signal after \(last.leadName)'s call -> bad number, no redial")
            pendingRedial = false
            amend(outcome: .badNumber)
            if state == .dialing, attempt == nil { advance() }
        }
    }

    func hangUp() {
        Task {
            let ok = await phone.hangUp()
            Log.add("call", "hang up clicked: \(ok ? "found Aircall's button" : "button NOT found")")
            if !ok { message = "Couldn't find Aircall's hang-up button. Hang up in the phone." }
        }
    }

    /// Drops today's recorded voicemail (Voicemail 1 on Day 1, Voicemail 2 on Day 3...).
    /// The call is logged as a voicemail when Aircall ends it.
    func dropVoicemail() {
        guard state == .live || state == .dialing else { return }
        guard let name = currentStep?.voicemail?.nonBlankString else {
            message = "No voicemail on this day of the sequence. Just hang up (⌘.)."
            return
        }
        Task {
            let ok = await phone.dropVoicemail(named: name)
            Log.add("vm", "drop \(name): \(ok ? "clicked" : "Aircall's drop button NOT found")")
            if ok {
                voicemailDropped = true
                attempt?.voicemailDropped = true
            } else {
                message = "Couldn't find Aircall's voicemail drop button. Record a drop in Aircall first."
            }
        }
    }

    // MARK: Wrap-up

    /// Records the outcome, syncs to Salesforce in the background, then redials or moves on.
    func log(_ outcome: Outcome, note: String = "", status: String? = nil) {
        guard var a = attempt, let lead else { return }
        a.outcome = outcome
        a.note = note.trimmed
        a.endedAt = a.endedAt ?? Date()
        if let status = status.nonBlank {
            if status != lead.status { a.statusAfter = status } // the rep's pick wins (the picker starts on the step-up)
        } else if let stepped = autoStatus(for: lead) {
            a.statusAfter = stepped                      // the sequence's status for today, once a day
        }
        a.linkedInSent = a.linkedInSent || linkedInSentToday(lead)
        a.needsSync = true
        // The AI talking with a person counts as us speaking (it was a real conversation).
        let aiTalked = settings.useAIAgent && AIAgent.shared.hasSpoken && AIAgent.shared.themTurns >= 2
        a.repSpoke = (a.repSpoke ?? repSpoke) || aiTalked
        attempt = nil
        store.save(a)
        Log.add("pickup", "\(lead.name): outcome=\(outcome) answered=\(a.answeredAt != nil) youSpoke=\(a.repSpoke ?? false) voicemailHeard=\(a.voicemailHeard ?? false) screener=\(a.screenerHeard ?? false) open=\(a.answeredAt.flatMap { s in a.endedAt.map { Int($0.timeIntervalSince(s)) } } ?? 0)s -> \(a.isPickup ? "PICKUP" : "not a pickup")")
        lastLoggedID = a.id
        if outcome.isFinal { history.finish(lead.id) }
        if let s = a.statusAfter { queue[index].status = s }

        let dialsToday = history.dates(lead.id).filter { Calendar.current.isDateInToday($0) }.count
        let redial = Rules.shouldRedial(outcome, dialsToday: dialsToday, settings, hungUpAtBeep: hungUpAtBeep)
        Log.add("redial", "\(lead.name): outcome=\(outcome) dialsToday=\(dialsToday) callTwice=\(settings.callTwice) hungUpAtBeep=\(hungUpAtBeep) paused=\(paused) -> \(redial ? "redial" : "no redial")")
        // Today's text goes once, after the last dial of the day (not before a redial).
        let text = redial || textSentToday(lead) ? nil
            : Rules.text(for: currentStep(for: lead), after: outcome, to: lead, rep: settings.repName)
        let textFrom = settings.textNumberID ?? settings.fromNumberID
        Task { await sync(a, lead: lead, text: text, from: textFrom) }

        if redial {
            // Paused: hold the second call for when the rep resumes, on this same person.
            if holdRedial { pendingRedial = true; return go(.ready) }
            go(.dialing)
            task = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.call(isRedial: true)
            }
            return
        }
        advance()
    }

    /// The follow-up text; the attempt then goes to Salesforce again with "text sent" on it.
    private func sync(_ attempt: Attempt, lead: Lead, text: String?, from: Int?) async {
        if let text, let from, let mobile = lead.mobile.nonBlank {
            do {
                try await phone.sendText(text, to: mobile, from: from)
                if var a = store.attempts.first(where: { $0.id == attempt.id }) {
                    a.textSent = true
                    a.needsSync = true
                    store.save(a)
                }
            } catch { message = "Text not sent: \(error.localizedDescription)" }
        }
        syncNow()
    }

    // MARK: Salesforce sync

    /// The last call Salesforce accepted, for the on-screen confirmation.
    private(set) var lastSynced: (name: String, at: Date)?

    private var syncing = false
    private var syncAgain = false

    /// Sends every attempt Salesforce hasn't seen, one at a time (so one call never becomes two
    /// Tasks). Each is re-read from the store, so it always sends the latest version. Anything that
    /// fails stays marked and goes out on the next run (every minute, and at launch).
    func syncNow() {
        guard !syncing else { syncAgain = true; return }
        syncing = true
        Task {
            defer { syncing = false }
            repeat {
                syncAgain = false
                for id in store.unsynced.map(\.id) {
                    guard var a = store.attempts.first(where: { $0.id == id }) else { continue }
                    do {
                        a.salesforceTaskID = try await crm.logCall(a)
                        // Remember the Task right away, so a failed status update can't make a second Task.
                        if var keep = store.attempts.first(where: { $0.id == id }), keep.salesforceTaskID == nil {
                            keep.salesforceTaskID = a.salesforceTaskID
                            store.save(keep)
                        }
                        if let s = a.statusAfter, !a.statusSynced {
                            try await crm.setStatus(leadID: a.leadID, to: s)
                            a.statusSynced = true
                        }
                        // Changed while we were sending? Keep it marked so the change goes out too.
                        let latest = store.attempts.first(where: { $0.id == id })
                        var saved = latest ?? a
                        saved.salesforceTaskID = a.salesforceTaskID
                        saved.statusSynced = a.statusSynced
                        saved.needsSync = latest.map { $0.outcome != a.outcome || $0.note != a.note || $0.textSent != a.textSent || $0.endedAt != a.endedAt || $0.statusAfter != a.statusAfter || $0.voicemailDropped != a.voicemailDropped || $0.linkedInSent != a.linkedInSent } ?? false
                        store.save(saved)
                        lastSynced = (a.leadName, Date())
                    } catch {
                        message = "Saved on this Mac; will retry Salesforce: \(error.localizedDescription)"
                        Log.add("salesforce", "log failed for \(a.leadName): \(error.localizedDescription)")
                    }
                }
            } while syncAgain
        }
    }

    /// At launch: finishes calls the app was closed during, then keeps retrying every minute.
    /// At launch, with Auto LinkedIn Connect on: get macOS's Chrome permission asked up front.
    func checkLinkedInReady() async {
        guard LinkedInBot.isOn else { return }
        if let problem = await LinkedInBot.checkChrome() { linkedInStatus = "LinkedIn: " + problem + "." }
    }

    func startSync() async {
        for var a in store.attempts where a.endedAt == nil && a.salesforceTaskID == nil
            && Date().timeIntervalSince(a.dialedAt) > 600 {
            a.endedAt = a.dialedAt
            a.needsSync = true
            store.save(a)
        }
        while !Task.isCancelled {
            syncNow()
            try? await Task.sleep(for: .seconds(60))
        }
    }

    // MARK: Last call

    private(set) var lastLoggedID: UUID?
    var lastLogged: Attempt? { lastLoggedID.flatMap { id in store.attempts.first { $0.id == id } } }

    /// Changes the last call's outcome or note after the fact (Meeting booked, Not interested...).
    /// Updates the same Salesforce Task.
    func amend(outcome: Outcome? = nil, note: String? = nil) {
        guard var a = lastLogged else { return }
        if let outcome {
            a.outcome = outcome
            if outcome.isFinal { history.finish(a.leadID) }
        }
        if let note { a.note = note.trimmed }
        a.needsSync = true
        store.save(a)
        syncNow()
    }

    // MARK: Moving

    func skip() {
        pendingRedial = false
        guard [.ready, .finished].contains(state) || isCountdown else { return }
        advance(autoDial: false)
    }

    func back() {
        pendingRedial = false
        guard index > 0, [.ready, .finished].contains(state) || isCountdown else { return }
        index -= 1
        go(.ready)
        leadShown()
    }

    /// Drag on the board: change someone's status here and in Salesforce. Put back if Salesforce says no.
    func move(_ leadID: String, to status: String, before target: String? = nil) {
        // Dropped above someone: it goes there in the call order too (not past the person on screen).
        if let target, target != leadID, let from = queue.firstIndex(where: { $0.id == leadID }), from > index,
           queue.firstIndex(where: { $0.id == target }) != nil {
            let l = queue.remove(at: from)
            let to = queue.firstIndex { $0.id == target } ?? queue.count
            queue.insert(l, at: max(to, index + 1))
        }
        let old = (queue.first { $0.id == leadID } ?? skipped.first { $0.id == leadID }?.lead)?.status
        guard let old, old != status else { return }
        func set(_ v: String) {
            if let i = queue.firstIndex(where: { $0.id == leadID }) { queue[i].status = v }
            if let i = skipped.firstIndex(where: { $0.id == leadID }) { skipped[i].lead.status = v }
        }
        set(status)
        // Sounds: a rising ding for a step forward, a soft thunk for any other move.
        let from = statusOptions.firstIndex(of: old), to = statusOptions.firstIndex(of: status)
        if isLive { NSSound(named: (from.map { f in to.map { $0 > f } ?? false } ?? false) ? "Glass" : "Bottle")?.play() }
        Log.add("board", "moved \(leadID) from \(old) to \(status)")
        Task {
            do { try await crm.setStatus(leadID: leadID, to: status) } catch {
                set(old)
                message = "Couldn't move them in Salesforce: \(error.localizedDescription)"
            }
        }
    }

    /// Jump to someone on the list (clicking their card on the board). Only between calls.
    /// Someone found by search: put them on the list next and show them.
    func bring(_ lead: Lead) {
        if !queue.contains(where: { $0.id == lead.id }) {
            skipped.removeAll { $0.id == lead.id }
            queue.insert(lead, at: min(index, queue.count))
            Log.add("board", "\(lead.name) added from search")
        }
        jump(to: lead.id)
    }

    func jump(to leadID: String) {
        guard [.ready, .finished].contains(state) || isCountdown else { return }
        // Someone the list skipped (not due yet, outside their hours, already called...): clicking
        // them on the board puts them back on the list, on screen now. Never Do Not Call or no number.
        if !queue.contains(where: { $0.id == leadID }), let k = skipped.firstIndex(where: { $0.id == leadID }),
           ![.doNotCall, .noNumber].contains(skipped[k].reason) {
            let s = skipped.remove(at: k)
            queue.insert(s.lead, at: min(index, queue.count))
            Log.add("board", "\(s.lead.name) picked from the board (list had skipped them: \(s.reason.label))")
        }
        guard let i = queue.firstIndex(where: { $0.id == leadID }) else {
            if let s = skipped.first(where: { $0.id == leadID }) { message = "\(s.lead.name) can't be called: \(s.reason.label)." }
            return
        }
        pendingRedial = false
        index = i
        go(.ready)
        leadShown()
    }

    /// Stops auto-dial; stays on this person.
    // MARK: Sequence

    /// Which step of the sequence today's call is (0 = Day 1), or nil if they're not due.
    func todayStep(for lead: Lead) -> Int? {
        guard lead.object == .lead else { return nil } // Contacts: no call schedule
        switch settings.cadence.plan(callDates: history.dates(lead.id)) {
        case .due(let s, _), .calledToday(let s): return s
        default: return nil
        }
    }

    func currentStep(for lead: Lead) -> Step? {
        todayStep(for: lead).flatMap { settings.cadence.steps.indices.contains($0) ? settings.cadence.steps[$0] : nil }
    }

    var currentStep: Step? { lead.flatMap(currentStep(for:)) }

    func plan(for lead: Lead) -> Plan { settings.cadence.plan(callDates: history.dates(lead.id)) }

    /// Today's status for them, set only on their first call of the day (redials never step it again).
    func autoStatus(for lead: Lead) -> String? {
        // No "first call today" check: Aircall logs its own call Task, which made every call look
        // like the 2nd and blocked the move. The ladder only ever moves forward, so repeating is harmless.
        // Contacts have no sequence, but their first call still moves them out of New.
        guard let step = todayStep(for: lead) ?? (lead.object == .contact ? 0 : nil) else { return nil }
        return settings.cadence.status(forStep: step, current: lead.status, options: statusOptions)
    }

    private var linkedInDone: Set<String> = []

    private func today(_ lead: Lead) -> [Attempt] {
        store.attempts(for: lead.id).filter { Calendar.current.isDateInToday($0.dialedAt) }
    }

    func textSentToday(_ lead: Lead) -> Bool {
        today(lead).contains(where: \.textSent) || Self.sequenceTextSent(lead, on: Date())
    }

    // MARK: Sequence texts (sent on their day, called or not)

    private var textTimer: Timer?

    /// Checks now and every 15 minutes while the app is open.
    private func startSequenceTexts() {
        textTimer?.invalidate()
        textTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            Task { @MainActor [weak self] in await self?.sendDueSequenceTexts() }
        }
        Task { await sendDueSequenceTexts() }
    }

    /// Day 3's text (and every later step's) goes out on its day even if nobody calls them:
    /// Leads only, during their calling hours, once per step, never Do Not Call or done.
    /// Day 1's text still goes after the first call, since there's no first touch before it.
    func sendDueSequenceTexts() async {
        guard isLive, let from = settings.textNumberID ?? settings.fromNumberID else { return }
        let people = queue + skipped.map(\.lead)
        for lead in people {
            guard lead.object == .lead, !lead.doNotCall, let mobile = lead.mobile.nonBlank,
                  !history.isFinished(lead.id), !textSentToday(lead),
                  case .due(let step, _) = settings.cadence.plan(callDates: history.dates(lead.id)), step >= 1,
                  settings.cadence.steps.indices.contains(step),
                  let body = settings.cadence.steps[step].text?.trimmed, !body.isEmpty,
                  !Self.stepTextSent(lead, step: step) else { continue }
            if let zone = lead.zone {
                let h = zone.hour(at: Date())
                guard h >= settings.startHour, h < settings.endHour else { continue }
            }
            let text = Merge.fill(body, lead: lead, rep: settings.repName)
            do {
                try await phone.sendText(text, to: mobile, from: from)
                Self.markStepText(lead, step: step)
                Log.add("text", "\(lead.name): Day \(settings.cadence.steps[step].day) text sent without a call")
                try? await Salesforce.logText(leadID: lead.id, step: settings.cadence.steps[step].day, body: text)
            } catch {
                Log.add("text", "\(lead.name): Day \(settings.cadence.steps[step].day) text failed: \(error.localizedDescription)")
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private static func stepKey(_ lead: Lead, _ step: Int) -> String { "seqText-\(History.key(lead.id))-\(step)" }
    private static func stepTextSent(_ lead: Lead, step: Int) -> Bool { UserDefaults.standard.object(forKey: stepKey(lead, step)) != nil }
    private static func markStepText(_ lead: Lead, step: Int) {
        UserDefaults.standard.set(Date(), forKey: stepKey(lead, step))
        UserDefaults.standard.set(Date(), forKey: "seqTextDay-\(History.key(lead.id))")
    }
    static func sequenceTextSent(_ lead: Lead, on day: Date) -> Bool {
        (UserDefaults.standard.object(forKey: "seqTextDay-\(History.key(lead.id))") as? Date).map { Calendar.current.isDate($0, inSameDayAs: day) } ?? false
    }

    func linkedInSentToday(_ lead: Lead) -> Bool {
        linkedInDone.contains(History.key(lead.id)) || today(lead).contains(where: \.linkedInSent)
    }

    /// What the LinkedIn bot is doing, for the screen.
    private(set) var linkedInStatus: String? { didSet { if let l = linkedInStatus { Log.add("linkedin", l) } } }

    /// Day 1: sends the connection request with the sequence's note, in the rep's own Chrome,
    /// while the call rings (like Clarity Live Coach). Skips quietly when it can't.
    /// A person just came on screen: on their LinkedIn day, send the request right away
    /// (once per person per session, so going Back doesn't send twice).
    private func leadShown() {
        prefetchResearch()
        guard isLive, let lead, linkedInTried.insert(History.key(lead.id)).inserted else { return }
        connectOnLinkedIn(lead)
    }

    private var linkedInTried: Set<String> = []

    func connectOnLinkedIn(_ lead: Lead) {
        guard LinkedInBot.isOn else { return Log.add("linkedin", "\(lead.name): Auto LinkedIn Connect is off") }
        guard let note = currentStep(for: lead)?.linkedInNote?.nonBlankString else {
            return Log.add("linkedin", "\(lead.name): no LinkedIn step today (sequence step \(todayStep(for: lead).map { String($0 + 1) } ?? "none"))")
        }
        guard !linkedInSentToday(lead) else { return Log.add("linkedin", "\(lead.name): already sent today") }
        let text = LinkedInBot.note(Merge.fill(note, lead: lead, rep: settings.repName))
        Task {
            // The list load can miss the field; ask Salesforce for it directly.
            var raw = lead.linkedIn
            if Self.profileURL(raw) == nil { raw = await Salesforce.linkedIn(of: lead) }
            let profile = Self.profileURL(raw)

            // The automatic sender can't run (permission, limits, weekend...): just open them in Chrome
            // with the note on the clipboard, like before. No permission needed for that.
            var blocker = LinkedInBot.whyNot
            if blocker == nil { blocker = await LinkedInBot.checkChrome() }
            if let why = blocker {
                openForHand(lead, profile: profile, note: text, because: why)
                return
            }
            var url = profile
            if url == nil {
                linkedInStatus = "LinkedIn: searching for \(lead.name) in Chrome…"
                url = await LinkedInBot.findProfile(name: lead.name, company: lead.company)
            }
            guard let url else {
                openForHand(lead, profile: nil, note: text, because: LinkedInBot.chromeProblem ?? "couldn't find their profile automatically")
                return
            }
            linkedInStatus = "LinkedIn: opening \(lead.name)'s profile in Chrome…"
            LinkedInBot.personKey = History.key(lead.id)
            let result = await LinkedInBot.connect(profile: url, note: text, company: lead.company, name: lead.name) { [weak self] s in
                self?.linkedInStatus = s
            }
            switch result {
            case .sent: linkedInStatus = "LinkedIn: request sent to \(lead.name)."; markLinkedInSent(leadID: lead.id)
            case .pending: linkedInStatus = "LinkedIn: already requested."; markLinkedInSent(leadID: lead.id)
            case .alreadyConnected: linkedInStatus = "LinkedIn: already connected."; markLinkedInSent(leadID: lead.id)
            case .skipped(let why): openForHand(lead, profile: url, note: text, because: why)
            case .blocked(let why): linkedInStatus = "LinkedIn paused for 2 hours: \(why)."
            }
        }
    }

    /// Opens their LinkedIn (profile, or a search for them) in Chrome with the note copied, for the
    /// rep to click Connect > Add a note > paste. Used whenever the automatic sender can't finish.
    private func openForHand(_ lead: Lead, profile: URL?, note: String, because why: String) {
        var target = profile
        if target == nil {
            var c = URLComponents(string: "https://www.linkedin.com/search/results/people/")!
            c.queryItems = [URLQueryItem(name: "keywords", value: "\(lead.name) \(lead.company)")]
            target = c.url
        }
        guard let target else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(note, forType: .string)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            NSWorkspace.shared.open([target], withApplicationAt: chrome, configuration: config)
        } else {
            NSWorkspace.shared.open(target)
        }
        linkedInStatus = "LinkedIn: opened \(lead.name) in Chrome, note copied. Click Connect > Add a note > ⌘V > Send. (Auto-send didn't run: \(why).)"
        markLinkedInSent(leadID: lead.id)
    }

    static func profileURL(_ raw: String?) -> URL? {
        guard var s = raw?.trimmed, s.lowercased().contains("linkedin.com/in/") else { return nil }
        if s.lowercased().hasPrefix("http://") { s = "https://" + s.dropFirst(7) }
        if !s.lowercased().hasPrefix("https://") { s = "https://" + s }
        return URL(string: s)
    }

    /// The rep sent today's LinkedIn request. Recorded on today's call (and in Salesforce).
    func markLinkedInSent() {
        guard let lead else { return }
        markLinkedInSent(leadID: lead.id)
    }

    func markLinkedInSent(leadID: String) {
        linkedInDone.insert(History.key(leadID))
        if let a = attempt, History.key(a.leadID) == History.key(leadID) {
            attempt?.linkedInSent = true
            return
        }
        guard let lead = queue.first(where: { History.key($0.id) == History.key(leadID) }) else { return }
        if var last = today(lead).last {
            last.linkedInSent = true
            last.needsSync = true
            store.save(last)
            syncNow()
        }
    }

    /// Pause: stops a countdown now, and stops auto-dial after the current call. Resume restarts it.
    /// A call-twice redial that's waiting because the rep paused. Resuming makes it first.
    private(set) var pendingRedial = false
    /// The rep pressed Pause during a call: a second call that comes due waits for Resume.
    private var holdRedial = false

    /// Pause is a real pause: nothing is skipped or dropped. A countdown stops on the same person;
    /// a call in progress finishes; a call-twice redial that was due waits and goes first on resume.
    func togglePause() {
        paused.toggle()
        holdRedial = paused && [.dialing, .live].contains(state)
        if paused {
            if isCountdown { go(.ready) }
            // Paused in the short gap before the second call: keep it for later.
            if state == .dialing, attempt == nil { pendingRedial = true; go(.ready) }
        } else if state == .ready, settings.autoDial {
            resume()
        }
    }

    private func resume() {
        if pendingRedial {
            pendingRedial = false
            call(isRedial: true)
        } else {
            countdown(settings.countdown)
        }
    }

    func pause() { if !paused { togglePause() } }

    /// Start auto-dialing: calls this person now, then each next one after the countdown.
    func startAutoDialing() {
        paused = false
        holdRedial = false
        if pendingRedial, state == .ready {
            pendingRedial = false
            return call(isRedial: true)
        }
        if state == .ready || isCountdown { call() }
    }

    func stopAutoDialing() { pause() }

    /// A due AI callback still respects Do Not Call, a missing number and calling hours,
    /// but not the sequence's "not due yet" or "already called today".
    private static func callbackOK(_ why: Skip?) -> Bool {
        guard let why else { return true }
        switch why {
        case .notDue, .calledToday, .finished: return true
        default: return false
        }
    }

    /// Callbacks that came due while dialing jump to next in line.
    private func pullDueCallbacks() {
        let after = index + 1
        guard after <= queue.count else { return }
        let tail = queue[after...]
        let due = tail.filter { FollowUps.isDue($0.id) }
        guard !due.isEmpty else { return }
        queue = Array(queue[..<after]) + due + tail.filter { !FollowUps.isDue($0.id) }
    }

    private func advance(autoDial: Bool = true) {
        pullDueCallbacks()
        index += 1
        // Re-check as we go: calling hours change during the day.
        while let l = lead, let why = Rules.skip(l, settings, history), !(FollowUps.isDue(l.id) && Self.callbackOK(why)) {
            skipped.append(SkippedLead(lead: l, reason: why))
            queue.remove(at: index)
        }
        guard lead != nil else { return go(.finished) }
        leadShown()
        guard autoDial, settings.autoDial, !paused else { return go(.ready) }
        countdown(settings.countdown)
    }

    private func countdown(_ seconds: Int) {
        guard seconds > 0 else { go(.ready); return call() }
        go(.countdown(seconds))
        task = Task { [weak self] in
            for left in stride(from: seconds, through: 1, by: -1) {
                // Paused or skipped before this task got to run: don't put the countdown back.
                if Task.isCancelled { return }
                self?.state = .countdown(left)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            self?.call()
        }
    }
}
