// ZoomController.swift — S08: slider zoom + ultrawide 0.5x iOS +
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

/// Kurva zoom — tersimpan di AppPreferences.zoomCurveJSON, diatur di
/// Pengaturan > Zoom (seksi kurva zoom).
///
/// PERBAIKAN 13 Des 2026 (slider zoom + menu setting kurva, instruksi
/// xel): tipe kurva lama (linear/easeInOut/easeOut, selalu skala log,
/// tanpa UI setting) diganti tiga kurva pemetaan posisi slider → faktor
/// yang benar-benar berbeda rasa:
/// - linear: faktor sebanding posisi slider.
/// - smooth ("Halus"): pangkat 1,6 di skala log — presisi halus di
///   zoom rendah, makin cepat di zoom tinggi.
/// - exponential ("Eksponensial"): logaritmik murni — rasio zoom
///   konstan per geseran yang sama.
/// JSON lama (easeInOut/easeOut) tetap ter-decode sebagai .smooth dan
/// kunci yang hilang jatuh ke default, jadi preferensi tersimpan tidak
/// pernah gagal dibaca. Detent tap tidak lewat pemetaan ini (faktor
/// disetel persis), jadi 0.5/1/2/5x selalu mendarat tepat.
struct ZoomCurve: Codable, Equatable {
    enum CurveType: String, Codable, CaseIterable {
        case linear, smooth, exponential
    }
    var type: CurveType = .smooth
    /// Durasi ramp untuk perubahan zoom penuh (detik) — slider
    /// "Kecepatan zoom" di Pengaturan.
    var durationSeconds: Double = 0.35

