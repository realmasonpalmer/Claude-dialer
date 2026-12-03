import AppKit
import SwiftUI

/// A floating window with the log as it happens: Aircall call audio, the transcript, OpenAI and
/// every audio routing step. Stays on top while you test a call.
@MainActor
enum LiveLogWindow {
    private static var window: NSPanel?

    static func toggle(startAI: @escaping () -> Void) {
        if let w = window, w.isVisible { w.close(); return }
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        w.title = "Live log"
        w.isFloatingPanel = true
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: LiveLogView(startAI: startAI))
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
    }
}

private struct LiveLogView: View {
    let startAI: () -> Void
    @State private var log = Log.shared
    @State private var filter = Filter.ai
    @State private var check = ""
    @State private var copied = false

    enum Filter: String, CaseIterable { case ai = "AI + audio", transcript = "Transcript", all = "Everything" }

    private var shown: [String] {
        let l = log.lines.suffix(1500)
        switch filter {
        case .all: return Array(l)
        case .transcript: return l.filter { $0.contains("[transcript]") }
        case .ai: return l.filter { ["[ai]", "[ambience]", "[outlevel]", "[openai]", "[route]", "[rtc]", "[stats]", "[aircall]", "[transcript]", "[call]"].contains(where: $0.contains) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("", selection: $filter) { ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).frame(width: 330)
                Spacer()
                Button("Check audio") { Task { check = await AircallPhone.shared.agentStatus(); Log.add("ai", "check: \(check)") } }
                Button("Start AI now") { startAI() }
                    .help("Starts the AI on this call even if the checkbox is off.")
                Button("Stop AI") { AIAgent.shared.stop() }
                Button("AI call history") { AICallLog.shared.reveal() }
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shown.joined(separator: "\n"), forType: .string)
                    copied = true
                }
            }
            if !check.isEmpty { Text(check).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(shown.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(color(line))
                                .textSelection(.enabled).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear { proxy.scrollTo(shown.count - 1, anchor: .bottom) }
                .onChange(of: log.lines.count) { _, _ in proxy.scrollTo(shown.count - 1, anchor: .bottom) }
            }
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func color(_ line: String) -> Color {
        let l = line.lowercased()
        if l.contains("fail") || l.contains("error") || l.contains(" no ") || l.contains("=no") || l.contains("blocked") || l.contains("not loaded") { return .red }
        if l.contains("[openai]") { return .purple }
        if l.contains("[route]") { return .green }
        if l.contains("[transcript]") { return .blue }
        if l.contains("[stats]") { return .secondary }
        return .primary
    }
}
