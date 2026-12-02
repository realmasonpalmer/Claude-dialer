import AppKit
import SwiftUI

/// The one screen: who, what to say, and one primary action.
struct DialerView: View {
    @Environment(Store.self) private var store
    @Environment(Updater.self) private var updater
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @State private var lists: [Salesforce.ListView] = []
    @State private var breathing: BreathingTechnique?
    @State private var showCalendar = false
    @AppStorage("calendlyURL") private var calendlyURL = "https://calendly.com/clarity_consulting"
    @AppStorage("showBoard") private var showBoard = true
    @State private var listError: String?

    var body: some View {
        // Left 25%: awareness (the board). Middle 55%: attention (who, what to say). Right 20%: action
        // (booking + the phone). The phone never goes below 300 points; the middle takes what's left.
        GeometryReader { g in
        let right = max(300, g.size.width * 0.20)
        let left = showBoard ? g.size.width * 0.25 : 0
        HStack(spacing: 0) {
            if showBoard {
                LeadBoard(lists: lists, reloadLists: loadLists)
                    .frame(width: left)
                Divider()
            }
            VStack(spacing: 0) {
                TopBar(lists: lists, listError: listError, reloadLists: loadLists, showBoard: $showBoard)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let m = updater.message {
                            Label(m, systemImage: "arrow.down.circle").foregroundStyle(.secondary).font(.callout)
                        }
                        if let m = session.linkedInStatus {
                            Label(m, systemImage: "person.badge.plus").foregroundStyle(.secondary).font(.callout)
                        }
                        if let m = session.message {
                            Label(m, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange).font(.callout)
                        }
                        content
                    }
                    .padding(20)
                }
                // Breathing: a lower third above Outbound Settings; voicemail and the phone stay usable.
                if let t = breathing {
                    Divider()
                    BreathingView(technique: t, close: { breathing = nil }, switchTo: { breathing = $0 })
                        .id(t)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Divider()
                OutboundPanel()
                    .background(Brand.navy)
                Divider()
                ActionBar(breathing: $breathing)
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .background(Brand.navy)
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.3), value: breathing)
            Divider()
            VStack(spacing: 0) {
                VoicemailDayBanner()
                HStack(spacing: 8) {
                Button { showCalendar.toggle() } label: {
                        Label(showCalendar ? "Back to phone" : "Book meeting", systemImage: showCalendar ? "phone.fill" : "calendar")
                            .frame(maxWidth: .infinity)
                    }
                    // Always visible; green while someone's on the line (the moment to book).
                    .buttonStyle(BrandPrimaryButton(color: !showCalendar && session.state == .live ? Brand.go : Brand.quiet))
                    CalendarSettingsButton()
                }
                .padding(10)
                OliverTimes()
                Divider()
            AircallPhoneView()
                .overlay {
                    // Calendly over the phone, with the person on screen's name and email filled in.
                    if showCalendar, let url = calendlyLink {
                        WebPage(url: url).id(url).transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: showCalendar)
            }
            .frame(width: right)
        }
        }
        .task { await loadLists() }
    }

    private var calendlyLink: URL? {
        guard var c = URLComponents(string: calendlyURL.trimmingCharacters(in: .whitespaces)) else { return nil }
        if let l = session.lead {
            var q = c.queryItems ?? []
            q.append(URLQueryItem(name: "name", value: l.name))
            if let e = l.email, !e.isEmpty { q.append(URLQueryItem(name: "email", value: e)) }
            c.queryItems = q
        }
        return c.url
    }

    @ViewBuilder private var content: some View {
        switch session.state {
        case .idle:
            Empty(title: "Pick a list to start", text: "Choose a Salesforce list view at the top. Connect Salesforce and Aircall in Settings (⌘,) first.")
        case .loading:
            ProgressView("Loading list…").frame(maxWidth: .infinity, minHeight: 200)
        case .finished:
            Empty(title: "List done", text: "Nobody left to call right now. \(session.skipped.count) skipped (see below).")
            SkippedList()
        default:
            if CallCoach.shared.hasCard {
                CoachCard()
            }
            if let lead = session.lead {
                LeadCard(lead: lead)
                ScriptCard(lead: lead)
            }
        }
    }

    private func loadLists() async {
        guard Salesforce.isConnected else { listError = "Connect Salesforce in Settings."; return }
        do { lists = try await Salesforce.listViews(); listError = nil } catch { listError = error.localizedDescription }
        // Pick up where you left off: reopen the last list.
        if session.list == nil, session.state == .idle, let last = Session.lastList {
            await session.load(last)
        }
    }
}

