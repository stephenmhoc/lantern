// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Shown in an empty chat, the page Lantern opens on: the flame and "Ask anything", lit from
/// below by the glow behind the message box. It's the transcript's background view, so all of it
/// goes with the first message.
struct EmptyChat: View {
    /// How much of the page the keyboard covers, set by the chat as it lays out.
    @Observable final class Room { var keyboard: CGFloat = 0 }

    let room: Room
    @ScaledMetric(relativeTo: .largeTitle) private var flame: CGFloat = 84

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "flame.fill")
                .font(.system(size: min(flame, 130)))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Ask anything")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        // The message box covers the bottom of this view: centre in what's left above it.
        .padding(.bottom, 72)
        .background { LampGlow().ignoresSafeArea() }
        // With the keyboard up, the light rises from the message box on top of it.
        .padding(.bottom, room.keyboard)
    }
}

/// The lamp's light: amber from the bottom edge, gone by the middle of the page.
private struct LampGlow: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let width = min(max(geo.size.width * 1.35, 860), 1500)
            let height = min(geo.size.height * 1.05, 860)
            EllipticalGradient(stops: stops, center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
                .frame(width: width, height: height)
                .position(x: geo.size.width / 2, y: geo.size.height - 40)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var stops: [Gradient.Stop] {
        colorScheme == .dark
            ? [.init(color: Color(red: 1, green: 0.63, blue: 0.2, opacity: 0.4), location: 0),
               .init(color: Color(red: 1, green: 0.55, blue: 0.16, opacity: 0.13), location: 0.5),
               .init(color: Color(red: 1, green: 0.55, blue: 0.16, opacity: 0), location: 1)]
            : [.init(color: Color(red: 1, green: 0.75, blue: 0.35, opacity: 0.55), location: 0),
               .init(color: Color(red: 1, green: 0.8, blue: 0.51, opacity: 0.2), location: 0.52),
               .init(color: Color(red: 1, green: 0.84, blue: 0.59, opacity: 0), location: 1)]
    }
}
