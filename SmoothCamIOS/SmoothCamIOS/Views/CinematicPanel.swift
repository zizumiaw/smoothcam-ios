// CinematicPanel.swift — S04: kontrol mode Cinematic (komponen 4, 5, 6).
//
// - Slider bukaan virtual f/1.4–f/16.0 (skala logaritmik, langkah 1/3 stop)
// - Pemilih mesin AI penuh / Lite (auto dari audit + override manual)
// - Toggle face tracking + tombol "Fokus tengah" (alternatif tap-to-focus)
// - Toggle efek MGC 3-strip (default mati)
// - Pengukur fps bokeh + resolusi segmentasi aktif (JUJUR — angka ukur,
//   bukan klaim "real-time 4K/60").
// Di Mode Lite, rentang bukaan dijepit 1.8–8.0 (komponen 4).

import SwiftUI

struct CinematicPanel: View {
    @Binding var settings: CinematicSettings
    /// Mesin efektif saat ini (auto dari audit / override manual).
    var effectiveEngine: EngineTier
    /// True bila perangkat tier Lite (rentang bukaan dijepit).
    var isLite: Bool = false
    /// Nil = masih mengukur; panel tidak lagi menampilkan "0 fps" yang
    /// ambigu antara belum mengukur, terlalu lambat, dan gagal.
    var measuredFPS: Double?
    /// Sisi panjang input segmentasi (px), mis. 960 untuk 540×960.
    var segmentationLongSide: Int = 720
    var bokehError: String?
    /// Alasan preview olahan/bokeh tidak aktif, bila ada.
    var processingError: String?
    var clarity: Double = 0.75
    /// Dipanggil saat mesin diubah (disimpan ke AppPreferences.engineOverride).
    var onEngineChange: ((EngineTier?) -> Void)?
    var onCenterFocus: (() -> Void)?

    /// Skala f-stop 1/3 stop: 1.4, 1.6, 1.8, 2.0, 2.2, 2.5, 2.8, 3.2, 3.5,
    /// 4.0, 4.5, 5.0, 5.6, 6.3, 7.1, 8.0, 9.0, 10, 11, 13, 14, 16.
    static let fStops: [Double] = [
        1.4, 1.6, 1.8, 2.0, 2.2, 2.5, 2.8, 3.2, 3.5, 4.0, 4.5, 5.0,
        5.6, 6.3, 7.1, 8.0, 9.0, 10, 11, 13, 14, 16,
    ]

    private var apertureRange: ClosedRange<Double> {
        isLite ? 1.8...8.0 : 1.4...16.0
    }

