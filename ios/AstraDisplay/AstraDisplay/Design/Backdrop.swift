import SwiftUI

/// The rose desert behind everything. It slides a little as pages turn, so the
/// cards seem to float in front of it. (Pictures: Tools/render_backdrop.swift.)
struct Backdrop: View {
    var isNight: Bool
    /// How far through the pages we are; may be any number.
    var travel: Double = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                picture("BackdropDay", in: geo.size)
                picture("BackdropNight", in: geo.size).opacity(isNight ? 1 : 0)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func picture(_ name: String, in size: CGSize) -> some View {
        Image(name)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: size.width, height: size.height)
            .scaleEffect(1.10)
            .offset(x: sin(travel * 0.8) * size.width * 0.035, y: cos(travel * 0.8) * size.height * 0.02)
            .clipped()
    }
}
