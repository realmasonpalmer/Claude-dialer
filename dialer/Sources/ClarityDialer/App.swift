import AppKit
import SwiftUI

@main
struct ClarityDialerApp: App {
    @State private var store: Store
    @State private var session: Session
    @State private var updater = Updater()
    @State private var scriptSync: ScriptSync
    @State private var review: CallReview

    init() {
        let store = Store()
        _store = State(initialValue: store)
        _session = State(initialValue: Session(store: store))
        _scriptSync = State(initialValue: ScriptSync(store: store))
        _review = State(initialValue: CallReview(store: store))
    }

    var body: some Scene {
        Window("Clarity Dialer", id: "dialer") {
            DialerView()
                .environment(store)
                .environment(session)
                .environment(updater)
                .environment(scriptSync)
                .frame(minWidth: 980, minHeight: 640)
                .brandWindow()
                .background(FloatOnTop())
                .task { await session.startSync() }
                .task { await session.checkLinkedInReady() }
                .task {
                    AudioRoute.shared.start()
                    ScreenerListener.shared.askPermission()
                    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                        MainActor.assumeIsolated { AudioRoute.shared.stop() }
                    }
                }
                .task { await updater.run() }
                .task { await scriptSync.run() }
                .task { await review.run() }
        }
        Window("Metrics", id: "metrics") {
            MetricsView()
                .environment(store)
                .frame(minWidth: 760, minHeight: 520)
                .brandWindow()
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .commands { TextEditingCommands() } // Edit > Find (⌘F, ⌘G) for the script editors
        Settings {
            SettingsView()
                .environment(store)
                .brandWindow()
        }
    }
}

/// Shared look: one accent, quiet surfaces.
/// Clarity's look (see Brand.swift), in the few names the views use.
enum Look {
    static let accent = Brand.blue
    static let card = Brand.card
    static let radius: CGFloat = CardStyle.radius
}

/// A Clarity card. `script`: the script's own card (solid navy-blue with the teal edge).
struct Card<Content: View>: View {
    var script = false
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(CardStyle.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(script ? Brand.scriptCard : Brand.card, in: RoundedRectangle(cornerRadius: Look.radius))
            .overlay(alignment: .leading) {
                if script { Rectangle().fill(Brand.teal).frame(width: 3) }
            }
            .clipShape(RoundedRectangle(cornerRadius: Look.radius))
            .overlay(RoundedRectangle(cornerRadius: Look.radius)
                .stroke(script ? Brand.blue.opacity(0.45) : Brand.edge, lineWidth: script ? 1 : 0.5))
    }
}


/// Keeps the dialer window above every other app's windows (Chrome included), so opening
/// LinkedIn tabs for connection requests never pushes it out of the way.
struct FloatOnTop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { Self.apply(v.window) }
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { Self.apply(v.window) }
    }

    private static func apply(_ w: NSWindow?) {
        guard let w, w.level != .floating else { return }
        // Only the level changes: the window keeps its title bar, buttons, moving and resizing.
        w.level = .floating
    }
}


/// ⌘F opens the Mac's find bar in a TextEditor (find, next, replace). Put it on the editor:
/// `.findBar()`. It switches on the find bar of the text view SwiftUI builds underneath.
struct FindBarEnabler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async {
            // Walk up a few levels to the editor's container, then switch on every text view in it.
            var root: NSView? = v
            for _ in 0..<4 { root = root?.superview }
            Self.enable(in: root)
        }
    }
    private static func enable(in view: NSView?) {
        guard let view else { return }
        if let t = view as? NSTextView, !t.usesFindBar {
            t.usesFindBar = true
            t.isIncrementalSearchingEnabled = true
        }
        view.subviews.forEach { enable(in: $0) }
    }
}

extension View {
    func findBar() -> some View { background(FindBarEnabler()) }
}
