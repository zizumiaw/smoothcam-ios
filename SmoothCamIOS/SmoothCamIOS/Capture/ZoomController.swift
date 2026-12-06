// ZoomController.swift — S08: roda zoom + ultrawide 0.5x iOS +
// pindah lensa mulus saat merekam (F05).
//
// PERBEDAAN JUJUR (disetujui xel): ultrawide iOS adalah 0.5x, bukan 0.6x
// Android — focal length fisik tidak bisa diubah. Fungsi sama (lensa
// terlebar + pindah mulus saat merekam), angka berbeda.
//
// Cara kerja iOS: bila perangkat punya virtual device Triple/DualCamera,
// zoom factor ramp melewati ambang lensa secara otomatis memindahkan lensa
// TANPA memutus rekaman — itu jalur "mulus". Bila tidak ada virtual device
// (hasil audit S01), fallback: saat TIDAK merekam, ganti perangkat fisik
// via rekonfigurasi sesi; saat merekam, hanya zoom digital halus dalam
// rentang perangkat aktif (tidak memutus rekaman, tapi tidak pindah lensa).

import AVFoundation
import Foundation

/// Kurva ramp zoom kustom — tersimpan di AppPreferences.zoomCurveJSON
/// (should-have "Kurva zoom kustom", dibangun di M2 karena dipakai roda zoom).
struct ZoomCurve: Codable {
    enum CurveType: String, Codable {
        case linear, easeInOut, easeOut
    }
    var type: CurveType = .easeInOut
    /// Durasi ramp untuk perubahan zoom penuh (detik).
    var durationSeconds: Double = 0.35

    /// Laju ramp (faktor zoom per detik) untuk perubahan sebesar `distance`.
    /// Ease diwujudkan dengan laju awal yang lebih lambat — di sini
    /// disederhanakan: laju rata-rata = distance / durasi; ramp AVCapture
    /// sendiri sudah halus (linear), dan kurva penuh diterapkan di roda
    /// zoom (pemetaan sudut → faktor) di UI.
    func rampRate(forDistance distance: Double) -> Float {
        guard distance > 0, durationSeconds > 0 else { return 4 }
        switch type {
        case .linear:
            return Float(distance / durationSeconds)
        case .easeInOut, .easeOut:
            // Ease: laju puncak ~1,5x rata-rata, awal/akhir lebih lambat.
            return Float(distance / durationSeconds * 1.5)
        }
    }

    /// Pemetaan nilai drag roda (0–1) ke faktor zoom — kurva diterapkan di sini.
    func mapDragToFactor(_ t: Double, range: ClosedRange<Double>) -> Double {
        let eased: Double
        switch type {
        case .linear:
            eased = t
        case .easeInOut:
            eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        case .easeOut:
            eased = 1 - pow(1 - t, 3)
        }
        // Skala logaritmik: zoom terasa merata dari 0.5x ke maks.
        let logMin = log(range.lowerBound)
        let logMax = log(range.upperBound)
        return exp(logMin + eased * (logMax - logMin))
    }
}

/// Hasil deteksi kemampuan zoom/lensa dari audit S01.
struct ZoomCapability {
    /// True bila virtual Triple/DualCamera tersedia → pindah lensa mulus.
    var hasVirtualDevice: Bool = false
    var virtualDeviceType: AVCaptureDevice.DeviceType?
    /// Faktor zoom minimum absolut (0.5 bila ultrawide/virtual ada).
    var minFactor: Double = 1.0
    /// Faktor zoom maksimum (digital) perangkat.
    var maxFactor: Double = 1.0
    /// Lensa yang tersedia (dari hasil audit S01).
    var availableLenses: [LensType] = []

    static func detect(from devices: [AVCaptureDevice]) -> ZoomCapability {
        var capability = ZoomCapability()
        for device in devices {
            switch device.deviceType {
            case .builtInTripleCamera, .builtInDualCamera, .builtInDualWideCamera:
                capability.hasVirtualDevice = true
                capability.virtualDeviceType = device.deviceType
            default:
                break
            }
            switch device.deviceType {
            case .builtInUltraWideCamera:
                capability.minFactor = 0.5
                if !capability.availableLenses.contains(.ultrawide) {
                    capability.availableLenses.append(.ultrawide)
                }
            case .builtInTelephotoCamera:
                if !capability.availableLenses.contains(.tele) {
                    capability.availableLenses.append(.tele)
                }
            case .builtInTrueDepthCamera:
                if !capability.availableLenses.contains(.front) {
                    capability.availableLenses.append(.front)
                }
            default:
                if !capability.availableLenses.contains(.wide) {
                    capability.availableLenses.append(.wide)
                }
            }
            capability.maxFactor = max(
                capability.maxFactor,
                Double(device.maxAvailableVideoZoomFactor)
            )
        }
        if capability.hasVirtualDevice {
            // Virtual device mencakup ultrawide 0.5x.
            capability.minFactor = 0.5
        }
        return capability
    }
}

