import SwiftUI
import AppKit

/// What a board card can show. The rep picks which (Board options); the rest stay hidden.
enum CardField: String, CaseIterable, Identifiable {
    case title, company, phone, location, lastResult
    var id: String { rawValue }
    var label: String {
        switch self {
        case .title: return "Title"
        case .company: return "Company"
        case .phone: return "Phone"
        case .location: return "City, State"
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
    /// Comma lists, kept between launches.
    @AppStorage("boardFields") private var fieldsRaw = "title,company,phone,lastResult"
    @AppStorage("boardHiddenColumns") private var hiddenRaw = ""
    @State private var open: Lead?
    @State private var dropTarget: String?

    private var leads: [Lead] { session.queue + session.skipped.map(\.lead) }
    private var fields: Set<CardField> { Set(fieldsRaw.split(separator: ",").compactMap { CardField(rawValue: String($0)) }) }
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: "|").map(String.init)) }

    /// Salesforce's status order, then any status a lead has that isn't in that list.
    private var allColumns: [String] {
        var cols = session.statusOptions
        for l in leads where !l.status.isEmpty && !cols.contains(l.status) { cols.append(l.status) }
        return cols
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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
                            ForEach(allColumns.filter { !hidden.contains($0) }, id: \.self) { column($0) }
                        }
                        .padding(10)
                    }
                    .onChange(of: session.lead?.id) { _, id in
                        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                    }
                }
            }
        }
        .background(Brand.navy)
        .sheet(item: $open) { LeadDetail(lead: $0) }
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
        } label: { Image(systemName: "slider.horizontal.3") }
        .menuStyle(.borderlessButton).fixedSize()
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
                    ForEach(people) { card($0) }
                }
                .frame(minHeight: 400, alignment: .top)
            }
        }
        .frame(width: 200)
        .padding(4)
        .background(dropTarget == status ? Brand.blue.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 10))
        // Drop a card here: that person's status becomes this column (in Salesforce too).
        .dropDestination(for: String.self) { ids, _ in
            for id in ids { session.move(id, to: status) }
            return !ids.isEmpty
        } isTargeted: { on in dropTarget = on ? status : (dropTarget == status ? nil : dropTarget) }
    }

    private func card(_ lead: Lead) -> some View {
        let current = lead.id == session.lead?.id
        let today = store.attempts.filter { $0.leadID == lead.id && Calendar.current.isDateInToday($0.dialedAt) }
        let last = today.max { $0.dialedAt < $1.dialedAt }
        let place = [lead.city, lead.state].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(lead.name).font(.callout.weight(.semibold)).foregroundStyle(Brand.text).lineLimit(1)
                Spacer(minLength: 0)
                if !today.isEmpty { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.go) }
            }
            if fields.contains(.title), !lead.title.isEmpty { Text(lead.title).font(.caption).foregroundStyle(Brand.subtext).lineLimit(1) }
            if fields.contains(.company), !lead.company.isEmpty { Text(lead.company).font(.caption).foregroundStyle(Brand.subtext).lineLimit(1) }
            if fields.contains(.phone), let n = lead.dialNumber { Label(n, systemImage: "phone.fill").font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.location), !place.isEmpty { Text(place).font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if fields.contains(.lastResult), let o = last?.outcome {
                Text(today.count > 1 ? "\(o.label) · \(today.count) dials" : o.label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((o == .meeting ? Brand.go : o.isConnect ? Brand.blue : Brand.quiet), in: Capsule())
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(current ? Brand.scriptCard : Brand.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(current ? Brand.teal : Brand.edge, lineWidth: current ? 2 : 0.5))
        .opacity(today.isEmpty || current ? 1 : 0.7)
        .contentShape(Rectangle())
        .onTapGesture { open = lead }
        .draggable(lead.id) {
            Text(lead.name).font(.callout.weight(.semibold)).padding(8)
                .background(Brand.scriptCard, in: RoundedRectangle(cornerRadius: 8))
        }
        .id(lead.id)
    }
}

/// A lead opened from the board: every filled-in field from Salesforce, plus Call next and
/// Open in Salesforce.
struct LeadDetail: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let lead: Lead
    @State private var rows: [(label: String, value: String)] = []
    @State private var error: String?
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lead.name).font(.title2.weight(.semibold))
                    Text([lead.title, lead.company].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(Brand.subtext)
                    Text(lead.status).font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Brand.blue, in: Capsule()).padding(.top, 4)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            HStack {
                Button { session.jump(to: lead.id); dismiss() } label: { Label("Call next", systemImage: "phone.fill") }
                    .buttonStyle(BrandPrimaryButton())
                    .disabled(!session.queue.contains { $0.id == lead.id } || session.state == .live || session.state == .dialing)
                if let url = Salesforce.recordURL(lead.id) {
                    Button { NSWorkspace.shared.open(url) } label: { Label("Open in Salesforce", systemImage: "arrow.up.right.square") }
                        .buttonStyle(BrandQuietButton())
                }
            }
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
        .padding(20)
        .frame(width: 480, height: 600)
        .brandWindow()
        .task {
            do { rows = try await Salesforce.record(lead) } catch { self.error = error.localizedDescription }
        }
    }

    private var shown: [(label: String, value: String)] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? rows : rows.filter { $0.label.lowercased().contains(q) || $0.value.lowercased().contains(q) }
    }
}
