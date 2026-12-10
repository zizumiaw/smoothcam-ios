// StabilizationPanel.swift — S07: pemilih stabilisasi (komponen 7).
//
// 4 kartu: Hardware OIS/EIS, Soft EIS, Horizon Lock ±45°, Horizon Lock 360°.
// Kartu yang tidak didukung perangkat (tanpa giroskop / tanpa OIS — dari
// hasil audit S01) digelapkan + alasan, tidak bisa dipilih.
// Perubahan mode diterapkan tanpa keluar dari viewfinder.

import SwiftUI

struct StabilizationPanel: View {
    @Binding var mode: StabilizationMode
    /// True bila perangkat punya giroskop (audit S01).
    var hasGyroscope: Bool = true
    /// True bila perangkat punya stabilisasi hardware (audit S01).
    var hasOIS: Bool = true
    var clarity: Double = 0.75
    var onChange: ((StabilizationMode) -> Void)?

    var body: some View {
        DSGlass.panel(clarity: clarity) {
            VStack(alignment: .leading, spacing: .dsSpace3) {
                Text("Stabilisasi")
                    .font(.dsFootnote)
                    .foregroundStyle(Color.dsText)
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8),
                    ],
                    spacing: 8
                ) {
                    ForEach(StabilizationMode.allCases, id: \.self) { option in
                        StabilizationCard(
                            mode: option,
                            isSelected: option == mode,
                            isAvailable: isAvailable(option),
                            unavailableReason: unavailableReason(for: option)
                        ) {
                            mode = option
                            onChange?(option)
                        }
                    }
                }
                if mode == .horizon45 || mode == .horizon360 {
                    Text(horizonNote)
                        .font(.dsCaption)
                        .foregroundStyle(Color.dsTextMuted)
                }
            }
            .padding(.dsSpace4)
        }
        // PERBAIKAN 10 Des 2026 (komponen 7): haptic saat ganti mode
        // stabilisasi (satu tick per pilihan).
        .sensoryFeedback(.selection, trigger: mode)
    }

    private func isAvailable(_ option: StabilizationMode) -> Bool {
        switch option {
        case .hardware: return hasOIS
        case .softEIS, .horizon45, .horizon360: return hasGyroscope
        }
    }

    private func unavailableReason(for option: StabilizationMode) -> String? {
        guard !isAvailable(option) else { return nil }
        switch option {
        case .hardware: return "Perangkat ini tidak punya stabilisasi hardware"
        case .softEIS, .horizon45, .horizon360:
            return "Tidak tersedia — perangkat tanpa giroskop"
        }
    }

    private var horizonNote: String {
        mode == .horizon45
            ? "Horizon Lock ±45°: horizon ditahan sampai kemiringan 45°."
            : "Horizon Lock 360°: horizon ditahan pada putaran penuh."
    }
}

extension StabilizationMode: CaseIterable {
    static var allCases: [StabilizationMode] {
        [.hardware, .softEIS, .horizon45, .horizon360]
    }

    var displayName: String {
        switch self {
        case .hardware: return "Hardware OIS/EIS"
        case .softEIS: return "Soft EIS"
        case .horizon45: return "Horizon Lock ±45°"
        case .horizon360: return "Horizon Lock 360°"
        }
    }

    var iconName: String {
        switch self {
        case .hardware: return "camera.aperture"
        case .softEIS: return "gyroscope"
        case .horizon45: return "angle"
        case .horizon360: return "rotate.3d"
        }
    }

    var subtitle: String {
        switch self {
        case .hardware: return "Stabilisasi perangkat"
        case .softEIS: return "Gyro Core Motion"
        case .horizon45: return "Tahan horizon s/d 45°"
        case .horizon360: return "Putaran penuh"
        }
    }
}

private struct StabilizationCard: View {
    let mode: StabilizationMode
    let isSelected: Bool
    let isAvailable: Bool
    let unavailableReason: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: mode.iconName)
                        .font(.system(size: 22))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.dsAccent)
                    }
                }
                Text(mode.displayName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(isAvailable ? mode.subtitle : (unavailableReason ?? "Tidak tersedia"))
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsTextMuted)
                    .lineLimit(2)
            }
            .padding(.dsSpace3)
            .frame(height: 64, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.dsAccentSoft : Color.dsSurfaceGlass,
                in: .rect(cornerRadius: .dsRadiusMD)
            )
            .overlay {
                RoundedRectangle(cornerRadius: .dsRadiusMD)
                    .stroke(
                        isSelected ? Color.dsAccent : Color.dsBorder,
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .foregroundStyle(isAvailable ? Color.dsText : Color.dsTextMuted)
            .opacity(isAvailable ? 1 : 0.6)
            // PERBAIKAN 10 Des 2026 (komponen 7): transisi border/bg pakai
            // .dsSpring; border accent 2pt + bg accent-soft + checkmark
            // saat terpilih sudah sesuai spek (tidak diubah); kartu yang
            // tidak tersedia tetap digelapkan + alasan di sub-label.
            .animation(.dsSpring, value: isSelected)
        }
        .buttonStyle(DSPressButtonStyle())
        .disabled(!isAvailable)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityLabel(
            "\(mode.displayName), \(isAvailable ? mode.subtitle : (unavailableReason ?? "tidak tersedia"))"
                + (isSelected ? ", terpilih" : "")
        )
    }
}