private struct TopBar: View {
    @Environment(Store.self) private var store
    @Environment(Updater.self) private var updater
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    let lists: [Salesforce.ListView]
    let listError: String?
    let reloadLists: () async -> Void
    @Binding var showBoard: Bool

    var body: some View {
        HStack(spacing: 12) {
            Button { withAnimation { showBoard.toggle() } } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("b", modifiers: .command)
            .help(showBoard ? "Hide the board (⌘B)" : "Show the board (⌘B)")
            if !showBoard { ListPicker(lists: lists, reloadLists: reloadLists) }
            if let listError { Text(listError).font(.caption).foregroundStyle(.orange).lineLimit(1) }
            Spacer(minLength: 8)
            // Narrow window: drop words before anything wraps. Every variant is one line.
            ViewThatFits(in: .horizontal) {
                trailing(labels: true, stats: .full)
                trailing(labels: false, stats: .full)
                trailing(labels: false, stats: .compact)
                trailing(labels: false, stats: .hidden)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }
}

extension TopBar {

    /// Pause, Update and today's numbers, at one of several widths.
    @ViewBuilder
    func trailing(labels: Bool, stats: TodayStrip.Style) -> some View {
        HStack(spacing: 10) {
            if updater.updating {
                ProgressView().controlSize(.small)
                if labels { Text("Updating…").font(.caption).foregroundStyle(.secondary) }
            } else if updater.available {
                Button { updater.update() } label: {
                    if labels { Label("Update", systemImage: "arrow.down.circle.fill") } else { Image(systemName: "arrow.down.circle.fill") }
                }
                .buttonStyle(BrandPrimaryButton())
                .help("A new build is ready. Installs it and reopens the app (1–3 minutes).")
            }
            SalesforceStatus()
            if stats != .hidden {
                TodayStrip(style: stats).onTapGesture { openWindow(id: "metrics") }.help("Today. Click for Metrics (⇧⌘M)")
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// Today's numbers, always visible.
struct TodayStrip: View {
    enum Style { case full, compact, hidden }
    @Environment(Store.self) private var store
    var style: Style = .full

    var body: some View {
        let s = Metrics.summary(store.attempts.filter { Period.today.contains($0.dialedAt) })
        HStack(spacing: style == .full ? 14 : 10) {
            if style == .full {
                stat("\(s.dials)", "dials")
                stat("\(s.connects)", "pickups · \(s.connectRate.percent)")
                stat("\(s.meetings)", "meetings · \(s.meetingRate.percent)")
            } else {
                stat("\(s.dials)", "dials")
                stat("\(s.connects)", "pickups")
                stat("\(s.meetings)", "mtgs")
            }
        }
        .font(.callout)
        .lineLimit(1)
        .fixedSize()
    }

    private func stat(_ v: String, _ l: String) -> some View {
        HStack(spacing: 4) { Text(v).bold().monospacedDigit(); Text(l).foregroundStyle(.secondary) }
    }
}

private struct LeadCard: View {
    @Environment(Store.self) private var store
    @Environment(Session.self) private var session
    let lead: Lead

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(lead.name).font(.system(size: 26, weight: .semibold))
                    Spacer()
                    if let url = Salesforce.recordURL(lead.id) {
                        Link(destination: url) { Label("Salesforce", systemImage: "arrow.up.right.square") }
                    }
                }
                Text([lead.title, lead.company].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.title3).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    if let n = lead.dialNumber {
                        Label(n + (lead.mobile.nonBlank != nil ? "  mobile" : ""), systemImage: "phone").monospacedDigit()
                    }
                    if let z = lead.zone { Label("\(z.timeString(at: Date())) \(z.label)", systemImage: "clock") }
                    if !lead.status.isEmpty { Label(lead.status, systemImage: "tag") }
                }
                .font(.callout).foregroundStyle(.secondary)
                Text(lastTouch).font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    /// "Last contacted 2 days ago (Voicemail)"
    private var lastTouch: String {
        let today = Calendar.current.startOfDay(for: Date())
        let before = session.history.dates(lead.id).filter { $0 < today }.sorted()
        guard let last = before.last else { return "Never contacted" }
        let outcome = store.attempts(for: lead.id).last(where: { $0.isLogged && $0.dialedAt < today })?.outcome?.label
        return "Last contacted \(last.formatted(.relative(presentation: .named)))" + (outcome.map { " (\($0))" } ?? "")
    }
}

/// Where this person is in the sequence: done (green), current (blue), upcoming (grey).
private struct TodayCard: View {
    @Environment(Store.self) private var store
    @Environment(Session.self) private var session
    let lead: Lead

    private static let done = Color(red: 0.30, green: 0.62, blue: 0.42)

    var body: some View {
        let steps = store.settings.cadence.steps
        if let current = session.todayStep(for: lead), steps.indices.contains(current) {
            let overdue: Int = { if case .due(_, let d) = session.plan(for: lead) { return d } else { return 0 } }()
            Card {
                VStack(alignment: .leading, spacing: 14) {
                    if overdue > 0 {
                        HStack {
                            Spacer()
                            Text("\(overdue) day\(overdue == 1 ? "" : "s") overdue").font(.caption).foregroundStyle(Brand.stop)
                        }
                    }
                    track(steps, current: current)
                }
            }
        }
    }

    private func track(_ steps: [Step], current: Int) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { i, step in
                VStack(spacing: 6) {
                    node(i, current: current)
                    Text("Day \(step.day)").font(.callout.weight(i == current ? .bold : .regular))
                        .foregroundStyle(i == current ? .primary : .secondary)
                    Text(i < current ? "Done" : i == current ? "Current" : "Upcoming")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize()
                if i < steps.count - 1 {
                    Rectangle().fill(i < current ? Self.done : Color.secondary.opacity(0.3))
                        .frame(height: 3).frame(maxWidth: .infinity)
                        .padding(.top, 13)
                }
            }
        }
    }

    private func node(_ i: Int, current: Int) -> some View {
        ZStack {
            if i < current {
                Circle().fill(Self.done)
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            } else if i == current {
                Circle().fill(Brand.blue)
                Text("\(i + 1)").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            } else {
                Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 2)
                Text("\(i + 1)").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 28, height: 28)
    }

    private var profileURL: URL {
        if let raw = lead.linkedIn?.trimmed, raw.lowercased().contains("linkedin.com") {
            let s = raw.hasPrefix("http") ? raw : "https://" + raw
            if let u = URL(string: s) { return u }
        }
        var c = URLComponents(string: "https://www.linkedin.com/search/results/people/")!
        c.queryItems = [URLQueryItem(name: "keywords", value: "\(lead.name) \(lead.company)")]
        return c.url!
    }
}

/// What the coach says to say right now (after Help me). Big words to read out loud, one small why.
private struct CoachCard: View {
    @Environment(Session.self) private var session
    private var coach: CallCoach { CallCoach.shared }

    var body: some View {
        Card(script: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Coach", systemImage: "sparkles").font(.headline).foregroundStyle(Brand.teal)
                    Spacer()
                    if coach.isThinking { ProgressView().controlSize(.small) }
                    Button("Ask again") { session.askCoach() }
                        .buttonStyle(BrandQuietButton())
                        .disabled(coach.isThinking)
                    Button { coach.clear() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Hide")
                }
                switch coach.status {
                case .failed(let why):
                    Text(why).foregroundStyle(.orange)
                case .thinking where coach.say.isEmpty:
                    Text("Listening…").foregroundStyle(Brand.muted)
                default:
                    Text(coach.say)
                        .font(.system(size: 22, weight: .semibold))
                        .frame(maxWidth: 500, alignment: .leading)
                        .foregroundStyle(Brand.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if !coach.why.isEmpty {
                        Text(coach.why).font(.callout).foregroundStyle(Brand.muted)
                    }
                }
            }
        }
    }
}

/// The script. Click it to edit; Save shares it with everyone using it.
private struct ScriptCard: View {
    @Environment(Store.self) private var store
    @Environment(ScriptSync.self) private var sync
    let lead: Lead
    @State private var editing = false
    @State private var name = ""
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        Card(script: true) {
            VStack(alignment: .leading, spacing: 10) {
                header
                if editing { editor } else { reading }
            }
        }
        .onChange(of: store.script?.id) { _, _ in editing = false }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // One tab per saved script: click to swap. Right-click a tab to delete it.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.scripts) { sc in
                        let on = sc.id == store.script?.id
                        Button { store.selectedScriptID = sc.id; editing = false } label: {
                            Text(sc.name).font(.callout.weight(on ? .semibold : .regular)).lineLimit(1)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .foregroundStyle(on ? Brand.text : Brand.subtext)
                                .background(on ? Brand.blue : Brand.quiet, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Delete \"\(sc.name)\"", role: .destructive) {
                                store.scripts.removeAll { $0.id == sc.id }
                            }
                            .disabled(store.scripts.count < 2)
                        }
                    }
                    Button {
                        var sc = Script(name: "Script \(store.scripts.count + 1)", body: "")
                        sc.updatedAt = Date()
                        store.scripts.append(sc)
                        store.selectedScriptID = sc.id
                        startEditing()
                    } label: { Label("New", systemImage: "plus") }
                        .buttonStyle(BrandQuietButton())
                }
            }
            if store.script?.needsPublish == true {
                Label("Sharing…", systemImage: "icloud.and.arrow.up").font(.caption).foregroundStyle(.orange)
                    .help(sync.status)
            } else if store.script?.sharedDocID != nil {
                Label("Shared with team", systemImage: "person.2").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if !editing {
                Button { startEditing() } label: { Label("Edit", systemImage: "pencil") }
                    .buttonStyle(.borderless).font(.caption)
            }
        }
    }

    private var reading: some View {
        Text(LocalizedStringKey(store.script?.render(for: lead, rep: store.settings.repName) ?? "Click to add a script."))
            .font(.system(size: 17)).lineSpacing(5)
            // About 8 words a line (~45 characters at 17 pt), so the eye never travels far.
            .frame(maxWidth: 390, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { startEditing() }
            .help("Click to edit")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Script name", text: $name).textFieldStyle(.roundedBorder).font(.headline)
            TextEditor(text: $draft)
                .font(.system(size: 16)).lineSpacing(4)
                .frame(minHeight: 320)
                .focused($focused)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            HStack {
                Text("Merge fields: " + Merge.fields.map { "{{\($0)}}" }.joined(separator: " ") + " · **bold** works")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                Button("Share with team") { save(share: true) }
                    .buttonStyle(BrandQuietButton())
                    .help("Saves and updates this script for everyone on the team.")
                Button("Save") { save() }
                    .buttonStyle(BrandPrimaryButton())
                    .keyboardShortcut("s", modifiers: .command)
                    .help("⌘S. Saves on this Mac only.")
            }
        }
    }

    private func startEditing() {
        guard let s = store.script else { return }
        name = s.name
        draft = s.body
        editing = true
        focused = true
    }

    private func save(share: Bool = false) {
        if let id = store.script?.id { sync.save(id, name: name, body: draft, share: share) }
        editing = false
    }
}

