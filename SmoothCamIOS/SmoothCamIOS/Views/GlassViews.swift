// GlassViews.swift — Liquid Glass (S10, komponen 11): permukaan kaca
// untuk tombol bundar & chip, + ShareSheet + transisi blur.
//
// .glassEffect hanya ada di iOS 26 — semua helper di sini memakai
// #available dan jatuh ke DSFallbackGlass (Material blur + kilau +
// highlight tepi + bayangan) di iOS 17–25 (pola yang sama dengan
// DSGlass.panel di Tokens.swift). Kejernihan (clarity) dari
// AppPreferences.glassClarity; di bawah 0,25 panel jatuh ke surface solid
// (penegakan kontras, lihat SettingsStore.clampedClarity).

import SwiftUI
import UIKit

// MARK: - Haptics (dipakai ulang semua kontrol)
//
// PERBAIKAN 10 Des 2026: helper haptic terpusat supaya shutter/zoom
// (CameraView.swift / ZoomWheel.swift — di luar file workstream ini) bisa
// memakai pola yang sama tanpa mengulang generator UIKit. Di dalam
// SwiftUI, prefer .sensoryFeedback(trigger:) bila memungkinkan; helper
// ini untuk aksi imperatif (tap tombol nilai, clamp, fokus tengah).
// PERBAIKAN 11 Des 2026 (build #92 gagal kompilasi, exit 65):
// UIFeedbackGenerator terisolasi @MainActor di Swift 6, sementara helper
// ini dipanggil dari mana saja (termasuk konteks nonisolated). Hop via
// Task { @MainActor } — haptic sifatnya fire-and-forget, jeda hop tidak
// terasa. Pola yang sama dengan CaptureEngine (Task @MainActor).
enum DSHaptics {
    /// Ketuk ringan — ganti pilihan / tap tombol nilai.
    static func selection() { Task { @MainActor in UISelectionFeedbackGenerator().selectionChanged() } }
    static func light() { Task { @MainActor in UIImpactFeedbackGenerator(style: .light).impactOccurred() } }
    static func medium() { Task { @MainActor in UIImpactFeedbackGenerator(style: .medium).impactOccurred() } }
    static func heavy() { Task { @MainActor in UIImpactFeedbackGenerator(style: .heavy).impactOccurred() } }
    static func success() { Task { @MainActor in UINotificationFeedbackGenerator().notificationOccurred(.success) } }
    static func warning() { Task { @MainActor in UINotificationFeedbackGenerator().notificationOccurred(.warning) } }
    static func error() { Task { @MainActor in UINotificationFeedbackGenerator().notificationOccurred(.error) } }
}

// MARK: - Press state (komponen 11: scale 0.96 saat ditekan, 120 ms)
//
// PERBAIKAN 10 Des 2026: ButtonStyle tekan generik untuk tombol plain
// (chip mode, kartu stabilisasi, thumbnail filter, tombol nilai Pro).
// Tombol .bordered (ProPanel "Otomatis", CinematicPanel "Fokus tengah")
// TIDAK diganti — sudah punya umpan balik tekan bawaan iOS.
struct DSPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.dsFast, value: configuration.isPressed)
    }
}

/// Press state khusus shutter (komponen 1: scale 0.92, 120 ms).
///
/// PERBAIKAN 10 Des 2026: dipisah dari DSPressButtonStyle (0.96) karena
/// shutter punya target tekan sendiri; dipakai CameraView.shutterButton
/// (file di luar workstream ini — lihat patch di laporan).
struct DSShutterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.dsFast, value: configuration.isPressed)
    }
}

/// Redup 0,4 saat disabled (komponen 11) — dibaca dari environment agar
/// ButtonStyle (yang tidak punya akses isEnabled di configuration) tetap
/// bisa memakainya.
private struct DisabledDim: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.4)
    }
}

// MARK: - Fallback kaca iOS 17–25 (dipakai semua permukaan kaca)
//
// PERBAIKAN 10 Des 2026: iPhone user iOS 17.5.1 TIDAK melihat .glassEffect
// (iOS 26) — yang terlihat hanya jalur fallback ini. Sebelumnya fallback
// hanya .ultraThinMaterial polos (terlihat abu-abu kusam, bukan kaca).
// Sekarang ditambah: gradasi putih atas→bawah (kilau cahaya), highlight
// tepi putih tipis 0,75pt (inner stroke), dan bayangan lembut — supaya
// tetap terasa kaca di atas preview video. Saat ditekan (`pressed`),
// kilau putih naik sesaat (kejernihan naik, komponen 11). Di bawah
// kejernihan 0,25 jatuh ke surface solid (penegakan kontras).
struct DSFallbackGlass<S: Shape>: ViewModifier {
    var shape: S
    var clarity: Double
    var pressed: Bool = false
    var shadowRadius: CGFloat = 12