    var body: some View {
        DSGlass.panel(clarity: clarity) {
            VStack(spacing: .dsSpace2) {
            // --- Bukaan virtual.
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Bukaan")
                        .font(.dsFootnote)
                        .foregroundStyle(Color.dsText)
                    Spacer()
                    Text("f/\(String(format: "%.1f", settings.apertureF))")
                        .font(.dsMono)
                        .foregroundStyle(Color.dsText)
                        // PERBAIKAN 10 Des 2026: angka f-stop bergeser
                        // halus saat slider diseret (bukan lompat).
                        .contentTransition(.numericText())
                    Text(blurDescription)
                        .font(.dsCaption)
                        .foregroundStyle(Color.dsTextMuted)
                }
                // Slider bukaan: skala logaritmik (t 0–1) + snap ke 1/3 stop
                // terdekat dari fStops — sesuai komponen 4.
                Slider(
                    value: Binding(
                        get: {
                            Self.t(
                                forAperture: settings.apertureF,
                                range: apertureRange
                            )
                        },
                        set: {
                            settings.apertureF = Self.aperture(
                                forT: $0, range: apertureRange
                            )
                        }
                    ),
                    in: 0...1
                )
                .tint(Color.dsAccent)
                // PERBAIKAN 10 Des 2026 (komponen 4): haptic ringan tiap
                // 1/3 stop yang dilewati — apertureF berubah hanya saat
                // snap ke stop terdekat, jadi tidak bergetar terus.
                .sensoryFeedback(.selection, trigger: settings.apertureF)
                .accessibilityLabel("Bukaan f \(String(format: "%.1f", settings.apertureF)), \(blurDescription)")
                HStack {
                    Text("f/\(String(format: "%.1f", apertureRange.lowerBound)) · blur maks")
                    Spacer()
                    Text("f/\(String(format: "%.1f", apertureRange.upperBound)) · fokus luas")
                }
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
            }

            // --- Mesin AI / Lite.
            HStack {
                Text("Mesin")
                    .font(.dsFootnote)
                    .foregroundStyle(Color.dsText)
                Spacer()
                Picker("Mesin", selection: Binding(
                    get: { effectiveEngine },
                    set: { onEngineChange?($0) }
                )) {
                    Text("AI penuh").tag(EngineTier.ai)
                    Text("Lite").tag(EngineTier.lite)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)
                // PERBAIKAN 10 Des 2026 (komponen 6, 19): haptic saat
                // ganti mesin. Pill geser bawaan UISegmentedControl
                // dipertahankan — animasi .dsSpring kustom tidak bisa
                // disetel pada kontrol UIKit ini dari SwiftUI.
                .sensoryFeedback(.selection, trigger: effectiveEngine)
            }
            Text(isLite ? "Mode Lite: segmentasi resolusi lebih rendah, bukaan dijepit f/1.8–f/8.0." : "AI penuh: segmentasi resolusi penuh.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
                .frame(maxWidth: .infinity, alignment: .leading)

            // --- Face tracking + fokus tengah + MGC.
            HStack(spacing: .dsSpace3) {
                Toggle("Face tracking", isOn: $settings.faceTracking)
                    .font(.dsFootnote)
                    // PERBAIKAN 10 Des 2026: haptic eksplisit per toggle
                    // (di samping haptic bawaan UISwitch).
                    .sensoryFeedback(.selection, trigger: settings.faceTracking)
                Button("Fokus tengah") {
                    // PERBAIKAN 10 Des 2026: haptic ringan saat fokus
                    // tengah (alternatif tap-to-focus, komponen 5).
                    DSHaptics.light()
                    onCenterFocus?()
                }
                .font(.dsFootnote)
                .buttonStyle(.bordered)
                .tint(Color.dsAccent)
                .accessibilityLabel("Fokus ke tengah frame")
            }
            Toggle("Efek 3-Strip (rolling-shutter)", isOn: $settings.mgcEffect)
                .font(.dsFootnote)
                .sensoryFeedback(.selection, trigger: settings.mgcEffect)

            // --- Denoise eksplisit (M3 — kriteria v5.1 "Fixed Over Denoise").
            // AVFoundation tidak punya API denoise perangkat; tuning lewat
            // CINoiseReduction (noiseLevel 0,02 = default Core Image,
            // sharpness 0,6 jaga detail). Mati = tanpa denoise tambahan.
            Toggle("Denoise hemat detail", isOn: $settings.denoise.enabled)
                .font(.dsFootnote)
                .sensoryFeedback(.selection, trigger: settings.denoise.enabled)
            Text("Noise 0,02 · ketajaman 0,6 — penghalusan minimal, detail dijaga.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
                .frame(maxWidth: .infinity, alignment: .leading)

            // --- Pengukur fps (jujur).
            HStack(spacing: .dsSpace2) {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .foregroundStyle(Color.dsTextMuted)
                Text(bokehStatusText)
                    .font(.dsMonoSmall)
                    .foregroundStyle(Color.dsTextMuted)
                // PERBAIKAN 13 Des 2026 (instruksi xel "jangan
                // turunkan kualitas"): segmentasi tidak lagi turun
                // otomatis — label status jujur tier tetap, fps di
                // sebelahnya tetap angka terukur apa adanya.
                Text("kualitas tetap")
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsTextMuted)
                Spacer()
            }
            if let processingError {
                Text("Bokeh tidak aktif: \(processingError)")
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsDanger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let bokehError {
                Text(bokehError)
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsDanger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            }
            .padding(.dsSpace3)
        }
    }

    private var bokehStatusText: String {
        if processingError != nil {
            return "Bokeh: mati · segmentasi \(segmentationLongSide)p"
        }
        guard let measuredFPS else {
            return "Bokeh: mengukur… · segmentasi \(segmentationLongSide)p"
        }
        return "Bokeh: \(String(format: "%.0f", measuredFPS)) fps · segmentasi \(segmentationLongSide)p"
    }

    private var blurDescription: String {
        switch settings.apertureF {
        case ..<2.0: return "blur latar kuat"
        case ..<4.0: return "blur latar sedang"
        case ..<8.0: return "blur latar ringan"
        default: return "hampir semua tajam"
        }
    }

    /// Posisi slider (0–1) untuk satu f-stop — skala logaritmik.
    private static func t(forAperture f: Double, range: ClosedRange<Double>) -> Double {
        let clamped = min(max(f, range.lowerBound), range.upperBound)
        return (log(clamped) - log(range.lowerBound))
            / (log(range.upperBound) - log(range.lowerBound))
    }

    /// f-stop untuk posisi slider — di-snap ke 1/3 stop terdekat.
    private static func aperture(forT t: Double, range: ClosedRange<Double>) -> Double {
        let value = exp(
            log(range.lowerBound)
                + t * (log(range.upperBound) - log(range.lowerBound))
        )
        let stops = fStops.filter { range.contains($0) }
        return stops.min(by: { abs($0 - value) < abs($1 - value) }) ?? value
    }
}
