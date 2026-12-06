// DenoiseSettings.swift — Tuning noise reduction eksplisit (M3).
//
// Kriteria perbaikan v5.1 "Fixed Over Denoise": noise reduction tidak boleh
// berlebihan dan tidak boleh merusak detail.
//
// FAKTA PLATFORM (dicek 2026-12-06): AVFoundation TIDAK mengekspos mode
// noise-reduction apa pun di AVCaptureDevice — tidak ada API publik untuk
// mengatur denoise perangkat (berbeda dengan Android yang punya
// NoiseReductionMode). Jadi tuning eksplisit dilakukan di pipeline
// pemrosesan gambar, dengan CIFilter CINoiseReduction:
//
//   - noiseLevel 0,02 = nilai default Core Image — sengaja TIDAK dinaikkan:
//     ini lantai minimal filter, bukan penghalusan agresif. Menaikkan angka
//     ini adalah persis "over denoise" yang diperbaiki v5.1.
//   - sharpness 0,6 (default Core Image 0,4) — dinaikkan untuk menjaga
//     detail tepi yang biasanya ikut tergerus denoise.
//
// Diterapkan di VideoFrameProcessor (preview olahan + frame yang dibakar ke
// video pipeline), dan ke foto (CaptureEngine, setelah bokeh/filter).
// Saat pipeline video degradasi karena frame drop, denoise dilewati dulu
// (langkah degradasi 1 — lihat VideoRecordingPipeline): denoise adalah
// biaya per-frame yang paling aman dilepas tanpa mengubah gambar secara
// kasat mata.

import CoreImage
import Foundation

/// Pengaturan denoise eksplisit. Disimpan di CinematicSettings.denoise
/// (Codable, nilai default di bawah — JSON lama tanpa field ini jatuh ke
/// default lewat fallback SettingsStore, pola yang sama seperti mgcEffect M2).
struct DenoiseSettings: Codable, Equatable {
    /// True = denoise aktif (default nyala — tapi konservatif, lihat bawah).
    var enabled: Bool = true
    /// Tingkat noise reduction CINoiseReduction (0–1). 0,02 = default
    /// Core Image; sengaja tidak lebih tinggi (anti over-denoise).
    var noiseLevel: Double = 0.02
    /// Ketajaman CINoiseReduction (0–1). 0,6 > default 0,4 — jaga detail.
    var sharpness: Double = 0.6

    /// Nilai default Core Image (untuk perbandingan di log/UI).
    static let coreImageDefaultNoiseLevel: Double = 0.02
    static let coreImageDefaultSharpness: Double = 0.4
}

extension FilterPipeline {
    /// Terapkan denoise konservatif ke CIImage. Bila nonaktif atau filter
    /// tidak tersedia, kembalikan gambar apa adanya — jangan crash.
    static func applyDenoise(
        to image: CIImage, settings: DenoiseSettings
    ) -> CIImage {
        guard settings.enabled else { return image }
        guard let filter = CIFilter(name: "CINoiseReduction") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(settings.noiseLevel, forKey: "inputNoiseLevel")
        filter.setValue(settings.sharpness, forKey: "inputSharpness")
        return filter.outputImage ?? image
    }
}