private struct SkippedList: View {
    @Environment(Session.self) private var session
    var body: some View {
        let groups = Dictionary(grouping: session.skipped, by: \.reason.label).sorted { $0.value.count > $1.value.count }
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("SKIPPED").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(groups, id: \.key) { g in
                    HStack { Text(g.key); Spacer(); Text("\(g.value.count)").monospacedDigit().foregroundStyle(.secondary) }
                }
                if groups.isEmpty { Text("None").foregroundStyle(.secondary) }
            }
        }
    }
}

private struct Empty: View {
    let title: String, text: String
    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.title2.weight(.semibold))
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }
}

/// The bottom bar. Changes with the call state; ⏎ is always the next sensible step.
private struct ActionBar: View {
    @Environment(Store.self) private var store
    @Environment(Session.self) private var session
    @Binding var breathing: BreathingTechnique?

    /// Auto-dialing is on and running (not stopped by the rep).
    private var running: Bool { store.settings.autoDial && !session.paused && session.state != .ready }

    var body: some View {
        HStack(spacing: 10) {
            // One main button, always in the same place: Start / Pause auto-dialing (or Call).
            if running {
                primary("Pause auto-dialing", "pause.fill") { session.stopAutoDialing() }
                    .keyboardShortcut("p", modifiers: .command)
                    .help("⌘P. The current call finishes, then it stays on the next person.")
            } else if session.state == .ready {
                if store.settings.autoDial {
                    primary(session.pendingRedial ? "Resume: call again" : "Start auto-dialing", "play.fill") { session.startAutoDialing() }
                        .keyboardShortcut("p", modifiers: .command)
                        .help("Calls this person now, then each next one after a \(store.settings.countdown)s countdown. ⌘P pauses.")
                } else {
                    primary("Call", "phone.fill") { session.call() }
                }
            }
            switch session.state {
            case .ready:
                Button("Next") { session.skip() }.keyboardShortcut(.rightArrow, modifiers: .command).buttonStyle(BrandQuietButton())
                Button("Back") { session.back() }.keyboardShortcut(.leftArrow, modifiers: .command).disabled(session.index == 0).buttonStyle(BrandQuietButton())
            case .countdown(let n):
                Text("Calling in \(n)…").font(.headline).monospacedDigit()
                Button("Call now") { session.call() }.buttonStyle(BrandQuietButton())
                Button("Next") { session.skip() }.keyboardShortcut(.rightArrow, modifiers: .command).buttonStyle(BrandQuietButton())
            case .dialing, .live:
                // Same left-to-right spot as Next / Back, so nothing jumps when a call starts.
                Button(role: .destructive) { session.hangUp() } label: { Label("Hang up", systemImage: "phone.down.fill") }
                    .keyboardShortcut(".", modifiers: .command)
                    .buttonStyle(BrandPrimaryButton(color: Brand.stop))
                if store.settings.voicemailDrop, let vm = session.currentStep?.voicemail {
                    Button { session.dropVoicemail() } label: {
                        Label(session.attempt?.voicemailDropped == true ? "\(vm) dropped" : "Drop \(vm)", systemImage: "recordingtape")
                    }
                    .buttonStyle(BrandQuietButton())
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(session.attempt?.voicemailDropped == true)
                }
                CallClock(since: session.attempt?.answeredAt ?? session.attempt?.dialedAt, live: session.state == .live)
            default:
                EmptyView()
            }
                if AIAgent.shared.active {
                    Button { AIAgent.shared.stop() } label: { Label("Take over", systemImage: "person.wave.2") }
                        .buttonStyle(BrandPrimaryButton(color: Brand.stop)).fixedSize()
                        .help("The AI agent stops. Your mic is back on the call.")
                }
                if !AIAgent.shared.status.isEmpty {
                    Text(AIAgent.shared.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Button { session.askCoach() } label: {
                    Label(CallCoach.shared.isThinking ? "Thinking…" : "Help me (space bar)", systemImage: "sparkles")
                }
                .buttonStyle(BrandPrimaryButton(color: Brand.blue))
                .keyboardShortcut("j", modifiers: .command)
                .disabled(CallCoach.shared.isThinking || !isCall)
                .help("Spacebar (or ⌘J). Opus reads the whole call so far and tells you what to say next to get the meeting.")
                Button { breathing = breathing == nil ? .relaxing : nil } label: {
                    Label("Breathe", systemImage: "wind")
                }
                .buttonStyle(BrandQuietButton()).fixedSize()
                .help("Breathing exercise over the phone panel. Arrows beside the circle switch 4-7-8 and box.")
            Spacer()
        }
    }

    private var isCall: Bool { session.state == .dialing || session.state == .live }

    private func primary(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).frame(minWidth: 180) }
            .buttonStyle(BrandPrimaryButton()).controlSize(.large)
            .keyboardShortcut(.defaultAction)
    }
}