    func body(content: Content) -> some View {
        if clarity < 0.25 {
            content
                .background(Color.dsSurface, in: shape)
                .shadow(color: .black.opacity(0.2), radius: shadowRadius, x: 0, y: 6)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                // PERBAIKAN 13 Des 2026 (v7 "menu bawah tidak bisa
                // ditekan"): kedua overlay dekoratif ini WAJIB
                // allowsHitTesting(false). Fill gradasi menutupi seluruh
                // bounds container — tanpa ini, overlay menelan semua tap
                // yang ditujukan ke kontrol di DALAM container (chip
                // ModeCarousel, kartu StabilizationPanel, slider
                // CinematicPanel/ProPanel) karena Button di dalam
                // container bukan ancestor overlay. Tombol kaca bundar
                // (gir/diagnostik) tetap hidup karena overlay-nya di
                // dalam label Button itu sendiri. Pola yang sama sudah
                // dipakai overlay dekoratif di Overlays.swift.
                .overlay {
                    shape.fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(0.16 * clarity + (pressed ? 0.10 : 0)),
                                .white.opacity(0.03),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
                }
                .overlay {
                    // PERBAIKAN 11 Des 2026 (build #92): strokeBorder hanya
                    // ada di InsettableShape, sedangkan DSFallbackGlass
                    // generik S: Shape — pakai stroke (garis 0,75pt,
                    // selisih visual dengan strokeBorder diabaikan).
                    shape.stroke(.white.opacity(0.35), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.28), radius: shadowRadius, x: 0, y: 6)
        }
    }
}

// MARK: - Tombol kaca bundar (Ø44/Ø56, komponen 11)

struct GlassCircleButtonStyle: ButtonStyle {
    var diameter: CGFloat = 44
    var isActive: Bool = false
    var clarity: Double = 0.75

    // PERBAIKAN 10 Des 2026 (komponen 11): saat ditekan, kejernihan naik
    // sesaat (+0,2) — di iOS 26 lewat tint glassEffect, di fallback
    // iOS 17–25 lewat kilau putih yang lebih kuat (DSFallbackGlass);
    // disabled → opacity 0,4 (DisabledDim).
    func makeBody(configuration: Configuration) -> some View {
        let effectiveClarity = min(1.0, clarity + (configuration.isPressed ? 0.2 : 0.0))
        Group {
            #if swift(>=6.2)
            if #available(iOS 26.0, *) {
                configuration.label
                    .frame(width: diameter, height: diameter)
                    .background {
                        Circle()
                            .glassEffect(
                                .regular.tint(
                                    (isActive ? Color.dsAccent : .white)
                                        .opacity(0.25 * effectiveClarity + 0.1)
                                ),
                                in: .circle
                            )
                    }
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
            } else {
                configuration.label
                    .frame(width: diameter, height: diameter)
                    .modifier(DSFallbackGlass(
                        shape: .circle,
                        clarity: effectiveClarity,
                        pressed: configuration.isPressed,
                        shadowRadius: 8
                    ))
            }
            #else
            configuration.label
                .frame(width: diameter, height: diameter)
                .modifier(DSFallbackGlass(
                    shape: .circle,
                    clarity: effectiveClarity,
                    pressed: configuration.isPressed,
                    shadowRadius: 8
                ))
            #endif
        }
        .foregroundStyle(isActive ? Color.dsOnAccent : Color.dsTextOnDark)
        .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
        .animation(.dsFast, value: configuration.isPressed)
        .modifier(DisabledDim())
    }
}

extension View {
    /// Panel kaca bundar (chip/pill) di atas preview — iOS 26 glassEffect,
    /// fallback DSFallbackGlass (kilau + highlight tepi + bayangan).
    /// PERBAIKAN 10 Des 2026: bayangan lembut juga di jalur iOS 26.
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
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 6)
        } else {
            self.modifier(DSFallbackGlass(shape: .capsule, clarity: clarity))
        }
        #else
        self.modifier(DSFallbackGlass(shape: .capsule, clarity: clarity))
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
