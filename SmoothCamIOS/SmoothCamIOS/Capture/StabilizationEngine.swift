// StabilizationEngine.swift — S07: Hardware OIS/EIS + Soft EIS gyro +
// Horizon Lock ±45° & 360° (F03).
//
// PERBAIKAN 13 Des 2026 (Horizon Lock tidak bekerja, malah horizontal):
// versi lama mengekstrak Euler roll sumbu-X dari quaternion relatif
// terhadap pose kalibrasi. Itu sumbu anggukan maju-mundur, bukan
// kemiringan horizon, dan referensinya pose saat mode dipilih — bukan
// gravitasi. Sekarang sudut dihitung absolut dari vektor gravitasi
// Core Motion:
//
//   θ = atan2(gx, −gy)   (derajat)
//
// θ positif = puncak HP condong ke kanan (miring searah jarum jam).
// Koreksi visual = +θ (putar konten searah jarum jam sebesar θ):
// Horizon45 menjepitnya ke ±45°, Horizon360 memakai θ apa adanya,
// Soft EIS memakai θ, Hardware 0. Pemakai mengonversi tanda per jalur
// (UIKit +, CIImage −, kamera depan tercermin dibalik).
//
// Tuning iOS (fresh, bukan salinan Android): deviceMotion 100 Hz,
// low-pass alpha 0,25 pada vektor gravitasi (bukan sudut, supaya tidak
// lompat di wrap ±180°), deadband level 0,5°, gate publikasi 0,1°
// (v7 — jangan dilonggarkan, gyro 100 Hz pernah melumpuhkan tap).

import AVFoundation
import CoreMotion
import Foundation

/// Mesin stabilisasi berbasis Core Motion. Dipakai CaptureEngine (koreksi
/// yang dibakar ke pipeline rekaman) dan CameraView (leveler/preview).
@MainActor
final class StabilizationEngine: ObservableObject {
    // MARK: - Tuning iOS (fresh — lihat header)

    /// Sample rate deviceMotion: 100 Hz.
    static let motionUpdateInterval: TimeInterval = 0.01
    /// Faktor low-pass vektor gravitasi (0–1).
    static let lowPassAlpha: Double = 0.25
    /// Deadband level: |θ| di bawah ini dianggap 0°.
    static let levelDeadbandDegrees: Double = 0.5

    // MARK: - State (dibaca UI + CaptureEngine)

    @Published private(set) var mode: StabilizationMode = .hardware
    /// Kemiringan horizon absolut θ (derajat; positif = puncak HP ke kanan).
    @Published private(set) var rollDegrees: Double = 0
    /// Anggukan maju-mundur (derajat) — hanya label leveler.
    @Published private(set) var pitchDegrees: Double = 0
    /// True bila |θ| di dalam deadband level.
    @Published private(set) var isLevel: Bool = true
    /// Koreksi visual yang harus diterapkan agar horizon level (derajat
    /// positif = putar konten searah jarum jam). Sudah dijepit per mode;
    /// Hardware selalu 0.
    @Published private(set) var horizonRotationDegrees: Double = 0
    /// True sejak sampel gravitasi pertama (tidak ada kalibrasi referensi).
    @Published private(set) var isCalibrated: Bool = false
    /// True bila perangkat tidak punya sensor gerak.
    @Published private(set) var unavailableReason: String?

    /// Dipanggil (di MainActor) setiap kali horizonRotationDegrees berubah
    /// ≥0,1° — CaptureEngine meneruskannya ke pipeline rekaman.
    var rotationHandler: ((Double) -> Void)?

    // MARK: - Private

    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private var filteredGravityX: Double?
    private var filteredGravityY: Double = 0
    private var filteredGravityZ: Double = 0
    private var lastPublishedRotation: Double = 0

    var isGyroAvailable: Bool { motionManager.isDeviceMotionAvailable }

    // MARK: - Mode

    func setMode(_ newMode: StabilizationMode) {
        mode = newMode
        // Tidak ada kalibrasi ulang: θ absolut terhadap gravitasi.
        // Paksa publikasi ulang supaya ganti mode langsung berlaku walau
        // sudut koreksinya kebetulan sama dengan sebelumnya.
        lastPublishedRotation = .nan
        publishRotation(currentCorrection())
        // Motion jalan terus selama viewfinder aktif (leveler butuh
        // sudut di semua mode) — lifecycle-nya di CaptureEngine.
    }

    /// Cek apakah mode stabilisasi tertentu didukung format aktif perangkat.
    private func isVideoStabilizationModeSupported(
        _ mode: AVCaptureVideoStabilizationMode,
        for connection: AVCaptureConnection
    ) -> Bool {
        if let deviceInput = connection.inputPorts.first?.input as? AVCaptureDeviceInput {
            return deviceInput.device.activeFormat.isVideoStabilizationModeSupported(mode)
        }
        // PERBAIKAN 10 Des 2026: koneksi tanpa input port — jangan panggil
        // isVideoStabilizationSupported (getter AVCaptureConnection
        // berisiko melempar NSException pada koneksi tanpa port).
        guard !connection.inputPorts.isEmpty else { return false }
        return connection.isVideoStabilizationSupported
    }

