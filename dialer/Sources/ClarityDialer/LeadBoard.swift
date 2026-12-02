import SwiftUI
import AppKit
import WebKit

/// What a board card can show under the name. The rep picks which (Board options).
enum CardField: String, CaseIterable, Identifiable {
    case title, company, state, email, phone, industry, lastResult
    var id: String { rawValue }
    var label: String {
        switch self {
        case .title: return "Title"
        case .company: return "Company"
        case .state: return "State"
        case .email: return "Email"
        case .phone: return "Phone"
        case .industry: return "Industry"
        case .lastResult: return "Today's call result"
        }
    }
}

/// The list as a board, like Salesforce's Kanban: one column per status, a card per person.
/// Drag a card to another column to change their status (saved to Salesforce). Click a card to
/// open the lead. Pick which columns and card fields show, so it's never overwhelming.
struct LeadBoard: View {
    @Environment(Session.self) private var session
    @Environment(Store.self) private var store
    let lists: [Salesforce.ListView]
    let reloadLists: () async -> Void
    /// Comma lists, kept between launches.
    @AppStorage("boardFields2") private var fieldsRaw = "title,company,state,email,phone,industry"
    @AppStorage("boardHiddenColumns") private var hiddenRaw = ""
    @State private var open: Lead?
    @State private var search = ""
    @State private var found: [Lead] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var dropTarget: String?
    /// The card a dragged card is over: the cards from there down slide out of the way.
    @State private var hoverCard: String?
    /// The column scrolled to the left edge (moved by the edge strips while dragging).
    @State private var scrolled: String?
    @State private var edgeTimer: Timer?

