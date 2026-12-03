import AppKit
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
    @State private var tuning = false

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
            Button { tuning = true } label: { Label("Voice naturalness tuning", systemImage: "slider.horizontal.3") }
                .buttonStyle(.bordered).controlSize(.small)
                .sheet(isPresented: $tuning) { VoiceTuning(done: { tuning = false }).environment(store) }
            Picker("AI voice", selection: Binding(
                get: { AIAgent.voices.contains(store.settings.currentVoice) ? store.settings.currentVoice : "meridian" },
                set: { store.settings.currentVoice = $0 })) {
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
            Text("Tell the AI who it is, how to talk and what to say. {{Script}} adds the script on screen. {{FirstName}}, {{Company}} and other merge fields work. Save as many sets as you like and pick one, like scripts.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AIPromptSets()
            TextEditor(text: $store.settings.agentPrompt)
                .font(.body).foregroundStyle(.primary)
                .scrollContentBackground(.hidden).padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .frame(minWidth: 560, minHeight: 300)
                .findBar()
            Text("Callback instructions (added on the 2nd call and later, with what happened before)").font(.subheadline.bold())
            TextEditor(text: Binding(
                get: { store.settings.currentAgentPrompt?.callbackInstructions ?? AgentPrompt.defaultCallback },
                set: { new in
                    if let i = store.settings.agentPrompts.firstIndex(where: { $0.id == store.settings.currentAgentPrompt?.id }) {
                        store.settings.agentPrompts[i].callbackInstructions = new
                    }
                }))
                .font(.body).scrollContentBackground(.hidden).padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .frame(minHeight: 110)
            Toggle("After each AI call: Claude writes notes into Salesforce, fills blank fields and sets a callback at their best time", isOn: $store.settings.aiFollowUp)
                .font(.caption)
            Picker("Follow-up email", selection: $store.settings.followUpEmail) {
                ForEach(FollowUpEmail.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .frame(maxWidth: 320)
            .disabled(!store.settings.aiFollowUp)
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


/// Pick, add, copy, rename and delete saved instruction sets. The picked one is used on calls.
struct AIPromptSets: View {
    @Environment(Store.self) private var store
    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
            Picker("Using", selection: Binding(
                get: { store.settings.currentAgentPrompt?.id },
                set: { store.settings.selectedAgentPromptID = $0 })) {
                ForEach(store.settings.agentPrompts) { p in Text(p.name).tag(Optional(p.id)) }
            }
            .frame(maxWidth: 260)
            TextField("Name", text: Binding(
                get: { store.settings.currentAgentPrompt?.name ?? "" },
                set: { new in
                    if let i = store.settings.agentPrompts.firstIndex(where: { $0.id == store.settings.currentAgentPrompt?.id }) {
                        store.settings.agentPrompts[i].name = new
                    }
                }))
                .frame(maxWidth: 180)
            Button("New") { add(OutboundSettings.defaultAgentPrompt, name: "Instructions \(store.settings.agentPrompts.count + 1)") }
            Button("Copy") { add(store.settings.agentPrompt, name: (store.settings.currentAgentPrompt?.name ?? "Instructions") + " copy") }
            Button("Delete", role: .destructive) {
                guard let id = store.settings.currentAgentPrompt?.id else { return }
                store.settings.agentPrompts.removeAll { $0.id == id }
                store.settings.selectedAgentPromptID = store.settings.agentPrompts.first?.id
            }
            .disabled(store.settings.agentPrompts.count < 2)
        }
        HStack(spacing: 8) {
            TextField("AI's name (blank = from the instructions)", text: Binding(
                get: { store.settings.currentAgentPrompt?.agentName ?? "" },
                set: { new in
                    if let i = store.settings.agentPrompts.firstIndex(where: { $0.id == store.settings.currentAgentPrompt?.id }) {
                        store.settings.agentPrompts[i].agentName = new
                    }
                }))
                .frame(maxWidth: 260)
            Picker("Voice", selection: Binding(
                get: { AIAgent.voices.contains(store.settings.currentVoice) ? store.settings.currentVoice : "meridian" },
                set: { store.settings.currentVoice = $0 })) {
                ForEach(AIAgent.voices, id: \.self) { Text($0.capitalized).tag($0) }
            }
            .frame(maxWidth: 200)
            Text("Used on calls: \(AIAgent.callerName(store.settings) ?? "no name found")").font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Research first: if there's no first name, Claude looks up who to ask for (firm website, state bar, LinkedIn) before dialing. Uses your Anthropic key, a few cents a firm. If nothing is found, the AI asks the front desk.", isOn: Binding(
            get: { store.settings.currentAgentPrompt?.researchFirst ?? false },
            set: { on in
                if let i = store.settings.agentPrompts.firstIndex(where: { $0.id == store.settings.currentAgentPrompt?.id }) {
                    store.settings.agentPrompts[i].researchFirst = on
                }
            }))
            .font(.caption)
        }
    }
    private func add(_ body: String, name: String) {
        let p = AgentPrompt(name: name, body: body)
        store.settings.agentPrompts.append(p)
        store.settings.selectedAgentPromptID = p.id
    }
}

