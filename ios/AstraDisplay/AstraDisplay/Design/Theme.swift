import SwiftUI

enum Theme {
    static let cyan = Color(red: 0.40, green: 0.85, blue: 1.00)
    static let blue = Color(red: 0.30, green: 0.50, blue: 1.00)
    static let violet = Color(red: 0.58, green: 0.40, blue: 1.00)
    static let magenta = Color(red: 0.96, green: 0.38, blue: 0.86)
    static let mint = Color(red: 0.40, green: 0.95, blue: 0.75)
    static let amber = Color(red: 1.00, green: 0.72, blue: 0.30)
    static let nightRed = Color(red: 1.00, green: 0.22, blue: 0.18)

    /// Page content clears the Dynamic Island (leading) and page dots (trailing).
    static let pageLeading: CGFloat = 76
    static let pageTrailing: CGFloat = 124

    static let primaryGradient = LinearGradient(
        colors: [.white, Color(red: 0.80, green: 0.92, blue: 1.0)],
        startPoint: .top, endPoint: .bottom)

    static let accentGradient = LinearGradient(
        colors: [cyan, violet, magenta],
        startPoint: .leading, endPoint: .trailing)
}

/// Rounded Liquid Glass panel used across every page.
struct GlassCard<Content: View>: View {
    var cornerRadius: CGFloat = 30
    var padding: CGFloat = 20
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
    }
}

/// Small uppercase label like Apple's widget headers.
struct SectionLabel: View {
    let text: String
    var symbol: String?
    var tint: Color = .white.opacity(0.55)

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            }
            Text(text.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(1.6)
        }
        .foregroundStyle(tint)
    }
}

/// Large page title in the top-left of every page.
struct PageHeader: View {
    let title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let subtitle {
                SectionLabel(text: subtitle, tint: Theme.cyan.opacity(0.85))
            }
            Text(title)
                .font(.system(size: 34, weight: .bold, design: .default))
                .foregroundStyle(Theme.primaryGradient)
        }
    }
}
