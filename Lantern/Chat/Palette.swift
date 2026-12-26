// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UIKit

/// Lantern's few colours of its own. Everything else is the system's: a white or black page, and
/// amber (`GlowView.amber`, the accent) for what's yours or can act.
extension UIColor {
    /// The question's bubble: a warm tint of the amber, fixed rather than the tint colour at 15%,
    /// which was a muddy brown on black in dark mode and went grey while a sheet dimmed the tint.
    static let userBubble = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: high ? 0x4D3821 : 0x3B2A17)
            : UIColor(rgb: high ? 0xF9DDBA : 0xFDEFDF)
    }

    /// What sits on the page: a source, a code block, a table.
    nonisolated static let card = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        // The Mac's dark page is itself about #1E1E1E.
        let dark: UInt32 = Device.isMac ? 0x2C2C2E : 0x1C1C1E
        return traits.userInterfaceStyle == .dark ? UIColor(rgb: high ? 0x3A3A3C : dark) : UIColor(rgb: high ? 0xE8E8ED : 0xF4F4F6)
    }

    /// What an answer was written from, marked in its article.
    static let passage = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(rgb: 0x4A3515) : UIColor(rgb: 0xFFEFD2)
    }

    /// Secondary text: a little stronger than the system's, which is under 4.5:1 on white.
    nonisolated static let quietLabel = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark ? UIColor(rgb: high ? 0xC7C7CC : 0xA1A1A8) : UIColor(rgb: high ? 0x48484C : 0x636369)
    }

    /// A switch that's on: the accent's amber is only 2.3:1 against the white knob.
    static let switchOn = UIColor(rgb: 0xC26A00)

    nonisolated convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    static let card = Color(uiColor: .card)
    static let quietLabel = Color(uiColor: .quietLabel)
}
