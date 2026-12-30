import SwiftUI
import UIKit

/// Single source of truth for Vokel iOS/iPadOS visual tokens, aligned with
/// Acadie Intelligent Inc. Brand Kit V2 ("Nœud tressé"): Dark Ink imperative + Light Cream.
/// Rule: never create a gradient between Amber (`accent`) and Teal (`accentTeal`).
enum DesignTokens {
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
        static let xxxl: CGFloat = 32
    }

    enum Radius {
        static let small: CGFloat = 6
        static let medium: CGFloat = 10
        static let large: CGFloat = 14
        static let extraLarge: CGFloat = 24
        static let full: CGFloat = 9999
    }

    enum Target {
        static let touch: CGFloat = 44
        static let recordButton: CGFloat = 76
        static let readableMaxWidth: CGFloat = 720
        static let wideReadableMaxWidth: CGFloat = 1040
        static let minEditorHeight: CGFloat = 120
        static let minAccessibilityEditorHeight: CGFloat = 220
        static let minAccessibilitySplitHeight: CGFloat = 320
    }

    enum Keyboard {
        static let portraitHeight: CGFloat = 268
        static let landscapeHeight: CGFloat = 196
        static let pillVisualHeight: CGFloat = 30
        static let micDiameter: CGFloat = 64
        static let landscapeMicDiameter: CGFloat = 54
        static let previewMinHeight: CGFloat = 88
        static let waveformMaxHeight: CGFloat = 26
        static let returnMinWidth: CGFloat = 68
    }

    enum Opacity {
        static let subtleFill: Double = 0.12
        static let paneTint: Double = 0.65
        static let bannerTint: Double = 0.80
        static let borderAccent: Double = 0.55
        static let borderError: Double = 0.40
        static let idleWaveform: Double = 0.45
    }

    enum Colors {
        // Acadie Intelligent Brand Kit V2 Surfaces: Dark Ink (#0A0F14) & Light Cream (#E8E4DB)
        static let background = dynamic(light: 0xE8E4DB, dark: 0x0A0F14)
        static let surface = dynamic(light: 0xFAF8F4, dark: 0x0F1419)
        static let surfaceSecondary = dynamic(light: 0xF2EFE8, dark: 0x151C24)
        static let border = dynamic(light: 0xD1CBC0, dark: 0x1E2A36)

        // Typography inks (WCAG AA >= 6.3:1 in both themes)
        static let inkPrimary = dynamic(light: 0x1A1A1A, dark: 0xE8E8E8)
        static let inkSecondary = dynamic(light: 0x595959, dark: 0x8899AA)

        // Digital Pole Primary Accent: Acadie Amber (#D4A853 dark, #8A681B WCAG AA on cream)
        static let accent = dynamic(light: 0x8A681B, dark: 0xD4A853)
        /// WCAG AAA/AA contrast on solid accent: #0A0F14 on #D4A853 (8.73:1), #FFFFFF on #8A681B (5.15:1).
        static let accentOnSolid = dynamic(light: 0xFFFFFF, dark: 0x0A0F14)

        // R&D Pole Secondary Accent: Acadie Teal (#3B82C4 dark, #2B6FA0 on cream)
        // Strict rule: juxtaposed cleanly with Amber, NEVER interpolated as a gradient.
        static let accentTeal = dynamic(light: 0x2B6FA0, dark: 0x3B82C4)
        static let accentTealOnSolid = Color(hex: 0xFFFFFF)

        // Semantic signals (The Red Silence Rule: red strictly for live recording / errors / destructive)
        static let recording = dynamic(light: 0x9E2A2A, dark: 0xDC2626)
        static let recordingText = dynamic(light: 0x9E2A2A, dark: 0xEF4444)
        static let recordingOnSolid = Color(hex: 0xFFFFFF)
        static let success = dynamic(light: 0x15803D, dark: 0x4ADE80)
        static let warning = dynamic(light: 0xC49A3C, dark: 0xFBBF24)

        // Official fixed stroke colors for the Acadie Intelligent "Nœud tressé" mark
        static let brandMarkAmber = dynamic(light: 0xC49A3C, dark: 0xD4A853)
        static let brandMarkTeal = dynamic(light: 0x2B6FA0, dark: 0x3B82C4)

        private static func dynamic(light: UInt32, dark: UInt32) -> Color {
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
            })
        }
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(uiColor: UIColor(hex: hex))
    }
}
