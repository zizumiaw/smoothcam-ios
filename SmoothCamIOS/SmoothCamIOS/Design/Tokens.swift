// Design tokens — SmoothCam iOS rebuild (SwiftUI, iOS 26 Liquid Glass).
// Source of truth: replica/design/tokens.json (same values).
// HONESTY NOTE: no screenshot was measured (replica/screens/ is empty,
// clean-room). Tokens are reconstructed from the textual site description
// in replica/recon.md plus iOS native conventions. Accent is a neutral
// placeholder; replica-brand replaces it before launch.
// Contrast: 40 pairs, 0 AA failures (python3 contrast.py tokens.json).
// Usage: Color.dsText, Font.dsBody, .dsGlass(), CGFloat.dsSpace4, etc.

import SwiftUI

// MARK: - Colours

extension Color {
    // Light context — audit (S01), settings (S10), report (S09), review (S11)
    static let dsBackground = Color(hex: 0xF2F2F7)
    static let dsSurface = Color(hex: 0xFFFFFF)
    static let dsSurfaceGlass = Color(hex: 0xF7F8FA)
    static let dsBorder = Color(hex: 0xD5DAE0)
    static let dsBorderInput = Color(hex: 0x6B7280)
    static let dsText = Color(hex: 0x14171C)
    static let dsTextMuted = Color(hex: 0x5B6470)
    /// PLACEHOLDER blue — replica-brand replaces before launch.
    static let dsAccent = Color(hex: 0x0A4FD6)
    static let dsAccentSoft = Color(hex: 0xE8EFFF)
    static let dsOnAccent = Color.white
    static let dsDanger = Color(hex: 0xC62F2F)
    static let dsDangerSoft = Color(hex: 0xFDECEA)
    static let dsSuccess = Color(hex: 0x1F7A4D)
    static let dsWarning = Color(hex: 0x8A6100)
    static let dsFocus = Color(hex: 0x0A4FD6)

    // Dark context — viewfinder (S02) over the live camera preview
    static let dsBackgroundDark = Color.black
    static let dsSurfaceDark = Color(hex: 0x1C1C1E)
    static let dsGlassDark = Color(hex: 0x2E2E30)
    static let dsBorderOnDark = Color(hex: 0x636366)
    static let dsTextOnDark = Color.white
    static let dsTextMutedOnDark = Color(hex: 0xB9B9BE)
    static let dsAccentOnDark = Color(hex: 0x6EA8FF)
    static let dsFocusOnDark = Color(hex: 0x5EA2FF)
    static let dsDangerOnDark = Color(hex: 0xFF6961)
    static let dsSuccessOnDark = Color(hex: 0x4ADE80)
    static let dsWarningOnDark = Color(hex: 0xFBBF24)

    // Liquid Glass — light glass panels over the dark viewfinder.
    // Solid equivalent of light glass at default clarity 0.75 over a dark
    // preview; at minimum clarity panels fall back to solid dsSurface.
    static let dsGlass = Color(hex: 0xDFE3E8)
    static let dsTextMutedOnGlass = Color(hex: 0x4A5158)

    // Leveler / status indicators (non-text)
    static let dsLevelOK = Color(hex: 0x4ADE80)
    static let dsLevelTilt = Color(hex: 0xFBBF24)

    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

// MARK: - Type (SF Pro / SF Mono, system fonts — no licensed fonts)

extension Font {
    static let dsCaption = Font.system(size: 12, weight: .medium)      // xs
    static let dsFootnote = Font.system(size: 13, weight: .regular)    // sm
    static let dsBody = Font.system(size: 17, weight: .regular)        // base
    static let dsTitle3 = Font.system(size: 20, weight: .semibold)     // lg
    static let dsTitle1 = Font.system(size: 28, weight: .bold)         // xl
    static let dsLargeTitle = Font.system(size: 34, weight: .bold)     // display
    /// Readouts: zoom factor, f-stop, leveler degrees, recording timer.
    static let dsMono = Font.system(size: 15, weight: .semibold, design: .monospaced)
    static let dsMonoSmall = Font.system(size: 12, weight: .medium, design: .monospaced)
}

// MARK: - Spacing / radius (4pt base)

extension CGFloat {
    static let dsSpace1: CGFloat = 4
    static let dsSpace2: CGFloat = 8
    static let dsSpace3: CGFloat = 12
    static let dsSpace4: CGFloat = 16
    static let dsSpace5: CGFloat = 20
    static let dsSpace6: CGFloat = 24
    static let dsSpace7: CGFloat = 32
    static let dsSpace8: CGFloat = 48
    static let dsSpace9: CGFloat = 64

    static let dsRadiusSM: CGFloat = 8
    static let dsRadiusMD: CGFloat = 12
    static let dsRadiusLG: CGFloat = 20
    static let dsRadiusXL: CGFloat = 28
}

// MARK: - Liquid Glass

/// Glass clarity 0–1, stored in AppPreferences.glassClarity (default 0.75).
/// Full tier: blur radius 20. Lite / power-saving tier: blur radius 8.
enum DSGlass {
    static let clarityDefault: Double = 0.75
    static let blurFull: CGFloat = 20
    static let blurLite: CGFloat = 8

    /// Light glass panel over the viewfinder (dark text on light glass).
    /// iOS 26: .glassEffect with a light tint. iOS 17–25: DSFallbackGlass
    /// (ultraThin material + kilau + highlight tepi + bayangan — lihat
    /// GlassViews.swift). Di bawah kejernihan 0,25 panel jatuh ke surface
    /// solid di SEMUA jalur (penegakan kontras, komponen 11; nilai yang
    /// masuk sudah dijepit SettingsStore.clampedClarity ke 0,25–1).
    /// PERBAIKAN 10 Des 2026: fallback lama hanya .ultraThinMaterial polos
    /// — di iPhone user (iOS 17.5.1, tanpa .glassEffect) terlihat abu-abu
    /// kusam, bukan kaca; plus bayangan lembut di kedua jalur supaya
    /// panel terangkat dari preview video.
    @ViewBuilder
    static func panel<Content: View>(clarity: Double, @ViewBuilder content: () -> Content) -> some View {
        if clarity < 0.25 {
            content()
                .background(Color.dsSurface, in: .rect(cornerRadius: .dsRadiusLG))
                .shadow(color: .black.opacity(0.2), radius: 12, x: 0, y: 6)
        } else {
            #if swift(>=6.2)
            if #available(iOS 26.0, *) {
                content()
                    .glassEffect(.regular.tint(.white.opacity(0.25 * clarity + 0.1)), in: .rect(cornerRadius: .dsRadiusLG))
                    .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 8)
            } else {
                content()
                    .modifier(DSFallbackGlass(shape: .rect(cornerRadius: .dsRadiusLG), clarity: clarity))
            }
            #else
            content()
                .modifier(DSFallbackGlass(shape: .rect(cornerRadius: .dsRadiusLG), clarity: clarity))
            #endif
        }
    }
}

// MARK: - Motion

extension Animation {
    static let dsFast = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.12)
    static let dsBase = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.20)
    static let dsSlow = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.35)
    /// Mode switch / camera switch blur crossfade (250 ms).
    static let dsBlurTransition = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.25)
    static let dsSpring = Animation.spring(response: 0.35, dampingFraction: 0.8)
}
