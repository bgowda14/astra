import SwiftUI

/// What needs you: Instinct's daily to-do email first, then what Astra spotted
/// in your work Gmail. Ticking one off only hides it in Astra.
struct PrioritiesPage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let todos = connection.todos
        let fromInstinct = todos.filter(\.fromInstinct)
        let fromAstra = todos.filter { !$0.fromInstinct }
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Priorities", subtitle: "Work Gmail · Read only")
                GlassCard(cornerRadius: 26, padding: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(todos.count)")
                                .font(.system(size: 54, weight: .thin))
                                .contentTransition(.numericText())
                            Text(todos.count == 1 ? "thing needs you" : "things need you")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        SourceLine(symbol: "sparkles", tint: Theme.magenta, title: "Instinct's list",
                                   detail: fromInstinct.isEmpty ? "No to-do email in the last day" : "\(fromInstinct.count) from today's email")
                        SourceLine(symbol: "envelope.open.fill", tint: Theme.cyan, title: "Astra's screening",
                                   detail: fromAstra.isEmpty ? "Nothing else needs a reply" : "\(fromAstra.count) spotted in your inbox")
                        SourceLine(symbol: "waveform", tint: Theme.violet, title: "Ask",
                                   detail: "“Astra, what do I need to do?”")
                    }
                }
                .frame(width: 300)
                .animation(.smooth, value: todos.count)
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "To do", symbol: "checklist")
                    .padding(.top, 50)
                if todos.isEmpty {
                    GlassCard(cornerRadius: 22, padding: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("All clear").font(.system(size: 16, weight: .semibold))
                            Text("Nothing in your work Gmail needs you right now")
                                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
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
        .padding(.vertical, 24)
    }
}

private struct TodoRow: View {
    let todo: ConnectionManager.Todo
    let onDone: () -> Void

    var body: some View {
        let tint = todo.fromInstinct ? Theme.magenta : Theme.cyan
        GlassCard(cornerRadius: 22, padding: 14) {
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
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(3)
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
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
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            }
        }
    }
}