/// Pengendali zoom + pindah lensa. Dipakai CaptureEngine.
final class ZoomController {
    @Published private(set) var factor: Double = 1.0
    @Published private(set) var capability = ZoomCapability()
    /// Pesan fallback saat pindah lensa tidak bisa mulus (ditampilkan di UI).
    @Published private(set) var fallbackNote: String?

    var curve = ZoomCurve()

    /// Rentang zoom aktif untuk perangkat yang sedang dipakai.
    var range: ClosedRange<Double> {
        max(0.5, min(capability.minFactor, 1.0))...max(capability.maxFactor, 1.0)
    }

    func updateCapability(_ capability: ZoomCapability) {
        self.capability = capability
    }

    /// Atur zoom dengan ramp halus (kurva dari preferensi).
    /// Dipanggil dari roda zoom & tap 0.5x.
    func setZoomFactor(_ target: Double, on device: AVCaptureDevice?) {
        guard let device else { return }
        let clamped = min(max(target, range.lowerBound), range.upperBound)
        let distance = abs(clamped - factor)
        let rate = curve.rampRate(forDistance: max(distance, 0.1))
        do {
            try device.lockForConfiguration()
            device.ramp(toVideoZoomFactor: CGFloat(clamped), withRate: rate)
            device.unlockForConfiguration()
        } catch {
            // Gagal kunci perangkat (mis. sedang rekonfigurasi) — abaikan,
            // faktor tetap dilaporkan apa adanya.
        }
        factor = clamped
        fallbackNote = nil
    }

    /// Pindah ke lensa target. Mengembalikan true bila pindah bisa dilakukan
    /// tanpa memutus rekaman (virtual device), false bila butuh rekonfigurasi
    /// (hanya aman saat tidak merekam) atau hanya zoom digital.
    ///
    /// - `device`: perangkat aktif saat ini.
    /// - `isRecording`: bila true, JANGAN rekonfigurasi sesi.
    /// - `switchPhysicalDevice`: closure yang dipakai CaptureEngine untuk
    ///   mengganti perangkat fisik (hanya dipanggil bila tidak merekam).
    func switchToLens(
        _ lens: LensType,
        on device: AVCaptureDevice?,
        isRecording: Bool,
        switchPhysicalDevice: ((LensType) -> Void)? = nil
    ) -> Bool {
        guard let device else { return false }
        switch lens {
        case .ultrawide:
            // Virtual device: ramp ke 0.5x = pindah lensa mulus.
            if capability.hasVirtualDevice {
                setZoomFactor(0.5, on: device)
                return true
            }
            if isRecording {
                // Fallback jujur: zoom digital ke batas bawah perangkat aktif.
                fallbackNote = "Ultrawide tidak tersedia — zoom digital ke "
                    + "\(String(format: "%.1f", device.minAvailableVideoZoomFactor))x"
                setZoomFactor(Double(device.minAvailableVideoZoomFactor), on: device)
                return false
            }
            switchPhysicalDevice?(.ultrawide)
            return true
        case .wide:
            if capability.hasVirtualDevice {
                setZoomFactor(1.0, on: device)
                return true
            }
            if isRecording {
                setZoomFactor(1.0, on: device)
                return true
            }
            switchPhysicalDevice?(.wide)
            return true
        case .tele:
            if capability.hasVirtualDevice {
                // Ambang tele virtual device biasanya ~2x–3x; ramp ke 3x.
                setZoomFactor(min(3.0, range.upperBound), on: device)
                return true
            }
            if isRecording {
                fallbackNote = "Lensa tele tidak tersedia — zoom digital"
                setZoomFactor(min(3.0, range.upperBound), on: device)
                return false
            }
            switchPhysicalDevice?(.tele)
            return true
        case .front:
            // Ganti depan/belakang bukan lewat zoom — ditangani switchCamera.
            return false
        }
    }
}
