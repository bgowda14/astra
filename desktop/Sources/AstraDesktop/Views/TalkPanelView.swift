import SwiftUI

/// The heads-up panel that drops in at the top of the screen when you press ⌥Space:
/// the core, what you're saying, and Astra's answer as it streams in.
struct TalkPanelView: View {
    let model: AppModel
    /// Off for screenshots, which can't draw the Mac's glass.
    var glass = true
    private var session: AstraSession { model.session }

    var body: some View {
        let online = model.connection.isConnected
        let color = HUD.color(for: session.stage, online: online)
        HStack(alignment: .center, spacing: 20) {
            ReactorCore(stage: session.stage, level: session.level, online: online, compact: true)
                .frame(width: 104, height: 104)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(color).frame(width: 6, height: 6).shadow(color: color, radius: 4)
                    Text(HUD.stageName(session.stage, online: online)).hudLabel(10, color: color)
                    Spacer()
                    Text(hint).hudLabel(9, color: HUD.faint, tracking: 1.4)
                }
                if !session.heard.isEmpty {
                    Text(session.heard)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HUD.dim)
                        .lineLimit(2)
                        .truncationMode(.head)
                }
                Text(replyText)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(HUD.text)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .animation(.easeOut(duration: 0.12), value: session.reply)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .frame(width: 680)
        .background {
            ZStack {
                if glass { VisualEffect(material: .hudWindow) } else { HUD.panel }
                HUD.base.opacity(0.72)
                LinearGradient(colors: [color.opacity(0.10), .clear], startPoint: .top, endPoint: .bottom)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22))
        }
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(color.opacity(0.35), lineWidth: 1) }
        .overlay { CornerBrackets(length: 14).stroke(color.opacity(0.8), lineWidth: 1.5).padding(4) }
        .shadow(color: color.opacity(0.25), radius: 30)
        .padding(30)   // room for the glow
        .animation(.easeInOut(duration: 0.25), value: session.stage)
    }

    private var replyText: String {
        if !session.reply.isEmpty { return session.reply }
        switch session.stage {
        case .listening: return session.heard.isEmpty ? "Go ahead, sir." : " "
        case .thinking: return "…"
        default: return " "
        }
    }

    private var hint: String {
        switch session.stage {
        case .listening: "RELEASE ⌥SPACE TO SEND"
        case .speaking, .thinking: "⌥SPACE TO INTERRUPT"
        default: "⌥⇧SPACE · COMMAND CENTER"
        }
    }
}
