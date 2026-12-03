import SwiftUI

/// Outbound Settings, at the bottom of the dialer: numbers, calling options, follow-up.
/// The same settings as Settings > Calling, where you use them, between calls.
struct OutboundPanel: View {
    @Environment(Store.self) private var store
    @Environment(Session.self) private var session
    @AppStorage("outboundOpen") private var open = true
    @AppStorage("linkedInBotOn") private var linkedInOn = true
    @State private var numbers: [Aircall.Number] = []
    @State private var editingAI = false

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    Image(systemName: "slider.horizontal.3").foregroundStyle(Look.accent)
                    Text("Outbound Settings").font(CardStyle.title)
                    Spacer()
                    if !open { Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) { callsFrom; textsFrom }
                    VStack(alignment: .leading, spacing: 12) { callsFrom; textsFrom }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) { callingBox; followUpBox }
                    VStack(alignment: .leading, spacing: 12) { callingBox; followUpBox }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .task { numbers = (try? await Aircall.numbers()) ?? [] }
        // Who's on the list depends on these: reload between calls so the change shows.
        .onChange(of: store.settings.mobileOnly) { reloadIfIdle() }
        .onChange(of: store.settings.startHour) { reloadIfIdle() }
        .onChange(of: store.settings.endHour) { reloadIfIdle() }
    }

    private var summary: String {
        let s = store.settings
        return [s.autoDial ? "Auto dial" : "Manual dial", s.callTwice ? "Call twice" : nil,
                s.mobileOnly ? "Mobile only" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func reloadIfIdle() {
        guard let list = session.list, [.ready, .finished].contains(session.state) else { return }
        Task { await session.load(list) }
    }

    // MARK: Numbers

    private var callsFrom: some View {
        @Bindable var store = store
        return field("CALLS GO OUT FROM", icon: "phone") {
            Picker("", selection: $store.settings.fromNumberID) {
                Text("Choose a number").tag(Int?.none)
                ForEach(numbers) { Text("\($0.name)  \($0.digits)").tag(Int?.some($0.id)) }
            }
            .labelsHidden()
            .onChange(of: store.settings.fromNumberID) { _, id in
                store.settings.fromNumberDigits = numbers.first { $0.id == id }?.digits ?? ""
            }
        }
    }

    private var textsFrom: some View {
        @Bindable var store = store
        return field("TEXTS GO OUT FROM", icon: "bubble.left") {
            Picker("", selection: $store.settings.textNumberID) {
                Text("Same as calls").tag(Int?.none)
                ForEach(numbers) { Text("\($0.name)  \($0.digits)").tag(Int?.some($0.id)) }
            }
            .labelsHidden()
        }
    }

    // MARK: Options

    private var callingBox: some View {
        @Bindable var store = store
        return box("Calling Options", icon: "phone") {
            check("Auto Dial", $store.settings.autoDial, "Calls the next person by itself after a countdown. ⌘P pauses.")
            check("Call Twice", $store.settings.callTwice, "If they don't pick up, call once more right away.")
            check("Mobile Only", $store.settings.mobileOnly, "Skip anyone with no Mobile in Salesforce.")
            check("Use AI Agent for Calling", $store.settings.useAIAgent, "When someone picks up, OpenAI's voice agent runs your script on the call. You hear both sides; Take over puts you back on.")
            check("Office background sound", $store.settings.officeAmbience, "Quiet, muffled office chatter under the AI voice. Only the other person hears it.")
            HStack(spacing: 6) {
                Text("Mic movement").font(.callout)
                Slider(value: $store.settings.micMovement, in: 0...2, step: 0.25).frame(maxWidth: 140)
                Text(store.settings.micMovement == 0 ? "Off" : "±\(String(format: "%.1f", 1.5 * store.settings.micMovement)) dB")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            }
            .help("Natural mic-distance changes on the AI voice: slow drift plus an occasional small dip, with a touch less treble when quieter. 0 = off.")
            Picker("AI voice", selection: Binding(
                get: { AIAgent.voices.contains(store.settings.agentVoice) ? store.settings.agentVoice : "meridian" },
                set: { store.settings.agentVoice = $0 })) {
                ForEach(AIAgent.voices, id: \.self) { Text($0.capitalized).tag($0) }
            }
            .controlSize(.small).frame(maxWidth: 200)
            .help("The voice the AI agent talks in on calls.")
            Button { editingAI = true } label: { Label("AI SDR Script / Instructions", systemImage: "text.bubble") }
                .buttonStyle(.bordered).controlSize(.small)
                .help("Your own instructions for the AI agent, like a project's instructions.")
                .sheet(isPresented: $editingAI) { AIInstructions(done: { editingAI = false }).environment(store) }
            HStack(spacing: 6) {
                Image(systemName: "clock").foregroundStyle(.secondary)
                Picker("", selection: $store.settings.startHour) { ForEach(0..<24) { Text(Self.hour($0)).tag($0) } }
                    .labelsHidden().fixedSize()
                Text("to")
                Picker("", selection: $store.settings.endHour) { ForEach(1..<25) { Text(Self.hour($0)).tag($0) } }
                    .labelsHidden().fixedSize()
                Text("their time").foregroundStyle(.secondary)
            }
            .help("Only call people when it's between these times where they are (from their state or area code).")
        }
    }

    private var followUpBox: some View {
        @Bindable var store = store
        return box("Follow-Up", icon: "paperplane") {
            check("Auto Voicemail Drop", $store.settings.voicemailDrop, "Drops that day's recording (Voicemail 1 on Day 1, Voicemail 2 on Day 3). Press ⌘D at the beep.")
            check("Auto LinkedIn Connect", $linkedInOn, "On Day 1, sends the connection request with your note in Chrome as soon as the person loads. Max 20 a day, 100 a week; pauses itself on any LinkedIn warning.")
            Label("Texts and LinkedIn follow the Day 1 / 3 / 5 sequence", systemImage: "calendar")
                .font(.callout).foregroundStyle(.secondary)
            SettingsLink { Text("Edit sequence…") }
                .buttonStyle(.link).font(.callout)
        }
    }

    // MARK: Pieces

    static func hour(_ h: Int) -> String {
        h == 24 ? "midnight" : "\(h % 12 == 0 ? 12 : h % 12)\(h < 12 ? "am" : "pm")"
    }

    private func check(_ title: String, _ value: Binding<Bool>, _ help: String) -> some View {
        Toggle(title, isOn: value).toggleStyle(BlueCheck()).help(help)
    }

    private func field<C: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func box<C: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.body.weight(.semibold))
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .overlay(RoundedRectangle(cornerRadius: Look.radius).stroke(Brand.controlEdge, lineWidth: 1))
    }

}


/// Where the rep writes the AI agent's instructions, like a project's instructions.
struct AIInstructions: View {
    var done: () -> Void = {}
    @Environment(Store.self) private var store
    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 8) {
            Text("AI SDR Script / Instructions").font(.headline)
            Text("Tell the AI who it is, how to talk and what to say. {{Script}} adds the script on screen. {{FirstName}}, {{Company}} and other merge fields work.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $store.settings.agentPrompt)
                .font(.body).foregroundStyle(.primary)
                .scrollContentBackground(.hidden).padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .frame(minWidth: 560, minHeight: 380)
            HStack {
                Button("Reset to default") { store.settings.agentPrompt = OutboundSettings.defaultAgentPrompt }
                Spacer()
                Text("Saves as you type").font(.caption).foregroundStyle(.secondary)
                Button("Done") { done() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
