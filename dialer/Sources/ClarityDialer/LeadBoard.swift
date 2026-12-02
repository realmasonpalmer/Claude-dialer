import SwiftUI

/// The list as a board, like Salesforce's Kanban: one column per Lead Status, a card per person.
/// Cards move columns as calls change their status. The person on screen has a teal ring; people
/// called today get a check and today's result. Click a card (between calls) to jump to them.
struct LeadBoard: View {
    @Environment(Session.self) private var session
    @Environment(Store.self) private var store

    private var leads: [Lead] { session.queue + session.skipped.map(\.lead) }

    /// Salesforce's status order, then any status a lead has that isn't in that list.
    private var columns: [String] {
        var cols = session.statusOptions
        for l in leads where !l.status.isEmpty && !cols.contains(l.status) { cols.append(l.status) }
        return cols
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Board").font(.headline)
                Spacer()
                Text("\(calledToday) called today").font(.caption.monospacedDigit()).foregroundStyle(Brand.teal)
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
                            ForEach(columns, id: \.self) { status in column(status) }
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
            }
        }
        .frame(width: 200)
    }

    private func card(_ lead: Lead) -> some View {
        let current = lead.id == session.lead?.id
        let today = store.attempts.filter { $0.leadID == lead.id && Calendar.current.isDateInToday($0.dialedAt) }
        let last = today.max { $0.dialedAt < $1.dialedAt }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(lead.name).font(.callout.weight(.semibold)).foregroundStyle(Brand.text).lineLimit(1)
                Spacer(minLength: 0)
                if !today.isEmpty { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.go) }
            }
            if !lead.title.isEmpty { Text(lead.title).font(.caption).foregroundStyle(Brand.subtext).lineLimit(1) }
            if !lead.company.isEmpty { Text(lead.company).font(.caption).foregroundStyle(Brand.muted).lineLimit(1) }
            if let o = last?.outcome {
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
        .onTapGesture { session.jump(to: lead.id) }
        .id(lead.id)
        .animation(.easeInOut(duration: 0.3), value: lead.status)
    }
}
