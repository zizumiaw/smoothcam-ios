// FaceTrackingContinuity.swift — Face tracking tetap aktif saat ganti lensa (M3).
//
// Should-have: "Vision tracking dipertahankan lintas device switch".
// M2 mencatat ini sebagai pekerjaan M3; di M2, BokehEngine memang satu
// instance yang sama selama hidup CaptureEngine (jadi faceRects tidak hilang
// karena objeknya tidak dibuat ulang), TAPI tidak ada yang menjamin itu:
// resetMeasurement() menghapus faceRects tanpa syarat, dan rack focus
// (focusPointOfInterest) tidak pernah diterapkan ulang ke perangkat baru
// setelah rekonfigurasi sesi. M3 menutup kedua celah itu.
//
// Logika keputusan per alur M2 (virtual Triple/DualCamera + fallback):
//
//   | alur M2 | yang terjadi di sesi | tracking |
//   |---|---|---|
//   | virtual device, ramp zoom 0.5x/1x/3x | perangkat SAMA, tanpa rekonfigurasi | utuh —
//   |  (switchToLens mulus, saat merekam)  | sama sekali; tracker tidak disentuh | tanpa jeda |
//   | tanpa virtual device, TIDAK merekam  | rekonfigurasi sesi (perangkat fisik | utuh —
//   |  (switchPhysicalDevice)              | baru); BokehEngine TIDAK dibuat   | faceRects +
//   |                                        | ulang; rack focus diterapkan ulang | rack focus
//   |                                        | ke perangkat baru (refocusAfterLensSwitch) | dipertahankan |
//   | tanpa virtual device, SAAT merekam    | ganti lensa DITOLAK M2 (hanya zoom | utuh —
//   |  (fallback zoom digital)             | digital); sesi tidak direkonfigurasi | tidak ada
//   |                                        | sama sekali | interupsi |
//   | ganti kamera depan/belakang          | ditolak saat merekam (M2); bila tidak | utuh (di luar
//   |  (switchCamera)                      | merekam: rekonfigurasi + refocus ulang | rekaman) |
//
// Struct ini murni (tanpa Vision/AVFoundation) supaya tabel di atas bisa
// dibaca dan diuji tanpa perangkat: snapshot() menyimpan state sebelum
// ganti lensa, outcome() memutuskan apa yang terjadi untuk satu alur.

import Foundation

/// Hasil keputusan kontinuitas tracking untuk satu pergantian lensa.
enum LensSwitchTrackingOutcome: Equatable {
    /// Perangkat sama (virtual device): tracker tidak disentuh sama sekali.
    case seamlessVirtualDevice
    /// Perangkat fisik baru, sesi direkonfigurasi di luar rekaman:
    /// faceRects + rack focus dipertahankan dari snapshot, fokus
    /// diterapkan ulang ke perangkat baru.
    case reconfiguredPreserved
    /// Ganti lensa ditolak saat merekam (fallback M2: zoom digital saja):
    /// sesi tidak direkonfigurasi, tracker tidak pernah terinterupsi.
    case digitalZoomOnlyWhileRecording
}

/// Snapshot tracking yang dipertahankan melintasi satu pergantian lensa.
struct FaceTrackingContinuity: Equatable {
    /// Kotak wajah terakhir (koordinat ternormalisasi 0–1, origin kiri-atas).
    var faceRects: [CGRect] = []
    /// Target rack focus terakhir (koordinat perangkat 0–1, FocusPoint).
    var rackFocusTarget: FocusPoint?
    /// Jumlah pergantian lensa yang berhasil mempertahankan tracking.
    var preservedSwitches: Int = 0
    /// Lensa terakhir yang dipertahankan (untuk label/diagnostik).
    var lastPreservedLens: LensType?

    /// Simpan snapshot dari state tracking aktif sebelum ganti lensa.
    func snapshot(
        faceRects: [CGRect], rackFocusTarget: FocusPoint?
    ) -> FaceTrackingContinuity {
        var next = self
        next.faceRects = faceRects
        next.rackFocusTarget = rackFocusTarget
        return next
    }

    /// Putuskan outcome untuk satu alur ganti lensa (tabel di header).
    /// - hasVirtualDevice: dari ZoomCapability.detect (audit S01).
    /// - isRecording: sesi sedang merekam atau tidak.
    static func outcome(
        hasVirtualDevice: Bool, isRecording: Bool
    ) -> LensSwitchTrackingOutcome {
        if hasVirtualDevice { return .seamlessVirtualDevice }
        if isRecording { return .digitalZoomOnlyWhileRecording }
        return .reconfiguredPreserved
    }

    /// Catat satu pergantian lensa yang berhasil mempertahankan tracking.
    func notingPreservedSwitch(to lens: LensType) -> FaceTrackingContinuity {
        var next = self
        next.preservedSwitches += 1
        next.lastPreservedLens = lens
        return next
    }
}
