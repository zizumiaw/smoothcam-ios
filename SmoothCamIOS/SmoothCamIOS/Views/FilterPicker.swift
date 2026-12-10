// FilterPicker.swift — S06: strip 8 filter generik (komponen 17).
//
// Thumbnail live mini-preview per filter: dirender dari frame preview
// terbaru (di-downscale) 1x per detik — bukan gambar statis. Perangkat Lite:
// Noir/Chrome turun ke versi sederhana, ditandai badge "Lite".
// Filter terpilih tersimpan per-mode (SettingsStore.filter(for:)).

import CoreImage
import SwiftUI

struct FilterPicker: View {
    @Binding var selected: FilterID
    var isLite: Bool = false
    /// Frame preview terbaru (downscale) — ditarik 1x/detik untuk thumbnail.
    var frameProvider: (() -> CIImage?)?
    var onSelect: ((FilterID) -> Void)?

    @State private var thumbnails: [FilterID: UIImage] = [:]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FilterID.allCases) { filter in
                    FilterThumbnail(
                        filter: filter,
                        image: thumbnails[filter],
                        isSelected: filter == selected,
                        isSimplified: isLite && filter.isHeavy
                    ) {
                        selected = filter
                        onSelect?(filter)
                    }
                }
            }
            .padding(.horizontal, .dsSpace3)
            .padding(.vertical, .dsSpace2)
        }
        .frame(height: 120)
        // PERBAIKAN 10 Des 2026 (komponen 17): haptic ringan saat ganti
        // filter (satu tick per pilihan, bukan per render thumbnail).
        .sensoryFeedback(.selection, trigger: selected)
        .onAppear(perform: renderThumbnails)
        .onReceive(
            Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
        ) { _ in
            renderThumbnails()
        }
    }

    /// Render 8 thumbnail dari frame terbaru (64x96, sekali per detik).
    /// Sinkron di main thread — thumbnail kecil (64 px), masing-masing
    /// sub-milidetik; tanpa Task.detached (CIImage bukan Sendable, Swift 6).
    private func renderThumbnails() {
        guard let source = frameProvider?() else { return }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        // Downscale sumber ke lebar 64 dulu (murah).
        let scale = 64 / source.extent.width
        let small = source.transformed(
            by: CGAffineTransform(scaleX: scale, y: scale)
        )
        var rendered: [FilterID: UIImage] = [:]
        for filter in FilterID.allCases {
            let filtered = FilterPipeline.apply(filter, to: small, lite: isLite)
            if let cgImage = context.createCGImage(filtered, from: filtered.extent) {
                rendered[filter] = UIImage(cgImage: cgImage)
            }
        }
        thumbnails = rendered
    }
}

private struct FilterThumbnail: View {
    let filter: FilterID
    let image: UIImage?
    let isSelected: Bool
    let isSimplified: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            // Belum ada frame — swatch netral (bukan gambar tiruan).
                            Rectangle()
                                .fill(Color.dsSurfaceDark)
                        }
                    }
                    .frame(width: 64, height: 96)
                    .clipShape(.rect(cornerRadius: .dsRadiusMD))
                    .overlay {
                        RoundedRectangle(cornerRadius: .dsRadiusMD)
                            .stroke(
                                isSelected ? Color.dsAccent : Color.clear,
                                lineWidth: 2
                            )
                    }
                    if isSimplified {
                        Text("Lite")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.dsWarningOnDark)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.dsGlassDark, in: .capsule)
                            .padding(4)
                    }
                }
                Text(filter.displayName)
                    .font(.dsCaption)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(
                        isSelected ? Color.dsAccentOnDark : Color.dsTextOnDark
                    )
            }
            // PERBAIKAN 10 Des 2026 (komponen 17): transisi cincin/label
            // pakai .dsSpring; ring accent 2pt sudah sesuai spek (tidak
            // diubah). Tidak ada state disabled — Natural selalu tersedia
            // sebagai baseline; Lite hanya menambah badge "Lite".
            .animation(.dsSpring, value: isSelected)
        }
        .buttonStyle(DSPressButtonStyle())
        .accessibilityLabel(
            "\(filter.displayName) filter" + (isSelected ? ", terpilih" : "")
                + (isSimplified ? ", versi sederhana Lite" : "")
        )
    }
}
