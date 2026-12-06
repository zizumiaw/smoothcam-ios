// HistogramEngine.swift — S09: histogram cahaya live dari CMSampleBuffer.
//
// Dihitung dari frame video via CIAreaHistogram (Core Image) — jauh lebih
// murah daripada membaca piksel mentah. Hasil: 64 bin luminansi + penilaian
// eksposur (terlalu gelap / seimbang / terlalu terang) + flag clipping
// bayangan & highlight (komponen 10). Di-throttle pemanggil ke ~10 Hz.

import CoreImage
import CoreVideo
import Foundation

/// Hasil histogram satu frame.
struct HistogramResult {
    /// 64 bin luminansi, ternormalisasi 0–1 (jumlah bin = 1).
    var bins: [Float] = Array(repeating: 0, count: 64)
    /// Fraksi piksel di 3 bin tergelap (clipping bayangan).
    var shadowClip: Float = 0
    /// Fraksi piksel di 3 bin terang (clipping highlight).
    var highlightClip: Float = 0

    enum Exposure: String {
        case under = "Terlalu gelap"
        case balanced = "Pencahayaan seimbang"
        case over = "Terlalu terang"
    }

    var exposure: Exposure {
        if shadowClip > 0.25 { return .under }
        if highlightClip > 0.25 { return .over }
        return .balanced
    }
}

enum HistogramEngine {
    static let binCount = 64

    nonisolated(unsafe) private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Hitung histogram luminansi dari pixel buffer.
    /// Mengembalikan nil bila frame tidak bisa dibaca (bukan error fatal).
    static func compute(from pixelBuffer: CVPixelBuffer) -> HistogramResult? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        // Ke mono dulu supaya histogram = luminansi, bukan per-channel.
        guard let mono = CIFilter(name: "CIPhotoEffectMono") else { return nil }
        mono.setValue(image, forKey: kCIInputImageKey)
        guard let monoImage = mono.outputImage else { return nil }

        guard let histogramFilter = CIFilter(name: "CIAreaHistogram") else { return nil }
        histogramFilter.setValue(monoImage, forKey: kCIInputImageKey)
        histogramFilter.setValue(CIVector(cgRect: monoImage.extent), forKey: "inputExtent")
        histogramFilter.setValue(1.0, forKey: "inputScale")
        histogramFilter.setValue(binCount, forKey: "inputCount")
        guard let histogramImage = histogramFilter.outputImage else { return nil }

        // CIAreaHistogram menghasilkan gambar 64x1 — baca pikselnya.
        var bitmap = [UInt8](repeating: 0, count: binCount * 4)
        ciContext.render(
            histogramImage,
            toBitmap: &bitmap,
            rowBytes: binCount * 4,
            bounds: CGRect(x: 0, y: 0, width: binCount, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )
        var bins = [Float](repeating: 0, count: binCount)
        var total: Float = 0
        for i in 0..<binCount {
            // Kanal merah membawa hitungan (gambar histogram grayscale).
            let value = Float(bitmap[i * 4])
            bins[i] = value
            total += value
        }
        guard total > 0 else { return HistogramResult() }
        bins = bins.map { $0 / total }
        let shadowClip = bins[0..<3].reduce(0, +)
        let highlightClip = bins[(binCount - 3)..<binCount].reduce(0, +)
        return HistogramResult(bins: bins, shadowClip: shadowClip, highlightClip: highlightClip)
    }
}
