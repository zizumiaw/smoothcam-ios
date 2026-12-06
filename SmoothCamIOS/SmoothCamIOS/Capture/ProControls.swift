// ProControls.swift — Mode Pro (S05): 5 kontrol manual, dijepit ke batas
// sensor format aktif (arsitektur § "Mode Pro — 5 kontrol manual").
//
// Batas dibaca dari AVCaptureDevice.activeFormat saat mode Pro aktif —
// BUKAN dari asumsi model perangkat. Nilai yang diminta di luar batas
// dijepit, dan pemanggil diberitahu field mana yang dijepit (UI menampilkan
// peringatan singkat + haptic, komponen 16).

import AVFoundation
import Foundation

/// Batas sensor format aktif — satu-satunya sumber kebenaran untuk Pro.
struct ProLimits {
    var minISO: Float
    var maxISO: Float
    /// Durasi eksposur terpendek (1/8000 dtk) & terpanjang (1 dtk) —
    /// dijepit lagi ke min/max format aktif.
    var minExposureDuration: CMTime
    var maxExposureDuration: CMTime
    var minWhiteBalanceKelvin: Double = 2000
    var maxWhiteBalanceKelvin: Double = 8000
    var minExposureBias: Float = -3
    var maxExposureBias: Float = 3

    /// Rentang shutter yang ditampilkan di UI: 1/8000 dtk – 1 dtk.
    static let uiMinShutterSeconds: Double = 1.0 / 8000
    static let uiMaxShutterSeconds: Double = 1.0

    static func from(device: AVCaptureDevice) -> ProLimits {
        let format = device.activeFormat
        return ProLimits(
            minISO: format.minISO,
            maxISO: format.maxISO,
            minExposureDuration: format.minExposureDuration,
            maxExposureDuration: format.maxExposureDuration
        )
    }
}

/// Hasil penerapan ProSettings: nilai yang benar-benar diterapkan + field
/// yang dijepit (supaya UI bisa memberi tahu pengguna).
struct ProApplyResult {
    var applied: ProSettings
    /// Nama field yang dijepit, mis. ["iso", "shutter"].
    var clampedFields: [String] = []
}

enum ProControls {
    /// Jepit ProSettings ke batas sensor. Tidak menyentuh perangkat —
    /// murni fungsi, jadi bisa diuji tanpa kamera.
    static func clamp(_ settings: ProSettings, to limits: ProLimits) -> ProApplyResult {
        var applied = ProSettings()
        var clamped: [String] = []

        if let iso = settings.iso {
            let value = min(max(iso, limits.minISO), limits.maxISO)
            applied.iso = value
            if value != iso { clamped.append("iso") }
        }
        if let seconds = settings.exposureDurationSeconds {
            let minSeconds = max(
                CMTimeGetSeconds(limits.minExposureDuration),
                ProLimits.uiMinShutterSeconds
            )
            let maxSeconds = min(
                CMTimeGetSeconds(limits.maxExposureDuration),
                ProLimits.uiMaxShutterSeconds
            )
            let value = min(max(seconds, minSeconds), maxSeconds)
            applied.exposureDurationSeconds = value
            if value != seconds { clamped.append("shutter") }
        }
        if let lensPosition = settings.lensPosition {
            let value = min(max(lensPosition, 0), 1)
            applied.lensPosition = value
            if value != lensPosition { clamped.append("fokus") }
        }
        if let kelvin = settings.whiteBalanceKelvin {
            let value = min(
                max(kelvin, limits.minWhiteBalanceKelvin),
                limits.maxWhiteBalanceKelvin
            )
            applied.whiteBalanceKelvin = value
            if value != kelvin { clamped.append("white balance") }
        }
        if let bias = settings.exposureTargetBias {
            let value = min(
                max(bias, limits.minExposureBias),
                limits.maxExposureBias
            )
            applied.exposureTargetBias = value
            if value != bias { clamped.append("EV") }
        }
        return ProApplyResult(applied: applied, clampedFields: clamped)
    }

    /// Terapkan ProSettings yang SUDAH dijepit ke perangkat.
    /// ISO + shutter diterapkan bersama via setExposureModeCustom (satu
    /// kunci konfigurasi; bila salah satu nil, nilai aktif dipertahankan).
    /// Fokus, white balance, dan EV diterapkan terpisah.
    static func apply(_ settings: ProSettings, to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        if settings.iso != nil || settings.exposureDurationSeconds != nil {
            let duration = settings.exposureDurationSeconds.map {
                CMTime(seconds: $0, preferredTimescale: 1_000_000)
            } ?? device.exposureDuration
            let iso = settings.iso ?? device.iso
            device.setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
        }
        if let lensPosition = settings.lensPosition {
            device.setFocusModeLocked(lensPosition: lensPosition, completionHandler: nil)
        }
        if let kelvin = settings.whiteBalanceKelvin {
            let temperatureAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                temperature: Float(kelvin), tint: 0
            )
            let gains = device.deviceWhiteBalanceGains(for: temperatureAndTint)
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
        if let bias = settings.exposureTargetBias {
            device.setExposureTargetBias(bias, completionHandler: nil)
        }
    }

    /// Kembalikan semua kontrol manual ke otomatis (dipakai tombol "Otomatis"
    /// di ProPanel + saat keluar dari mode Pro).
    static func resetToAuto(device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        device.setExposureTargetBias(0, completionHandler: nil)
    }

    /// Format shutter untuk label UI: "1/250" atau "1,0 dtk".
    static func shutterLabel(seconds: Double) -> String {
        if seconds >= 1 {
            return String(format: "%.1f dtk", seconds)
        }
        let denominator = Int((1.0 / seconds).rounded())
        return "1/\(denominator)"
    }
}
