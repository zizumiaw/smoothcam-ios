// ModeCarousel.swift — S03: carousel 8 mode Liquid Glass (komponen 2).
//
// Chip teks horizontal, snap-to-center, mode yang tidak didukung perangkat
// (dari hasil audit S01) DISEMBUNYIKAN, bukan di-disable (keputusan desain).
// Mode terpilih: teks aksen semibold + pill aksen. Ganti mode memicu
// transisi blur 250 ms di CameraView (BlurTransition).

import SwiftUI

extension CameraMode {
    var displayName: String {
        switch self {
        case .timeLapse: return "Time-Lapse"
        case .slowMotion: return "Slo-Mo"
        case .cinematic: return "Cinematic"
        case .video: return "Video"
        case .photo: return "Foto"
        case .portrait: return "Portrait"
        case .pro: return "Pro"
        case .filter: return "Filter"
        }
    }

    /// True bila mode ini merekam video (shutter = tombol rekam merah).
    var isVideoMode: Bool {
        switch self {
        case .timeLapse, .slowMotion, .cinematic, .video: return true
        case .photo, .portrait, .pro, .filter: return false
        }
    }

    /// Ikon SF Symbol per mode.
    var iconName: String {
        switch self {
        case .timeLapse: return "timelapse"
        case .slowMotion: return "tortoise.fill"
        case .cinematic: return "film.fill"
        case .video: return "video.fill"
        case .photo: return "camera.fill"
        case .portrait: return "person.crop.square.fill"
        case .pro: return "slider.horizontal.3"
        case .filter: return "camera.filters"
        }
    }
}

struct ModeCarousel: View {
    @Binding var selected: CameraMode
    /// Mode yang didukung perangkat (dari audit S01). Slo-Mo disembunyikan
    /// bila perangkat tidak dukung high-frame-rate.
    var supportedModes: [CameraMode] = CameraMode.allCases
    var isRecording: Bool = false
    var clarity: Double = 0.75

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(supportedModes, id: \.self) { mode in
                    ModeChip(
                        mode: mode,
                        isSelected: mode == selected,
                        clarity: clarity
                    ) {
                        guard !isRecording else { return }
                        selected = mode
                    }
                    .accessibilityLabel(
                        mode.displayName + (mode == selected ? ", mode terpilih" : "")
                    )
                }
            }
            .padding(.horizontal, .dsSpace3)
            .padding(.vertical, .dsSpace2)
        }
        .frame(height: 56)
        .dsGlassCapsule(clarity: clarity)
        .disabled(isRecording)
    }
}

private struct ModeChip: View {
    let mode: CameraMode
    let isSelected: Bool
    let clarity: Double
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: mode.iconName)
                    .font(.system(size: 13, weight: .semibold))
                Text(mode.displayName)
                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
            }
            .foregroundStyle(
                isSelected ? Color.dsAccent : Color.dsTextOnDark.opacity(0.85)
            )
            .padding(.horizontal, .dsSpace3)
            .padding(.vertical, .dsSpace2)
            .background(
                isSelected
                    ? Color.dsAccentSoft.opacity(0.9)
                    : Color.clear,
                in: .capsule
            )
            .scaleEffect(isSelected ? 1.05 : 1.0)
            .animation(.dsSpring, value: isSelected)
        }
        .buttonStyle(.plain)
    }
}