private struct CallClock: View {
    let since: Date?
    let live: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let secs = Int(ctx.date.timeIntervalSince(since ?? ctx.date))
            HStack(spacing: 8) {
                Circle().fill(live ? .green : .orange).frame(width: 9, height: 9)
                Text(live ? "Live" : "Ringing").font(.headline)
                Text(String(format: "%d:%02d", secs / 60, secs % 60)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}


/// Icon and title with a small gap (the default label spacing is wide for chips).
private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}


/// Whether calls are reaching Salesforce: a green check with the last one logged, or how many
/// are waiting (saved on this Mac, retried every minute).
private struct SalesforceStatus: View {
    @Environment(Store.self) private var store
    @Environment(Session.self) private var session

    var body: some View {
        let waiting = store.unsynced.count
        if waiting > 0 {
            Label("\(waiting) waiting for Salesforce", systemImage: "exclamationmark.icloud")
                .font(.caption).foregroundStyle(.orange)
                .help(session.message ?? "Saved on this Mac; retried every minute.")
        } else if let last = session.lastSynced {
            Label("Logged", systemImage: "checkmark.icloud")
                .font(.caption).foregroundStyle(.green)
                .help("Last call logged in Salesforce: \(last.name) at \(last.at.formatted(date: .omitted, time: .shortened))")
        }
    }
}

/// Leads / Contacts tabs, the list menu, "1 of N" and reload. Sits above the board (or in the
/// top bar when the board is hidden).
struct ListPicker: View {
    @Environment(Session.self) private var session
    let lists: [Salesforce.ListView]
    let reloadLists: () async -> Void
    @State private var pickedTab: SFObject = .lead