    /// Mode stabilisasi AVFoundation yang harus dipakai koneksi rekaman:
    /// Hardware → cinematic/standard; Soft EIS/Horizon → standard di
    /// bawah koreksi gyro sendiri.
    func avStabilizationMode(
        for connection: AVCaptureConnection
    ) -> AVCaptureVideoStabilizationMode {
        switch mode {
        case .hardware:
            if isVideoStabilizationModeSupported(.cinematic, for: connection) {
                return .cinematic
            }
            return .standard
        case .softEIS, .horizon45, .horizon360:
            if isVideoStabilizationModeSupported(.standard, for: connection) {
                return .standard
            }
            return .off
        }
    }

    // MARK: - Motion

    func startMotion() {
        guard motionManager.isDeviceMotionAvailable else {
            unavailableReason = "Sensor gerak tidak tersedia di perangkat ini."
            return
        }
        guard !motionManager.isDeviceMotionActive else { return }
        unavailableReason = nil
        motionManager.deviceMotionUpdateInterval = Self.motionUpdateInterval
        motionQueue.name = "com.xel.liquidcam.motion"
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            // Ekstrak komponen gravitasi (Double, Sendable) SEBELUM hop ke
            // MainActor — CMDeviceMotion sendiri bukan Sendable.
            let gravity = motion.gravity
            let gx = gravity.x
            let gy = gravity.y
            let gz = gravity.z
            Task { @MainActor in
                self.handleMotion(gravityX: gx, gravityY: gy, gravityZ: gz)
            }
        }
    }

    func stopMotion() {
        motionManager.stopDeviceMotionUpdates()
        isCalibrated = false
        filteredGravityX = nil
    }

    private func handleMotion(gravityX: Double, gravityY: Double, gravityZ: Double) {
        // Low-pass pada vektor, diinisialisasi dari sampel pertama.
        if let filteredX = filteredGravityX {
            let alpha = Self.lowPassAlpha
            filteredGravityX = alpha * gravityX + (1 - alpha) * filteredX
            filteredGravityY = alpha * gravityY + (1 - alpha) * filteredGravityY
            filteredGravityZ = alpha * gravityZ + (1 - alpha) * filteredGravityZ
        } else {
            filteredGravityX = gravityX
            filteredGravityY = gravityY
            filteredGravityZ = gravityZ
            isCalibrated = true
        }
        guard let gx = filteredGravityX else { return }
        let gy = filteredGravityY
        let gz = filteredGravityZ

        // HP hampir datar (menghadap atas/bawah): arah horizon tidak
        // terdefinisi — tahan koreksi terakhir daripada melompat liar.
        guard hypot(gx, gy) >= 0.2 else { return }

        let theta = atan2(gx, -gy) * 180 / .pi
        let pitch = atan2(gz, hypot(gx, gy)) * 180 / .pi
        let thetaDeadbanded = abs(theta) < Self.levelDeadbandDegrees ? 0 : theta

        // Gate publikasi (v7 ≥0,1°; diperketat 13 Des 2026 tombol
        // tidak responsif): pitch tidak digambar UI mana pun, gate
        // 0,1° menginvalidasi view 5–20x/dtk tanpa efek visual.
        // Hardware: roll hanya untuk leveler (label derajat bulat,
        // garis terkuantisasi 0,25°) — gate 0,25° cukup.
        // publishRotation tetap gate 0,1° untuk kehalusan Horizon.
        let rollGate = mode == .hardware ? 0.25 : 0.1
        if abs(Self.wrapDegrees(thetaDeadbanded - rollDegrees)) >= rollGate {
            rollDegrees = thetaDeadbanded
        }
        if abs(pitch - pitchDegrees) >= 0.5 { pitchDegrees = pitch }
        let level = thetaDeadbanded == 0
        if level != isLevel { isLevel = level }

        publishRotation(correction(forTheta: thetaDeadbanded))
    }

    /// Koreksi visual untuk θ saat ini, dijepit per mode.
    private func correction(forTheta theta: Double) -> Double {
        switch mode {
        case .hardware:
            return 0
        case .softEIS, .horizon360:
            return theta
        case .horizon45:
            return min(max(theta, -45), 45)
        }
    }

    private func currentCorrection() -> Double {
        correction(forTheta: rollDegrees)
    }

    private func publishRotation(_ rotation: Double) {
        if abs(Self.wrapDegrees(rotation - horizonRotationDegrees)) >= 0.1
            || lastPublishedRotation.isNaN {
            horizonRotationDegrees = rotation
        }
        if lastPublishedRotation.isNaN
            || abs(Self.wrapDegrees(rotation - lastPublishedRotation)) >= 0.1 {
            lastPublishedRotation = rotation
            rotationHandler?(rotation)
        }
    }

    private static func wrapDegrees(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}
