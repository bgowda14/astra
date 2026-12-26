import SwiftUI

/// A vertical list inside a page. Swipes scroll the list first; the pager
/// turns the page only from the list's top (swipe down) or bottom (swipe up).
/// It reports where it is from the moment it appears, not only after scrolling.
struct PagerScrollView<Content: View>: View {
    let page: AstraPage
    @ViewBuilder let content: Content

    @Environment(AppState.self) private var appState
    @State private var containerHeight: CGFloat = 0
    @State private var contentFrame: CGRect = .zero

    private var edges: AppState.ScrollEdges {
        AppState.ScrollEdges(top: contentFrame.minY >= -2,
                             bottom: contentFrame.maxY <= containerHeight + 2)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("pagerScroll")) } action: {
                    contentFrame = $0
                }
        }
        .coordinateSpace(name: "pagerScroll")
        // Room at the sides for the cards' soft shadows, which would end in a hard edge.
        .contentMargins(.horizontal, 14, for: .scrollContent)
        .padding(.horizontal, -14)
        // Clipped, so scrolled cards don't slide over the header and pills.
        .clipShape(ListWindow())
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { containerHeight = $0 }
        .onChange(of: edges, initial: true) { appState.scrollEdges[page] = edges }
        // The list went away (e.g. everything ticked off): the page turns freely again.
        .onDisappear { appState.scrollEdges[page] = nil }
    }
}

/// Cuts a list off at its top, and lets it run on to the bottom of the screen.
private struct ListWindow: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 4, width: rect.width, height: rect.height + 60))
    }
}
