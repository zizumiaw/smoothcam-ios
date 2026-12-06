// FilterPipeline.swift — Mode Filter (S06): 8 filter generik clean-room.
//
// Nama & jumlah diputuskan di arsitektur (situs asli tidak merinci):
// Natural, Vivid, Warm, Cool, Mono, Fade, Noir, Chrome — semua real-time
// via CIFilter / Metal (CIColorKernel). Di perangkat Lite, filter berat
// (Noir/Chrome) turun ke versi sederhana (saturasi/kontras saja).
//
// Efek MGC 3-Strip Rolling-Shutter: shader gaya visual yang dibuat ulang
// clean-room (bukan salinan aset/kode) — gambar dibagi 3 strip horizontal,
// tiap strip digeser horizontal mengikuti waktu (efek rolling-shutter).
// Implementasi: CIColorKernel dari source Metal yang ditulis di sini
// (bukan file .metal terpisah — supaya tidak butuh konfigurasi build
// tambahan; efeknya sama dan bisa dipakai foto + video).

import CoreImage
import Foundation
import UIKit

/// 8 filter mode Filter (S06). Raw value disimpan per-mode di
/// AppPreferences.filterPerModeJSON ([CameraMode.rawValue: FilterID.rawValue]).
enum FilterID: String, Codable, CaseIterable, Identifiable {
    case natural, vivid, warm, cool, mono, fade, noir, chrome

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .natural: return "Natural"
        case .vivid: return "Vivid"
        case .warm: return "Warm"
        case .cool: return "Cool"
        case .mono: return "Mono"
        case .fade: return "Fade"
        case .noir: return "Noir"
        case .chrome: return "Chrome"
        }
    }

    /// Filter berat yang disederhanakan di perangkat Lite (komponen 17).
    var isHeavy: Bool {
        switch self {
        case .noir, .chrome: return true
        default: return false
        }
    }
}

enum FilterPipeline {
    /// Terapkan filter ke CIImage. `lite = true` menyederhanakan Noir/Chrome.
    static func apply(_ filter: FilterID, to image: CIImage, lite: Bool = false) -> CIImage {
        switch filter {
        case .natural:
            return image
        case .vivid:
            return colorControls(image, saturation: 1.35, contrast: 1.10, brightness: 0)
        case .warm:
            return temperatureAndTint(image, targetKelvin: 7300)
        case .cool:
            return temperatureAndTint(image, targetKelvin: 5700)
        case .mono:
            return photoEffect(image, name: "CIPhotoEffectMono")
        case .fade:
            return photoEffect(image, name: "CIPhotoEffectFade")
        case .noir:
            if lite {
                // Versi sederhana Lite: mono + kontras (tanpa grain Noir).
                return colorControls(
                    photoEffect(image, name: "CIPhotoEffectMono"),
                    saturation: 0, contrast: 1.20, brightness: 0
                )
            }
            return photoEffect(image, name: "CIPhotoEffectNoir")
        case .chrome:
            if lite {
                return colorControls(image, saturation: 1.20, contrast: 1.05, brightness: 0)
            }
            return photoEffect(image, name: "CIPhotoEffectChrome")
        }
    }

    /// Terapkan filter ke UIImage (dipakai saat menyimpan foto — filter
    /// dibakar ke hasil jepretan mode Filter/Pro).
    static func apply(_ filter: FilterID, to image: UIImage, lite: Bool = false) -> UIImage {
        guard filter != .natural,
              let cgImage = image.cgImage else { return image }
        let ciImage = CIImage(cgImage: cgImage)
        let filtered = apply(filter, to: ciImage, lite: lite)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let output = context.createCGImage(filtered, from: filtered.extent) else {
            return image
        }
        return UIImage(cgImage: output, scale: image.scale, orientation: image.imageOrientation)
    }

    // MARK: - Primitif CIFilter

    private static func colorControls(
        _ image: CIImage, saturation: CGFloat, contrast: CGFloat, brightness: CGFloat
    ) -> CIImage {
        guard let filter = CIFilter(name: "CIColorControls") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(saturation, forKey: kCIInputSaturationKey)
        filter.setValue(contrast, forKey: kCIInputContrastKey)
        filter.setValue(brightness, forKey: kCIInputBrightnessKey)
        return filter.outputImage ?? image
    }

    private static func temperatureAndTint(_ image: CIImage, targetKelvin: CGFloat) -> CIImage {
        guard let filter = CIFilter(name: "CITemperatureAndTint") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(
            CIVector(x: 6500, y: 0),
            forKey: "inputNeutral"
        )
        filter.setValue(
            CIVector(x: targetKelvin, y: 0),
            forKey: "inputTargetNeutral"
        )
        return filter.outputImage ?? image
    }

    private static func photoEffect(_ image: CIImage, name: String) -> CIImage {
        guard let filter = CIFilter(name: name) else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        return filter.outputImage ?? image
    }

    // MARK: - MGC 3-Strip Rolling-Shutter (S04, efek gaya clean-room)

    /// Kernel Metal (Core Image) — tiap strip horizontal (sepertiga tinggi
    /// gambar) digeser horizontal dengan fase berbeda mengikuti waktu,
    /// meniru distorsi rolling-shutter. `time` dalam detik.
    nonisolated(unsafe) private static let mgcKernel: CIColorKernel? = {
        let source = """
        kernel vec4 mgc3Strip(__sample image, float time, float extentHeight) {
            vec2 coord = samplerCoord(image);
            float strip = floor(coord.y / (extentHeight / 3.0));
            float phase = time * 2.0 + strip * 2.0944;
            float shift = sin(phase) * 14.0;
            vec2 warped = vec2(coord.x + shift, coord.y);
            return sample(image, warped);
        }
        """
        return CIColorKernel(source: source)
    }()

    /// Terapkan efek MGC ke CIImage. Bila kernel gagal dikompilasi
    /// (seharusnya tidak), kembalikan gambar apa adanya — jangan crash.
    static func applyMGC(to image: CIImage, time: Double) -> CIImage {
        guard let kernel = mgcKernel else { return image }
        let height = Float(image.extent.height)
        return kernel.apply(
            extent: image.extent,
            arguments: [image, Float(time), height]
        ) ?? image
    }
}