    /// Which tab is showing: the open list's object, or the one picked before any list opened.
    private var tab: SFObject { session.list?.object ?? pickedTab }

    private func switchTab(_ o: SFObject) {
        pickedTab = o
        guard o != session.list?.object else { return }
        if let v = Session.lastList(for: o) ?? lists.first(where: { $0.object == o }) { Task { await session.load(v) } }
    }

    var body: some View {
        HStack(spacing: 12) {
            // Leads or Contacts: each tab has its own lists and its own board (its own stages).
            Picker("", selection: Binding(get: { tab }, set: { switchTab($0) })) {
                Text("Leads").tag(SFObject.lead)
                Text("Contacts").tag(SFObject.contact)
            }
            .pickerStyle(.segmented).fixedSize()
            .disabled(session.state == .live || session.state == .dialing)
            .help("Switch between your Lead lists and Contact lists")
            Menu {
                ForEach(lists.filter { $0.object == tab }) { v in Button(v.label) { Task { await session.load(v) } } }
                Divider()
                Button("Refresh lists") { Task { await reloadLists() } }
            } label: {
                Text(session.list?.label ?? "Choose a list").font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: 280, alignment: .leading)
            .layoutPriority(1)

            if session.list != nil, session.state != .loading {
                Text("\(min(session.index + 1, session.queue.count)) of \(session.queue.count)")
                    .foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                Button { if let v = session.list { Task { await session.load(v) } } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Reload list")
            }
        }
    }
}

/// Top of the phone pane: is today a voicemail day for the person on screen? So if the
/// automatic drop misses, you know whether to drop one yourself.
struct VoicemailDayBanner: View {
    @Environment(Session.self) private var session
    var body: some View {
        let vm = session.lead == nil ? nil : session.currentStep?.voicemail
        let dropped = session.attempt?.voicemailDropped == true
        HStack(spacing: 8) {
            Image(systemName: vm == nil ? "voicemail" : dropped ? "checkmark.circle.fill" : "recordingtape")
            Text(session.lead == nil ? "Voicemail: pick a list"
                 : vm.map { dropped ? "Voicemail dropped: \($0)" : "Voicemail day: drop \($0)" } ?? "No voicemail today")
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(vm == nil ? Brand.muted : Brand.text)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(vm == nil ? Brand.card : (dropped ? Brand.go : Brand.blue).opacity(0.85))
    }
}

/// Oliver's next open times, in your time and the lead's. Read from your Mac's Calendar.
struct OliverTimes: View {
    @Environment(Session.self) private var session
    private var oc: OliverCalendar { OliverCalendar.shared }
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Oliver is free").font(.caption.weight(.bold)).foregroundStyle(Brand.teal)
                Spacer()
                if oc.slots.count > 4 {
                    Button(expanded ? "Less" : "More") { expanded.toggle() }.buttonStyle(.borderless).font(.caption)
                }
            }
            if !oc.status.isEmpty { Text(oc.status).font(.caption).foregroundStyle(Brand.muted) }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, day in
                VStack(alignment: .leading, spacing: 2) {
                    Text(day.label).font(.caption.weight(.semibold)).foregroundStyle(Brand.subtext)
                    ForEach(day.slots) { s in
                        HStack(spacing: 6) {
                            Text(s.start.formatted(date: .omitted, time: .shortened)).monospacedDigit()
                            if let theirs = theirTime(s.start) {
                                Text("· \(theirs) theirs").foregroundStyle(Brand.muted)
                            }
                        }
                        .font(.callout)
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        .onAppear { if oc.slots.isEmpty && oc.status.isEmpty { oc.start() } }
    }

    /// The first 2 days with up to 3 times each, or everything when expanded.
    private var shown: [(label: String, slots: [OliverCalendar.Slot])] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: oc.slots) { cal.startOfDay(for: $0.start) }.sorted { $0.key < $1.key }
        let days = expanded ? groups : Array(groups.prefix(2))
        return days.map { d, s in
            let label = cal.isDateInToday(d) ? "Today" : cal.isDateInTomorrow(d) ? "Tomorrow" : d.formatted(.dateTime.weekday(.wide))
            return (label, expanded ? s : Array(s.prefix(3)))
        }
    }

