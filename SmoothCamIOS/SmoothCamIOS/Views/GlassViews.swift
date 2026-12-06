// GlassViews.swift — Liquid Glass (S10, komponen 11): permukaan kaca
// untuk tombol bundar & chip, + ShareSheet + transisi blur.
//
// .glassEffect hanya ada di iOS 26 — semua helper di sini memakai
// #available dan jatuh ke Material blur di iOS 17–25 (pola yang sama
// dengan DSGlass.panel di Tokens.swift). Kejernihan (clarity) dari
// AppPreferences.glassClarity; di bawah 0,25 panel jatuh ke surface solid
// (penegakan kontras, lihat SettingsStore.clampedClarity).

import SwiftUI
import UIKit

// MARK: - Tombol kaca bundar (Ø44/Ø56, komponen 11)

struct GlassCircleButtonStyle: ButtonStyle {
    var diameter: CGFloat = 44
    var isActive: Bool = false
    var clarity: Double = 0.75

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: diameter, height: diameter)
            .background {
                #if swift(>=6.2)
                if #available(iOS 26.0, *) {
                    Circle()
                        .glassEffect(
                            .regular.tint(
                                (isActive ? Color.dsAccent : .white)
                                    .opacity(0.25 * clarity + 0.1)
                            ),
                            in: .circle
                        )
                } else {
                    Circle()
                        .fill(.ultraThinMaterial)
                }
                #else
                Circle()
                    .fill(.ultraThinMaterial)
                #endif
            }
            .foregroundStyle(isActive ? Color.dsOnAccent : Color.dsTextOnDark)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.dsFast, value: configuration.isPressed)
    }
}

extension View {
    /// Panel kaca bundar (chip/pill) di atas preview — iOS 26 glassEffect,
    /// fallback ultraThinMaterial.
    @ViewBuilder
    func dsGlassCapsule(clarity: Double = 0.75, isActive: Bool = false) -> some View {
        #if swift(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(
                .regular.tint(
                    (isActive ? Color.dsAccent : .white)
                        .opacity(0.25 * clarity + 0.1)
                ),
                in: .capsule
            )
        } else {
            self.background(.ultraThinMaterial, in: .capsule)
        }
        #else
        self.background(.ultraThinMaterial, in: .capsule)
        #endif
    }
}

// MARK: - Share sheet (UIActivityViewController)

/// Share sheet sistem — dipakai ekspor laporan (S09) & bagikan hasil (S11).
/// "Simpan ke File" muncul sebagai salah satu aksi share sheet.
struct ShareSheet: UIViewControllerRepresentable {
    var activityItems: [Any]
    var onComplete: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: nil
        )
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}

// MARK: - Transisi blur (komponen 23)

/// Modifier blur-transisi 250 ms saat ganti mode / ganti kamera / pindah
/// lensa: blur 0 → 12 → 0. Menghormati Reduce Motion (bila aktif, tidak
/// ada blur — langsung potong).
struct BlurTransition: ViewModifier {
    var isTransitioning: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .blur(radius: (isTransitioning && !reduceMotion) ? 12 : 0)
            .animation(.dsBlurTransition, value: isTransitioning)
            .disabled(isTransitioning)
    }
}

extension View {
    func blurTransition(_ isTransitioning: Bool) -> some View {
        modifier(BlurTransition(isTransitioning: isTransitioning))
    }
}
