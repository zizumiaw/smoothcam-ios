// ModeCarousel.swift — S03: carousel 8 mode Liquid Glass (komponen 2).
//
// Chip teks horizontal, snap-to-center, mode yang tidak didukung perangkat
// (dari hasil audit S01) DISEMBUNYIKAN, bukan di-disable (keputusan desain).
// Mode terpilih: teks aksen semibold + pill aksen. Ganti mode memicu
// transisi blur 250 ms di CameraView (BlurTransition).
//
// PERBAIKAN 13 Des 2026 (tombol bawah tidak responsif v10 — keluhan xel
// spesifik: tombol rekam + chip menu Foto/Video/dll): carousel berada
// di tumpukan bottomControls yang dievaluasi ulang tiap publish gyro/
// histogram/bokeh karena CameraView meng-observe 4 ObservableObject.
// Isolasi subtree: API diubah dari @Binding menjadi nilai + closure
// (dengan Binding, == tidak bermakna — instance lama & baru membaca
// nilai live yang sama) dan ModeCarousel/ModeChip Equatable, sehingga
// invalidasi frekuensi tinggi tidak membangun ulang ScrollView + 8
// chip. Call site CameraView WAJIB disesuaikan + diberi `.equatable()`
// (kode persis dilaporkan ke koordinator). Gesture: tap chip TIDAK
// bersaing dengan drag slider zoom (area gesture slider hanya track
// 36 pt di kapsulnya sendiri, terpisah spacing dari carousel/shutter)
// dan tidak ada overlay dekoratif di atas chip (DSFallbackGlass sudah
// allowsHitTesting(false) sejak v8); yang menunda rasa tap chip adalah
// (a) evaluasi ulang body di atas, (b) configureSession sinkron di
// main thread pada jalur tap (dilaporkan ke koordinator), dan
// (c) perilaku standar ScrollView: sentuhan pertama saat carousel
// masih meluncur/snap hanya menghentikan scroll.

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

struct ModeCarousel: View, Equatable {
    // PERBAIKAN 13 Des 2026: == hanya input nilai; closure onSelect
    // perilakunya stabil. @State centeredMode tetap menginvalidasi
    // carousel sendiri saat scroll (chip tengah berubah).
    nonisolated static func == (lhs: ModeCarousel, rhs: ModeCarousel) -> Bool {
        lhs.selected == rhs.selected
            && lhs.supportedModes == rhs.supportedModes
            && lhs.isRecording == rhs.isRecording
            && lhs.clarity == rhs.clarity
    }

    /// Mode aktif dari CaptureEngine.mode.
    var selected: CameraMode
    /// Tap chip — diteruskan CameraView ke changeMode(_:).
    var onSelect: (CameraMode) -> Void
    /// Mode yang didukung perangkat (dari audit S01). Slo-Mo disembunyikan
    /// bila perangkat tidak dukung high-frame-rate.
    var supportedModes: [CameraMode] = CameraMode.allCases
    var isRecording: Bool = false
    var clarity: Double = 0.75

    /// Chip yang sedang di tengah viewport — untuk scale 1.08 + snap.
    /// PERBAIKAN 10 Des 2026 (komponen 2): TERPISAH dari `selected` —
    /// menggeser carousel saja TIDAK mengganti mode; mode hanya berubah
    /// saat chip diketuk. Sebelumnya tidak ada snap-to-center sama sekali.
    @State private var centeredMode: CameraMode?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(supportedModes, id: \.self) { mode in
                    ModeChip(
                        mode: mode,
                        isSelected: mode == selected,
                        isCentered: mode == centeredMode,
                        clarity: clarity
                    ) {
                        guard !isRecording else { return }
                        onSelect(mode)
                    }
                    .equatable()
                    .id(mode)
                    .accessibilityLabel(
                        mode.displayName + (mode == selected ? ", mode terpilih" : "")
                    )
                }
            }
            .padding(.horizontal, .dsSpace3)
            .padding(.vertical, .dsSpace2)
            .scrollTargetLayout()
        }
        .frame(height: 56)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $centeredMode, anchor: .center)
        .dsGlassCapsule(clarity: clarity)
        .disabled(isRecording)
        // PERBAIKAN 10 Des 2026: haptic saat ganti mode + chip terpilih
        // selalu dibawa ke tengah (snap-to-center, .dsSpring).
        .sensoryFeedback(.selection, trigger: selected)
        // PERBAIKAN 13 Des 2026: tulis @State hanya bila berubah —
        // penulisan nilai sama tetap menginvalidasi body carousel.
        .onAppear {
            if centeredMode != selected { centeredMode = selected }
        }
        .onChange(of: selected) { _, newValue in
            if centeredMode != newValue {
                withAnimation(.dsSpring) { centeredMode = newValue }
            }
        }
        .onChange(of: supportedModes) { _, _ in
            if centeredMode != selected { centeredMode = selected }
        }
    }
}

private struct ModeChip: View, Equatable {
    // PERBAIKAN 13 Des 2026: saat scroll, centeredMode berubah per
    // chip yang dilewati; Equatable membuat hanya chip yang status
    // tengah/terpilihnya berubah yang dievaluasi ulang, bukan 8 chip.
    // Closure action perilakunya stabil per mode.
    nonisolated static func == (lhs: ModeChip, rhs: ModeChip) -> Bool {
        lhs.mode == rhs.mode
            && lhs.isSelected == rhs.isSelected
            && lhs.isCentered == rhs.isCentered
            && lhs.clarity == rhs.clarity
    }

    let mode: CameraMode
    let isSelected: Bool
    let isCentered: Bool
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
            // PERBAIKAN 13 Des 2026: area tap chip hanya ±34 pt
            // (teks + padding vertikal) — di bawah target nyaman 44 pt
            // dan terasa "tidak kena" saat ditekan cepat. Frame 40 pt
            // sesudah background memperbesar area tap tanpa mengubah
            // ukuran pill visual; total konten 40 + padding 16 = 56 pt
            // pas dengan frame carousel.
            .frame(minHeight: 40)
            .contentShape(Rectangle())
            // PERBAIKAN 10 Des 2026 (komponen 2): chip di tengah viewport
            // membesar 1.08 saat drag/snap; scale 1.05 lama pada chip
            // terpilih DIHAPUS supaya tidak berebut dengan scale tengah.
            .scaleEffect(isCentered ? 1.08 : 1.0)
            .animation(.dsSpring, value: isCentered)
            .animation(.dsSpring, value: isSelected)
        }
        .buttonStyle(DSPressButtonStyle())
    }
}