    private func theirTime(_ d: Date) -> String? {
        guard let z = session.lead?.zone?.timeZone, z.secondsFromGMT(for: d) != TimeZone.current.secondsFromGMT(for: d) else { return nil }
        let f = DateFormatter()
        f.timeZone = z
        f.dateFormat = "h:mm a"
        return f.string(from: d)
    }
}

/// The gear next to Book meeting: which calendar is Oliver's, and the Calendly link.
struct CalendarSettingsButton: View {
    @State private var open = false
    @AppStorage("calendlyURL") private var calendlyURL = "https://calendly.com/clarity_consulting"
    private var oc: OliverCalendar { OliverCalendar.shared }

    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "gearshape.fill").frame(height: 18) }
            .buttonStyle(BrandQuietButton())
            .help("Calendar settings")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Calendar settings").font(.headline)
                    Text("Which calendar is Oliver's?").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if oc.calendars.isEmpty {
                        Text("No calendars yet. Allow Calendar access in System Settings > Privacy & Security > Calendars.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(oc.calendars, id: \.id) { c in
                                Toggle("\(c.title) · \(c.source)", isOn: Binding(
                                    get: { oc.chosenIDs.contains(c.id) },
                                    set: { on in
                                        var s = oc.chosenIDs
                                        if on { s.insert(c.id) } else { s.remove(c.id) }
                                        oc.chosenIDs = s
                                    }))
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    Text("None picked: any calendar named \"Oliver\" is used.").font(.caption).foregroundStyle(.secondary)
                    Divider()
                    Text("Calendly link").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    TextField("https://calendly.com/…", text: $calendlyURL).textFieldStyle(.roundedBorder)
                    Button("Refresh times") { oc.refresh() }.buttonStyle(BrandQuietButton())
                }
                .padding(16)
                .frame(width: 320)
            }
    }
}
