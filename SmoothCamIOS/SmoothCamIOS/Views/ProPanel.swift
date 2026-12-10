// ProPanel.swift — S05: 5 baris kontrol manual Pro (komponen 16).
//
// ISO, Shutter, Fokus manual, White balance, EV — masing-masing dijepit
// ke batas sensor format aktif (ProControls.clamp). Saat nilai diminta di
// luar batas, label nilai berkedip warning 1x + haptic (state clamped).
// Tap nilai → kembali ke auto. Tombol "Otomatis" mereset semua.

import SwiftUI

struct ProPanel: View {
    @Binding var settings: ProSettings
    var limits: ProLimits
    /// Field yang terakhir dijepit (untuk peringatan singkat).
    var clampedFields: [String] = []
    var clarity: Double = 0.75
    var onApply: ((ProSettings) -> Void)?
    var onReset: (() -> Void)?

    var body: some View {
        DSGlass.panel(clarity: clarity) {
            VStack(spacing: .dsSpace2) {
                header
                ProControlRow(
                    label: "ISO",
                    valueLabel: settings.iso.map { "\(Int($0))" } ?? "Auto",
                    value: Binding(
                        get: { Double(settings.iso ?? limits.minISO) },
                        set: { settings.iso = Float($0); onApply?(settings) }
                    ),
                    range: Double(limits.minISO)...Double(limits.maxISO),
                    step: 1,
                    format: { "\(Int($0))" },
                    onAuto: { settings.iso = nil; onApply?(settings) }
                )
                ProControlRow(
                    label: "Shutter",
                    valueLabel: settings.exposureDurationSeconds.map {
                        ProControls.shutterLabel(seconds: $0)
                    } ?? "Auto",
                    value: Binding(
                        get: { logShutter(settings.exposureDurationSeconds ?? 1.0 / 60) },
                        set: {
                            settings.exposureDurationSeconds = expShutter($0)
                            onApply?(settings)
                        }
                    ),
                    range: logShutter(ProLimits.uiMinShutterSeconds)...logShutter(ProLimits.uiMaxShutterSeconds),
                    step: 0.01,
                    format: { ProControls.shutterLabel(seconds: expShutter($0)) },
                    onAuto: { settings.exposureDurationSeconds = nil; onApply?(settings) }
                )
                ProControlRow(
                    label: "Fokus",
                    valueLabel: settings.lensPosition.map {
                        String(format: "%.2f", $0)
                    } ?? "Auto",
                    value: Binding(
                        get: { Double(settings.lensPosition ?? 0.5) },
                        set: { settings.lensPosition = Float($0); onApply?(settings) }
                    ),
                    range: 0...1,
                    step: 0.01,
                    format: { String(format: "%.2f", $0) },
                    onAuto: { settings.lensPosition = nil; onApply?(settings) }
                )
                ProControlRow(
                    label: "White balance",
                    valueLabel: settings.whiteBalanceKelvin.map {
                        "\(Int($0)) K"
                    } ?? "Auto",
                    value: Binding(
                        get: { settings.whiteBalanceKelvin ?? 5500 },
                        set: { settings.whiteBalanceKelvin = $0; onApply?(settings) }
                    ),
                    range: limits.minWhiteBalanceKelvin...limits.maxWhiteBalanceKelvin,
                    step: 50,
                    format: { "\(Int($0)) K" },
                    onAuto: { settings.whiteBalanceKelvin = nil; onApply?(settings) }
                )
                ProControlRow(
                    label: "EV",
                    valueLabel: settings.exposureTargetBias.map {
                        String(format: "%+.1f", $0)
                    } ?? "Auto",
                    value: Binding(
                        get: { Double(settings.exposureTargetBias ?? 0) },
                        set: { settings.exposureTargetBias = Float($0); onApply?(settings) }
                    ),
                    range: Double(limits.minExposureBias)...Double(limits.maxExposureBias),
                    step: 0.1,
                    format: { String(format: "%+.1f", $0) },
                    onAuto: { settings.exposureTargetBias = nil; onApply?(settings) }
                )
                if !clampedFields.isEmpty {
                    Text("Dijepit ke batas sensor: \(clampedFields.joined(separator: ", "))")
                        .font(.dsCaption)
                        .foregroundStyle(Color.dsWarning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.dsSpace4)
        }
        // PERBAIKAN 10 Des 2026 (komponen 16): haptic warning saat ada
        // nilai yang dijepit ke batas sensor (clampedFields baru terisi).
        .onChange(of: clampedFields) { _, newValue in
            if !newValue.isEmpty {
                DSHaptics.warning()
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Kontrol manual")
                .font(.dsFootnote)
                .foregroundStyle(Color.dsText)
            Spacer()
            Button("Otomatis") {
                // PERBAIKAN 10 Des 2026: haptic saat reset semua ke
                // otomatis. Style .bordered dipertahankan (umpan balik
                // tekan bawaan iOS) — tidak diganti DSPressButtonStyle.
                DSHaptics.selection()
                settings = ProSettings()
                onReset?()
            }
            .font(.dsFootnote)
            .buttonStyle(.bordered)
            .tint(Color.dsAccent)
            .accessibilityLabel("Kembalikan semua kontrol manual ke otomatis")
        }
    }

    /// Slider shutter memakai skala log (1/8000–1 dtk terasa merata).
    private func logShutter(_ seconds: Double) -> Double {
        log(seconds / ProLimits.uiMinShutterSeconds)
            / log(ProLimits.uiMaxShutterSeconds / ProLimits.uiMinShutterSeconds)
    }

    private func expShutter(_ t: Double) -> Double {
        ProLimits.uiMinShutterSeconds
            * pow(ProLimits.uiMaxShutterSeconds / ProLimits.uiMinShutterSeconds, t)
    }
}

/// Satu baris kontrol Pro: label + slider + nilai (lebar 64, rata kanan).
/// Tap nilai = kembali ke auto untuk kontrol itu.
private struct ProControlRow: View {
    let label: String
    let valueLabel: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    let onAuto: () -> Void

    var body: some View {
        HStack(spacing: .dsSpace3) {
            Text(label)
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
                .frame(width: 76, alignment: .leading)
            Slider(value: $value, in: range, step: step)
                .tint(Color.dsAccent)
                .accessibilityLabel("\(label) \(valueLabel)")
            Button(valueLabel) {
                // PERBAIKAN 10 Des 2026: haptic ringan saat tap nilai →
                // kembali ke otomatis (komponen 16).
                DSHaptics.selection()
                onAuto()
            }
            .font(.dsMonoSmall)
            .foregroundStyle(Color.dsText)
            .frame(width: 64, alignment: .trailing)
            .buttonStyle(DSPressButtonStyle())
            .accessibilityLabel("\(label), \(valueLabel). Ketuk untuk kembali ke otomatis")
        }
        .frame(height: 44)
    }
}