    private var leads: [Lead] { session.queue + session.skipped.map(\.lead) }
    private var fields: Set<CardField> { Set(fieldsRaw.split(separator: ",").compactMap { CardField(rawValue: String($0)) }) }
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: "|").map(String.init)) }

    /// Salesforce's status order, then any status a lead has that isn't in that list.
    private var allColumns: [String] {
        var cols = session.statusOptions
        for l in leads where !l.status.isEmpty && !cols.contains(l.status) { cols.append(l.status) }
        return cols
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Brand.muted)
                TextField("Search all of Salesforce", text: $search)
                    .textFieldStyle(.plain)
                    .onSubmit { runSearch() }
                    .onChange(of: search) { _, _ in
                        searchTask?.cancel()
                        searchTask = Task { try? await Task.sleep(nanoseconds: 400_000_000); if !Task.isCancelled { runSearch() } }
                    }
                if searching { ProgressView().controlSize(.small) }
                if !search.isEmpty { Button { search = ""; found = [] } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(Brand.muted) }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            if !found.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(found, id: \.id) { l in
                        Button {
                            session.bring(l); open = l; search = ""; found = []
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(l.name).font(.callout.weight(.semibold))
                                Text([l.object == .contact ? "Contact" : "Lead", l.company, l.status].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(Brand.muted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            } else if !searching, search.trimmingCharacters(in: .whitespaces).count >= 2, searchTask != nil {
                Text("No one found").font(.caption).foregroundStyle(Brand.muted)
            }
        }
    }

    private func runSearch() {
        let q = search
        guard q.trimmingCharacters(in: .whitespaces).count >= 2 else { found = []; return }
        searching = true
        Task {
            let r = (try? await Salesforce.search(q)) ?? []
            if q == search { found = r }
            searching = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchBar.padding(.horizontal, 14).padding(.top, 10)
            ListPicker(lists: lists, reloadLists: reloadLists)
                .padding(.horizontal, 14).padding(.top, 8)
            HStack {
                Text("Board").font(.headline)
                Text("\(calledToday) called today").font(.caption.monospacedDigit()).foregroundStyle(Brand.teal)
                Spacer()
                options
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if leads.isEmpty {
                Text("Pick a list to see the board.").foregroundStyle(Brand.muted).padding(14)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(visible, id: \.self) { column($0).id($0) }
                        }
                        .scrollTargetLayout()
                        .padding(10)
                    }
                    .scrollPosition(id: $scrolled, anchor: .leading)
                    // Show the column (and card) of the person being called, not just the leftmost column.
                    .onAppear { follow(proxy) }
                    .onChange(of: session.lead?.id) { _, _ in follow(proxy) }
                    .onChange(of: session.lead?.status) { _, _ in follow(proxy) }
                    // While dragging a card, hold it over the left or right edge to scroll the board.
                    .overlay(alignment: .leading) { edge(-1) }
                    .overlay(alignment: .trailing) { edge(1) }
                }
            }
        }
        .background(Brand.navy)
        // Opens over the board only, so the dialer and script stay in view.
        .overlay {
            if let lead = open {
                LeadModal(lead: lead) { open = nil }
                    .id(lead.id)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: open?.id)
        // The lead window follows the person on screen: a new person in the middle opens their
        // LinkedIn here too (only while the window is open).
        .onChange(of: session.lead?.id) { _, _ in
            if open != nil, let l = session.lead { open = l }
        }
    }

    private func follow(_ proxy: ScrollViewProxy) {
        guard let l = session.lead else { return }
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.3)) {
                if visible.contains(l.status) { scrolled = l.status }
                proxy.scrollTo(l.id, anchor: .center)
            }
        }
    }

    private var visible: [String] { allColumns.filter { !hidden.contains($0) } }

    /// A thin strip at the board's edge: a dragged card held over it scrolls one column at a time.
    private func edge(_ step: Int) -> some View {
        Color.clear.frame(width: 36)
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { _, _ in false } isTargeted: { on in
                edgeTimer?.invalidate()
                edgeTimer = nil
                guard on else { return }
                scrollBoard(step)
                edgeTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { _ in
                    Task { @MainActor in scrollBoard(step) }
                }
            }
    }

    private func scrollBoard(_ step: Int) {
        let cols = visible
        guard !cols.isEmpty else { return }
        let i = scrolled.flatMap { cols.firstIndex(of: $0) } ?? 0
        withAnimation(.easeInOut(duration: 0.3)) { scrolled = cols[max(0, min(cols.count - 1, i + step))] }
    }

    /// Which columns and which card fields show.
    private var options: some View {
        Menu {
            Section("Card shows") {
                ForEach(CardField.allCases) { f in
                    Toggle(f.label, isOn: Binding(get: { fields.contains(f) }, set: { on in
                        var s = fields
                        if on { s.insert(f) } else { s.remove(f) }
                        fieldsRaw = CardField.allCases.filter(s.contains).map(\.rawValue).joined(separator: ",")
                    }))
                }
            }
            Section("Columns") {
                ForEach(allColumns, id: \.self) { c in
                    Toggle(c, isOn: Binding(get: { !hidden.contains(c) }, set: { on in
                        var s = hidden
                        if on { s.remove(c) } else { s.insert(c) }
                        hiddenRaw = s.sorted().joined(separator: "|")
                    }))
                }
            }
        } label: { Label("Show / hide", systemImage: "slider.horizontal.3") }
        .menuStyle(.button).buttonStyle(BrandQuietButton()).fixedSize()
        .help("Choose which columns and card fields show")
    }

    private var calledToday: Int {
        Set(store.attempts.filter { Calendar.current.isDateInToday($0.dialedAt) }.map(\.leadID)).count
    }

    private func column(_ status: String) -> some View {
        let people = leads.filter { $0.status == status }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(status).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Text("\(people.count)").font(.caption.monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Brand.blue, in: Capsule())
            }
            .padding(8)
            .background(Brand.card, in: RoundedRectangle(cornerRadius: 8))
            ScrollView(.vertical) {
                LazyVStack(spacing: 8) {
                    ForEach(people) { card($0, status: status) }
                    // Over the column but below the cards: open a gap at the end.
                    if dropTarget == status, hoverCard == nil { gap }
                }
                .frame(minHeight: 400, alignment: .top)
            }
        }
        .frame(width: 200)
        .padding(4)
        .background(dropTarget == status ? Brand.blue.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 10))
        // Drop a card here: that person's status becomes this column (in Salesforce too).
        .dropDestination(for: String.self) { ids, _ in
            hoverCard = nil
            for id in ids { session.move(id, to: status) }
            return !ids.isEmpty
        } isTargeted: { on in dropTarget = on ? status : (dropTarget == status ? nil : dropTarget) }
    }

    private var gap: some View {
        RoundedRectangle(cornerRadius: 8).strokeBorder(Brand.teal.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [5]))
            .frame(height: 64)
            .transition(.opacity)
    }

    private func card(_ lead: Lead, status: String) -> some View {
        VStack(spacing: 8) {
            if hoverCard == lead.id { gap }
            face(lead, ghost: false)
                .contentShape(Rectangle())
                .onTapGesture { session.jump(to: lead.id); open = lead }
                // While dragging: a copy of the card follows the mouse, see-through so the columns show beneath.
                .draggable(lead.id) {
                    face(lead, ghost: true)
                        .frame(width: 192)
                        .opacity(0.6)
                        .shadow(color: .black.opacity(0.4), radius: 12, y: 6)
                }
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: hoverCard)
        .dropDestination(for: String.self) { ids, _ in
            hoverCard = nil
            for id in ids { session.move(id, to: status, before: lead.id) }
            return !ids.isEmpty
        } isTargeted: { on in
            if on { hoverCard = lead.id } else if hoverCard == lead.id { hoverCard = nil }
        }
        .id(lead.id)
    }

    /// The card itself. `ghost`: the copy under the mouse while dragging (no stage menu).
    private func face(_ lead: Lead, ghost: Bool) -> some View {
        let current = lead.id == session.lead?.id
        let today = store.attempts.filter { $0.leadID == lead.id && Calendar.current.isDateInToday($0.dialedAt) }
        let last = today.max { $0.dialedAt < $1.dialedAt }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(lead.name).font(.callout.weight(.semibold)).foregroundStyle(Brand.text).lineLimit(1)
                Spacer(minLength: 0)
                if !today.isEmpty { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.go) }
            }
            if fields.contains(.title), !lead.title.isEmpty { Text(lead.title).font(.caption).foregroundStyle(Brand.subtext).lineLimit(1) }
            if fields.contains(.company), !lead.company.isEmpty { Text(lead.company).font(.caption).foregroundStyle(Brand.subtext).lineLimit(1) }
            if fields.contains(.state), let st = lead.state, !st.isEmpty { Text(st).font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.email), let e = lead.email, !e.isEmpty { Label(e, systemImage: "envelope.fill").font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.phone), let n = lead.dialNumber { Label(n, systemImage: "phone.fill").font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.industry), let ind = lead.industry, !ind.isEmpty { Text(ind).font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.lastResult), let o = last?.outcome {
                Text(today.count > 1 ? "\(o.label) · \(today.count) dials" : o.label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((o == .meeting ? Brand.go : o.isConnect ? Brand.blue : Brand.quiet), in: Capsule())
            }
            // Stage dropdown: move the card without dragging.
            if !ghost { Menu {
                ForEach(allColumns, id: \.self) { c in
                    Button { session.move(lead.id, to: c) } label: {
                        if c == lead.status { Label(c, systemImage: "checkmark") } else { Text(c) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(lead.status.isEmpty ? "Set stage" : lead.status).lineLimit(1)
                    Image(systemName: "chevron.down")
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(Brand.subtext)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .padding(.top, 4) }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(current ? Brand.scriptCard : Brand.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(current ? Brand.teal : Brand.edge, lineWidth: current ? 2 : 0.5))
        .opacity(ghost || today.isEmpty || current ? 1 : 0.7)
    }
}

/// A lead opened from the board: their info across the top, their LinkedIn profile below
/// (signed in once, remembered), and every Salesforce field one tab over.
struct LeadModal: View {
    @Environment(Session.self) private var session
    let lead: Lead
    let dismiss: () -> Void
    @State private var tab = 0

    /// Their profile if Salesforce has it, otherwise a LinkedIn people search for name + company.
    private var linkedInURL: URL? {
        if let s = lead.linkedIn, !s.isEmpty { return URL(string: s.hasPrefix("http") ? s : "https://" + s) }
        let q = "\(lead.name) \(lead.company)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return URL(string: "https://www.linkedin.com/search/results/people/?keywords=\(q)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(lead.name).font(.title2.weight(.semibold))
                    Text([lead.title, lead.company].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(Brand.subtext)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], spacing: 10) {
                info("State", lead.state)
                info("Industry", lead.industry)
                info("Stage", lead.status)
                info("Email", lead.email)
                info("Mobile", lead.mobile)
                info("Phone", lead.phone)
            }
            HStack {
                Button { session.jump(to: lead.id); dismiss() } label: { Label("Call next", systemImage: "phone.fill") }
                    .buttonStyle(BrandPrimaryButton())
                    .disabled(session.state == .live || session.state == .dialing)
                if let url = Salesforce.recordURL(lead.id) {
                    Button { NSWorkspace.shared.open(url) } label: { Label("Salesforce", systemImage: "arrow.up.right.square") }
                        .buttonStyle(BrandQuietButton())
                }
                Spacer()
                Picker("", selection: $tab) {
                    Text("LinkedIn").tag(0)
                    Text("All fields").tag(1)
                }
                .pickerStyle(.segmented).fixedSize()
            }
            Divider()
            if tab == 0, let url = linkedInURL {
                WebPage(url: url)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                LeadFields(lead: lead)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Brand.navy)
    }

    private func info(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(Brand.muted)
            Text(value.flatMap { $0.isEmpty ? nil : $0 } ?? "—").textSelection(.enabled).lineLimit(1)
        }
    }
}

/// A web page inside the app. Sign-ins (LinkedIn) are kept between launches.
struct WebPage: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let v = WKWebView(frame: .zero, configuration: config)
        v.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        v.load(URLRequest(url: url))
        return v
    }
    func updateNSView(_ v: WKWebView, context: Context) {}
}

/// Every filled-in field on the record from Salesforce, searchable.
struct LeadFields: View {
    let lead: Lead
    @State private var rows: [(label: String, value: String)] = []
    @State private var error: String?
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Find a field", text: $search).textFieldStyle(.roundedBorder)
            if let error { Text(error).foregroundStyle(.orange) }
            ScrollView {
                if rows.isEmpty && error == nil { ProgressView().frame(maxWidth: .infinity).padding() }
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, r in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.label).font(.caption).foregroundStyle(Brand.muted)
                            Text(r.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }
            }
        }
        .task {
            do { rows = try await Salesforce.record(lead) } catch { self.error = error.localizedDescription }
        }
    }

    private var shown: [(label: String, value: String)] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? rows : rows.filter { $0.label.lowercased().contains(q) || $0.value.lowercased().contains(q) }
    }
}