/// Sliders for how natural the AI voice sounds on the call. App-level audio processing, not
/// OpenAI settings. Takes effect on the next AI call.
struct VoiceTuning: View {
    var done: () -> Void
    @Environment(Store.self) private var store
    @State private var copied = false

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 14) {
            Text("Voice naturalness tuning").font(.title3.weight(.semibold))
            Text("Only the person on the call hears these. 0% turns one off.").font(.caption).foregroundStyle(.secondary)
            row("Microphone gain variation", Binding(get: { store.settings.micMovement * 25 }, set: { store.settings.micMovement = $0 / 25 }))
            row("Dynamic tone variation", $store.settings.tonePct)
            row("Room acoustics", $store.settings.roomPct)
            row("Background ambience", Binding(get: { store.settings.officeAmbience ? store.settings.ambiencePct : 0 },
                                               set: { store.settings.ambiencePct = $0; store.settings.officeAmbience = $0 > 0 }))
            Divider()
            Text("Script flexibility").font(.headline)
            Text("The script is a roadmap, not a word-for-word read.").font(.caption).foregroundStyle(.secondary)
            row("Script adherence", $store.settings.scriptAdherence)
            row("Wording flexibility", $store.settings.wordingFlex)
            row("Conversational improvisation", $store.settings.improvisation)
            row("Repetition avoidance", $store.settings.repetitionAvoid)
            row("Off-topic tolerance", $store.settings.offTopic)
            HStack {
                Button("Reset to suggested") {
                    store.settings.micMovement = 1; store.settings.tonePct = 20; store.settings.roomPct = 5
                    store.settings.ambiencePct = 5; store.settings.officeAmbience = true
                    store.settings.scriptAdherence = 90; store.settings.wordingFlex = 80; store.settings.improvisation = 65
                    store.settings.repetitionAvoid = 90; store.settings.offTopic = 25
                }
                Button(copied ? "Copied" : "Copy configuration") {
                    let s = store.settings
                    let text = "Mic gain variation \(Int(s.micMovement * 25))%, tone variation \(Int(s.tonePct))%, room \(Int(s.roomPct))%, ambience \(Int(s.officeAmbience ? s.ambiencePct : 0))%, script adherence \(Int(s.scriptAdherence))%, wording \(Int(s.wordingFlex))%, improvisation \(Int(s.improvisation))%, repetition avoidance \(Int(s.repetitionAvoid))%, off-topic \(Int(s.offTopic))%"
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); copied = true
                }
                Spacer()
                Button("Done") { done() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func row(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title); Spacer(); Text("\(Int(value.wrappedValue.rounded()))%").monospacedDigit().foregroundStyle(.secondary) }
            Slider(value: value, in: 0...100, step: 1)
        }
    }
}