    init(type: CurveType = .smooth, durationSeconds: Double = 0.35) {
        self.type = type
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case type, durationSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decodeIfPresent(String.self, forKey: .type)
        switch raw {
        case CurveType.linear.rawValue:
            type = .linear
        case CurveType.exponential.rawValue:
            type = .exponential
        default:
            // "smooth", legacy "easeInOut"/"easeOut", atau kunci hilang.
            type = .smooth
        }
        durationSeconds = try container.decodeIfPresent(
            Double.self, forKey: .durationSeconds
        ) ?? 0.35
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type.rawValue, forKey: .type)
        try container.encode(durationSeconds, forKey: .durationSeconds)
    }

    /// Laju ramp (faktor zoom per detik) untuk perubahan sebesar `distance`.
    /// Ease diwujudkan dengan laju puncak ~1,5x rata-rata; ramp
    /// AVCapture sendiri linear, kurva penuh diterapkan di pemetaan
    /// slider (mapSliderToFactor) di UI.
    func rampRate(forDistance distance: Double) -> Float {
        guard distance > 0, durationSeconds > 0 else { return 4 }
        switch type {
        case .linear:
            return Float(distance / durationSeconds)
        case .smooth, .exponential:
            return Float(distance / durationSeconds * 1.5)
        }
    }

    /// Pemetaan posisi slider (0–1) ke faktor zoom sesuai kurva.
    func mapSliderToFactor(_ t: Double, range: ClosedRange<Double>) -> Double {
        let clamped = min(max(t, 0), 1)
        let lower = range.lowerBound
        let upper = range.upperBound
        guard upper > lower else { return lower }
        switch type {
        case .linear:
            return lower + clamped * (upper - lower)
        case .smooth:
            let logLower = log(lower)
            return exp(logLower + pow(clamped, 1.6) * (log(upper) - logLower))
        case .exponential:
            let logLower = log(lower)
            return exp(logLower + clamped * (log(upper) - logLower))
        }
    }

    /// Kebalikan mapSliderToFactor: faktor → posisi slider (0–1).
    /// Dipakai posisi thumb + tick detent, jadi thumb selalu konsisten
    /// dengan kurva aktif walau faktor berubah dari luar slider
    /// (pindah lensa, ganti kamera, tap detent).
    func mapFactorToSlider(_ factor: Double, range: ClosedRange<Double>) -> Double {
        let lower = range.lowerBound
        let upper = range.upperBound
        guard upper > lower else { return 0 }
        let clamped = min(max(factor, lower), upper)
        switch type {
        case .linear:
            return (clamped - lower) / (upper - lower)
        case .smooth:
            let logLower = log(lower)
            let fraction = (log(clamped) - logLower) / (log(upper) - logLower)
            return pow(min(max(fraction, 0), 1), 1.0 / 1.6)
        case .exponential:
            let logLower = log(lower)
            return (log(clamped) - logLower) / (log(upper) - logLower)
        }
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

    /// True bila device AKTIF adalah virtual. PERBAIKAN 13 Des 2026:
    /// keputusan pindah lensa dulu bercabang pada ada-tidaknya virtual
    /// device di perangkat, padahal mode Video kini memakai kamera
    /// fisik (untuk 4K/60) — tap 0.5x di sana harus rekonfigurasi,
    /// bukan ramp yang terjepit di 1.0x.
    private(set) var activeDeviceIsVirtual = false
    /// Skala faktor UI terhadap videoZoomFactor device aktif: 0,5 pada
    /// ultrawide fisik (device 1.0x = FOV 0.5x), 1 di tempat lain.
    private(set) var uiZoomScale: Double = 1.0

    func noteActiveDevice(isVirtual: Bool, uiZoomScale: Double) {
        activeDeviceIsVirtual = isVirtual
        self.uiZoomScale = uiZoomScale
    }

    /// Sinkronkan faktor UI tanpa ramp (setelah rekonfigurasi device).
    func syncFactor(_ factor: Double) {
        self.factor = factor
    }

    /// Rentang zoom aktif untuk perangkat yang sedang dipakai.
    var range: ClosedRange<Double> {
        max(0.5, min(capability.minFactor, 1.0))...max(capability.maxFactor, 1.0)
    }

    func updateCapability(_ capability: ZoomCapability) {
        self.capability = capability
    }

    /// Atur zoom dengan ramp halus (kurva dari preferensi).
    /// Dipanggil dari slider zoom & tap detent 0.5x.
    /// Mengembalikan true bila ramp benar-benar diterapkan ke perangkat.
    @discardableResult
    func setZoomFactor(_ target: Double, on device: AVCaptureDevice?) -> Bool {
        guard let device else { return false }
        // PERBAIKAN 10 Des 2026 (0.5x tidak pindah): jepit JUGA ke rentang
        // perangkat AKTIF, bukan hanya rentang kapabilitas discovery.
        // Kamera depan min 1.0x — ramp ke 0.5x di sana dijepit perangkat
        // dan diam-diam tidak jalan, sementara `factor` lama tetap
        // dilaporkan 0.5x. Perangkat virtual (Triple/DualCamera) min-nya
        // 0.5x, jadi jalur ultrawide normal tidak terpengaruh.
        let deviceLower = Double(device.minAvailableVideoZoomFactor)
        let deviceUpper = Double(device.maxAvailableVideoZoomFactor)
        // Faktor UI dikonversi ke faktor device (ultrawide fisik:
        // UI 0.5x = device 1.0x, UI 1.0x = device 2.0x digital).
        let deviceTarget = target / uiZoomScale
        let lower = max(range.lowerBound / uiZoomScale, deviceLower)
        let upper = min(range.upperBound / uiZoomScale, deviceUpper)
        guard lower <= upper else { return false }
        let clampedDevice = min(max(deviceTarget, lower), upper)
        let clamped = clampedDevice * uiZoomScale
        let distance = abs(clamped - factor)
        let rate = curve.rampRate(forDistance: max(distance, 0.1))
        do {
            try device.lockForConfiguration()
            device.ramp(toVideoZoomFactor: CGFloat(clampedDevice), withRate: rate)
            device.unlockForConfiguration()
        } catch {
            // PERBAIKAN 10 Des 2026: JANGAN laporkan faktor baru bila kunci
            // perangkat gagal — sebelumnya `factor = clamped` tetap jalan
            // walau ramp tidak pernah diterapkan (UI mengklaim 0.5x padahal
            // lensa tidak pindah, tanpa toast).
            fallbackNote = "Gagal mengatur zoom — coba lagi."
            return false
        }
        factor = clamped
        fallbackNote = nil
        return true
    }

    /// Pindah ke lensa target. Mengembalikan true bila pindah bisa dilakukan
    /// tanpa memutus rekaman (virtual device), false bila butuh rekonfigurasi
    /// (hanya aman saat tidak merekam) atau hanya zoom digital.
    ///
    /// - `device`: perangkat aktif saat ini.
    /// - `isRecording`: bila true, JANGAN rekonfigurasi sesi.
    /// - `switchPhysicalDevice`: closure yang dipakai CaptureEngine untuk
    ///   mengganti perangkat fisik (hanya dipanggil bila tidak merekam).
    ///   Mengembalikan true bila rekonfigurasi berhasil — dipakai untuk
    ///   menyinkronkan `factor` (perangkat ultrawide fisik punya
    ///   videoZoomFactor 1.0x untuk FOV 0.5x).
    func switchToLens(
        _ lens: LensType,
        on device: AVCaptureDevice?,
        isRecording: Bool,
        switchPhysicalDevice: ((LensType) -> Bool)? = nil
    ) -> Bool {
        guard let device else { return false }
        switch lens {
        case .ultrawide:
            // Virtual device: ramp ke 0.5x = pindah lensa mulus.
            if activeDeviceIsVirtual {
                // PERBAIKAN 10 Des 2026 (0.5x tidak pindah): verifikasi
                // ramp BENAR-BENAR sampai 0.5x. setZoomFactor bisa menjepit
                // target ke 1.0x (rentang perangkat aktif) atau gagal kunci
                // — dua-duanya dulu dilaporkan sukses diam-diam.
                guard setZoomFactor(0.5, on: device),
                      abs(factor - 0.5) < 0.01 else {
                    if fallbackNote == nil {
                        fallbackNote = "Lensa ultrawide tidak tersedia di kamera ini."
                    }
                    return false
                }
                return true
            }
            if isRecording {
                // Kamera fisik tidak bisa ganti lensa di tengah rekaman.
                fallbackNote = "0.5x tidak bisa saat merekam di kamera fisik — hentikan rekaman dulu."
                return false
            }
            // PERBAIKAN 10 Des 2026: propagasikan hasil closure — bila
            // rekonfigurasi gagal (mis. lensa tidak ketemu di profile),
            // jangan klaim sukses dan jangan sinkronkan faktor.
            let switched = switchPhysicalDevice?(.ultrawide) ?? false
            if switched {
                // Faktor UI 0.5x (perangkat fisik ultrawide: videoZoomFactor
                // 1.0x = FOV 0.5x — laporkan dalam skala UI, bukan perangkat).
                factor = 0.5
                fallbackNote = nil
            }
            return switched
        case .wide:
            if activeDeviceIsVirtual {
                setZoomFactor(1.0, on: device)
                return true
            }
            if isRecording {
                if uiZoomScale < 1 {
                    fallbackNote = "Kembali ke 1x tidak bisa saat merekam di kamera fisik — hentikan rekaman dulu."
                    return false
                }
                setZoomFactor(1.0, on: device)
                return true
            }
            if uiZoomScale >= 1 {
                setZoomFactor(1.0, on: device)
                return true
            }
            let switched = switchPhysicalDevice?(.wide) ?? false
            if switched {
                factor = 1.0
                fallbackNote = nil
            }
            return switched
        case .tele:
            if activeDeviceIsVirtual {
                // Ambang tele virtual device biasanya ~2x–3x; ramp ke 3x.
                setZoomFactor(min(3.0, range.upperBound), on: device)
                return true
            }
            if isRecording {
                fallbackNote = "Lensa tele tidak tersedia — zoom digital"
                setZoomFactor(min(3.0, range.upperBound), on: device)
                return false
            }
            let switched = switchPhysicalDevice?(.tele) ?? false
            if switched {
                factor = min(3.0, range.upperBound)
                fallbackNote = nil
            }
            return switched
        case .front:
            // Ganti depan/belakang bukan lewat zoom — ditangani switchCamera.
            return false
        }
    }
}
