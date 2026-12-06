// PermissionsService.swift — Izin kamera / mikrofon / Photos (S02).
//
// Keputusan architect: tiap izin bisa ditolak — termasuk "Limited Photos".
// State permission-denied TIDAK dideskripsikan situs asli, jadi dirancang
// di sini: layar penjelasan + tombol buka Settings; kamera tidak pernah
// crash karena izin kosong. Request memakai completion-handler API yang
// dibungkus continuation (bukan varian async) supaya tidak bergantung
// pada versi SDK tempat varian async itu ditambahkan.
//
// CATATAN M4 — Motion (gerak/giroskop): iOS TIDAK punya prompt izin
// motion (tidak ada CMAuthorizationStatus — Core Motion tidak meminta
// persetujuan pengguna). Yang ada hanya ketersediaan hardware:
// CMMotionManager.isGyroAvailable. Bila perangkat tanpa giroskop, mode
// Soft EIS / Horizon Lock dinonaktifkan dengan alasan di StabilizationPanel
// (M2) dan AuditView menandainya — bukan layar denied. Jadi keempat
// "izin" tertutup: kamera (layar denied), mikrofon (chip + tetap rekam
// tanpa suara), Foto (banner + Buka Pengaturan, M4), motion (hardware
// gate, tanpa prompt sistem).

import AVFoundation
import Observation
import Photos
import UIKit

@Observable
final class PermissionsService {
    var camera: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    var microphone: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    var photos: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)

    var cameraGranted: Bool { camera == .authorized }
    var microphoneGranted: Bool { microphone == .authorized }
    /// add-only cukup untuk M1 (menyimpan hasil). "Limited" dihitung cukup.
    var photosGranted: Bool { photos == .authorized || photos == .limited }
    var allGranted: Bool { cameraGranted && microphoneGranted && photosGranted }
    var cameraDenied: Bool { camera == .denied || camera == .restricted }
    var microphoneDenied: Bool { microphone == .denied || microphone == .restricted }
    /// Foto ditolak/dibatasi — hasil tidak bisa disimpan ke Photos
    /// (viewfinder tetap jalan; banner + Buka Pengaturan di CameraView, M4).
    var photosDenied: Bool { photos == .denied || photos == .restricted }

    func refresh() {
        camera = AVCaptureDevice.authorizationStatus(for: .video)
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    }

    /// Meminta kamera + mikrofon + Photos (add-only), berurutan.
    /// Hanya yang statusnya masih .notDetermined yang diminta.
    func requestAll() async {
        if camera == .notDetermined {
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    continuation.resume(returning: granted)
                }
            }
            camera = granted ? .authorized : .denied
        }
        if microphone == .notDetermined {
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
            microphone = granted ? .authorized : .denied
        }
        if photos == .notDetermined {
            photos = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    continuation.resume(returning: status)
                }
            }
        }
        refresh()
    }

    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        Task { @MainActor in
            UIApplication.shared.open(url)
        }
    }
}
