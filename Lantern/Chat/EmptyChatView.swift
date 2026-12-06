// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Shown in an empty chat, the page Lantern opens on: the flame and "Ask anything". It's the
/// transcript's background view, so it disappears with the first message.
struct EmptyChat: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "flame.fill")
                .font(.system(size: Self.badge * 0.47, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: Self.badge, height: Self.badge)
                .background(.tint.opacity(colorScheme == .dark ? 0.18 : 0.12), in: .circle)
                .accessibilityHidden(true)
            Text("Ask anything").font(.title2.bold())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        // The message box covers the bottom of this view: centre in what's left above it.
        .padding(.bottom, 96)
    }

    private static let badge: CGFloat = 64
}
