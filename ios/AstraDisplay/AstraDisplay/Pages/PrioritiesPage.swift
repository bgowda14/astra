import SwiftUI

/// What needs you: Instinct's daily to-do email first, then what Astra spotted
/// in your work Gmail. Ticking one off only hides it in Astra.
struct PrioritiesPage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let todos = connection.todos
        let fromInstinct = todos.filter(\.fromInstinct)
        let fromAstra = todos.filter { !$0.fromInstinct }
        HStack(alignment: .top, spacing: Theme.gap) {
            VStack(alignment: .leading, spacing: 12) {
                PageHeader(title: "Priorities", subtitle: "Work Gmail · read only")
                Spacer(minLength: 0)
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text("\(todos.count)")
                        .font(.astra(size: 84, weight: .light)).tracking(-4)
                        .contentTransition(.numericText())
                    Text(todos.count == 1 ? "thing\nneeds you" : "things\nneed you")
                        .font(.astra(size: 15))
                        .foregroundStyle(Theme.ink.opacity(0.7))
                }
                .frame(height: 78)
                VStack(alignment: .leading, spacing: 10) {
                    SourceLine(symbol: "sparkles", tint: Theme.coral, title: "Instinct's list",
                               detail: fromInstinct.isEmpty ? "No to-do email in the last day" : "\(fromInstinct.count) from today's email")
                    SourceLine(symbol: "envelope.open.fill", tint: Theme.rose, title: "Astra's screening",
                               detail: fromAstra.isEmpty ? "Nothing else needs a reply" : "\(fromAstra.count) spotted in your inbox")
                    SourceLine(symbol: "waveform", tint: Theme.plum, title: "Ask",
                               detail: "“Astra, what do I need to do?”")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.inset, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .foregroundStyle(Theme.ink)
            .padding(16)
            .frame(width: 280)
            .frame(maxHeight: .infinity)
            .panel(.paper, radius: 34)
            .animation(.smooth, value: todos.count)

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "To do", tint: Theme.ink.opacity(0.8))
                    .padding(.leading, 6).padding(.top, 4)
                if todos.isEmpty {
                    GlassCard(cornerRadius: 24, padding: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("All clear").font(.astra(size: 16, weight: .semibold))
                            Text("Nothing in your work Gmail needs you right now")
                                .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
                        }
                    }
                } else {
                    PagerScrollView(page: .priorities) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(todos) { todo in
                                TodoRow(todo: todo) {
                                    withAnimation(.smooth) { connection.markTodoDone(todo.id) }
                                }
                                .transition(.asymmetric(insertion: .opacity, removal: .move(edge: .trailing).combined(with: .opacity)))
                            }
                        }
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
    }
}

private struct TodoRow: View {
    let todo: ConnectionManager.Todo
    let onDone: () -> Void

    var body: some View {
        let tint = todo.fromInstinct ? Theme.coral : Theme.rose
        GlassCard(cornerRadius: 24, padding: 14) {
            HStack(spacing: 14) {
                Button(action: onDone) {
                    Image(systemName: "circle")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(tint)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: todo.id)
                .accessibilityLabel("Mark done")
                VStack(alignment: .leading, spacing: 3) {
                    Text(todo.text)
                        .font(.astra(size: 15, weight: .semibold))
                        .lineLimit(3)
                    Text(detail)
                        .font(.astra(size: 12))
                        .foregroundStyle(Theme.ink.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if !todo.due.isEmpty { parts.append("Due \(todo.due)") }
        if !todo.who.isEmpty, !todo.fromInstinct { parts.append(todo.who) }
        parts.append(todo.fromInstinct ? "Instinct" : "Astra")
        if todo.received.timeIntervalSince1970 > 0 {
            parts.append(todo.received.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }
}

private struct SourceLine: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(Circle().fill(tint.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.astra(size: 13, weight: .semibold))
                Text(detail).font(.astra(size: 11)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
    }
}
