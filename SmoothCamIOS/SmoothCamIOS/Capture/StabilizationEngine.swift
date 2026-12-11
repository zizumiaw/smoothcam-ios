// StabilizationEngine.swift — S07: Hardware OIS/EIS + Soft EIS gyro +
// Horizon Lock ±45° & 360° (F03).
//
// ANGKA TUNING iOS — DI-TUNE FRESH, BUKAN SALINAN ANDROID.
// Changelog Android menyebut "Soft Gyro 4x, 8192 sample, online bias
// calibration, buffer ring" — angka itu TIDAK dipakai di sini (lihat skip
// di features.csv). Yang dipakai di bawah ini adalah pilihan awal untuk
// Core Motion di iOS, dicatat supaya bisa diukur ulang di perangkat:
//
//   - Sample rate deviceMotion: 100 Hz (interval 0,01 dtk). Dipilih karena
//     Core Motion memberi deviceMotion yang stabil di ~100 Hz tanpa beban
//     CPU berarti; 1000 Hz mentah dari gyro tidak diperlukan karena
//     deviceMotion sudah sensor-fusion (gyro + accel + magnetometer).
//   - Kalibrasi bias: 0,5 detik warm-up saat sesi mulai — rata-rata
//     quaternion attitude 50 sampel pertama jadi referensi (bukan "online
//     bias calibration" Android; ini kalibrasi referensi awal).
//   - Low-pass (smoothing) attitude: alpha 0,25 per sampel.
//   - Deadband: |roll| < 0,5° dianggap 0° (mencegah getar di titik level).
//   - Batas Horizon ±45°: rotasi dijepit ±45°; di luar itu rotasi menahan
//     di batas (deadband kecil 1° di sekitar batas supaya tidak bergetar).
//
// SEMUA angka di atas adalah titik awal M2 — pengukuran nyata (drift,
// getar di batas, latensi) adalah catatan M2 di build-log, bukan klaim.

import AVFoundation
import CoreMotion
import Foundation

/// Mesin stabilisasi berbasis Core Motion. Dipakai CaptureEngine (untuk
/// videoRotationAngle di koneksi rekaman) dan CameraView (leveler/waterpass).
@MainActor
final class StabilizationEngine: ObservableObject {
    // MARK: - Tuning iOS (fresh — lihat header)

    /// Sample rate deviceMotion: 100 Hz.
    static let motionUpdateInterval: TimeInterval = 0.01
    /// Durasi warm-up kalibrasi referensi saat sesi mulai: 0,5 dtk.
    static let calibrationDuration: TimeInterval = 0.5
    /// Faktor low-pass attitude (0–1; makin kecil makin halus, makin lambat).
    static let lowPassAlpha: Double = 0.25
    /// Deadband level: di bawah ini dianggap 0°.
    static let levelDeadbandDegrees: Double = 0.5
    /// Deadband di sekitar batas ±45° (mencegah getar saat menahan batas).
    static let limitDeadbandDegrees: Double = 1.0

    // MARK: - State (dibaca UI + CaptureEngine)

    @Published private(set) var mode: StabilizationMode = .hardware
    @Published private(set) var rollDegrees: Double = 0
    @Published private(set) var pitchDegrees: Double = 0
    /// True bila |roll| di dalam deadband level.
    @Published private(set) var isLevel: Bool = true
    /// Rotasi yang harus diterapkan ke video agar horizon tetap level
    /// (derajat; negatif = lawan arah miring). Sudah dijepit per mode.
    @Published private(set) var horizonRotationDegrees: Double = 0
    /// True bila kalibrasi referensi sudah selesai (warm-up 0,5 dtk).
    @Published private(set) var isCalibrated: Bool = false
    /// True bila perangkat tidak punya sensor gerak (Soft EIS / Horizon
    /// tidak tersedia — kartu di StabilizationPanel digelapkan).
    @Published private(set) var unavailableReason: String?

    /// Dipanggil (di MainActor) setiap kali horizonRotationDegrees berubah
    /// — CaptureEngine memakai ini untuk set videoRotationAngle.
    var rotationHandler: ((Double) -> Void)?

    // MARK: - Private

    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private var referenceQuaternion: CMQuaternion?
    private var calibrationSamples: [CMQuaternion] = []
    private var calibrationStart: Date?
    private var filteredRoll: Double = 0
    private var filteredPitch: Double = 0
    private var lastPublishedRotation: Double = 0

    var isGyroAvailable: Bool { motionManager.isDeviceMotionAvailable }

    // MARK: - Mode

    func setMode(_ newMode: StabilizationMode) {
        mode = newMode
        // Ganti mode = kalibrasi ulang referensi (posisi pegang bisa berubah).
        // Motion TIDAK di-start/stop di sini: motion jalan terus selama
        // viewfinder aktif (leveler butuh attitude di semua mode, termasuk
        // Hardware) — lifecycle-nya di CaptureEngine (start/stop sesi).
        startCalibration()
    }

    /// Cek apakah mode stabilisasi tertentu didukung format aktif perangkat.
    /// API yang benar: AVCaptureDevice.Format.isVideoStabilizationModeSupported(_:)
    /// (AVCaptureConnection tidak punya query per-mode).
    private func isVideoStabilizationModeSupported(
        _ mode: AVCaptureVideoStabilizationMode,
        for connection: AVCaptureConnection
    ) -> Bool {
        if let deviceInput = connection.inputPorts.first?.input as? AVCaptureDeviceInput {
            return deviceInput.device.activeFormat.isVideoStabilizationModeSupported(mode)
        }
        // PERBAIKAN 10 Des 2026: koneksi tanpa input port — jangan panggil
        // isVideoStabilizationSupported (getter AVCaptureConnection
        // berisiko melempar NSException pada koneksi tanpa port, pola yang
        // sama dengan crash rotasi 10 Des 2026); anggap tidak didukung.
        guard !connection.inputPorts.isEmpty else { return false }
        return connection.isVideoStabilizationSupported
    }

    /// Terapkan mode ke koneksi rekaman: Hardware → cinematic/standard
    /// AVFoundation; Soft EIS → standard + gyro (preview dikoreksi lewat
    /// transform); Horizon → standard + videoRotationAngle per frame.
    /// Mengembalikan mode stabilisasi AVFoundation yang harus dipakai.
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
            // Soft EIS / Horizon memakai gyro sendiri; AVFoundation tetap
            // memberi stabilisasi standar di bawahnya.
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
        startCalibration()
        motionQueue.name = "com.xel.liquidcam.motion"
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            // Ekstrak quaternion (struct Sendable) SEBELUM hop ke MainActor —
            // CMDeviceMotion sendiri bukan Sendable (Swift 6 strict).
            let quaternion = motion.attitude.quaternion
            Task { @MainActor in
                self.handleMotion(quaternion: quaternion)
            }
        }
    }

    func stopMotion() {
        motionManager.stopDeviceMotionUpdates()
        isCalibrated = false
        referenceQuaternion = nil
    }

    private func startCalibration() {
        calibrationSamples = []
        calibrationStart = Date()
        referenceQuaternion = nil
        isCalibrated = false
    }

    private func handleMotion(quaternion: CMQuaternion) {
        // --- Kalibrasi: 0,5 dtk pertama, rata-rata quaternion attitude.
        if referenceQuaternion == nil {
            if calibrationStart == nil { calibrationStart = Date() }
            calibrationSamples.append(quaternion)
            if let start = calibrationStart,
               Date().timeIntervalSince(start) >= Self.calibrationDuration {
                referenceQuaternion = Self.averageQuaternion(calibrationSamples)
                isCalibrated = true
            } else {
                return
            }
        }
        guard let reference = referenceQuaternion else { return }

        // --- Sudut relatif terhadap referensi.
        let relative = relativeAttitude(current: quaternion, reference: reference)
        // Roll (miring kiri-kanan) & pitch (miring depan-belakang), derajat.
        let roll = relative.roll * 180 / .pi
        let pitch = relative.pitch * 180 / .pi

        // --- Low-pass.
        filteredRoll = Self.lowPassAlpha * roll + (1 - Self.lowPassAlpha) * filteredRoll
        filteredPitch = Self.lowPassAlpha * pitch + (1 - Self.lowPassAlpha) * filteredPitch

        // --- Deadband level.
        let rollDeadbanded = abs(filteredRoll) < Self.levelDeadbandDegrees ? 0 : filteredRoll
        let pitchDeadbanded = abs(filteredPitch) < Self.levelDeadbandDegrees ? 0 : filteredPitch
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // @Published memancarkan objectWillChange di SETIAP assignment,
        // walau nilainya sama — gyro 100 Hz berarti seluruh body
        // CameraView (yang meng-observe engine ini) dievaluasi ulang
        // ~100x/dtk dan tap kelaparan di main thread. Hanya publikasi
        // bila berubah ≥0,1° (ambang yang sama dengan rotationHandler).
        if abs(rollDeadbanded - rollDegrees) >= 0.1 { rollDegrees = rollDeadbanded }
        if abs(pitchDeadbanded - pitchDegrees) >= 0.1 { pitchDegrees = pitchDeadbanded }
        let level = rollDeadbanded == 0 && pitchDeadbanded == 0
        if level != isLevel { isLevel = level }

        // --- Rotasi horizon (lawan arah miring, dijepit per mode).
        var rotation = -rollDeadbanded
        switch mode {
        case .hardware, .softEIS:
            // Hardware/Soft EIS tidak memutar video; rotasi dipakai untuk
            // leveler + koreksi preview Soft EIS saja.
            rotation = -rollDeadbanded
        case .horizon45:
            rotation = clampToLimit(rotation, limit: 45)
        case .horizon360:
            rotation = Self.wrapDegrees(rotation)
        }
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // sama seperti roll/pitch di atas — jangan publikasi tiap sampel
        // gyro bila sudutnya tidak berubah ≥0,1°.
        if abs(rotation - horizonRotationDegrees) >= 0.1 { horizonRotationDegrees = rotation }

        // Panggil handler hanya bila berubah cukup besar (hemat panggilan
        // videoRotationAngle: ambang 0,1°).
        if abs(rotation - lastPublishedRotation) >= 0.1 {
            lastPublishedRotation = rotation
            rotationHandler?(rotation)
        }
    }

    /// Jepit rotasi ke ±limit; deadband 1° di sekitar batas supaya tidak
    /// bergetar saat perangkat ditahan tepat di batas.
    private func clampToLimit(_ rotation: Double, limit: Double) -> Double {
        if rotation > limit {
            return limit
        }
        if rotation < -limit {
            return -limit
        }
        // Di dekat batas, tahan di batas (deadband) bila sudah melewatinya
        // sebelumnya — di sini disederhanakan: jepit langsung.
        return rotation
    }

    // MARK: - Matematika quaternion (fresh, bukan salinan)

    /// Rata-rata quaternion: jumlahkan komponen lalu normalisasi.
    /// (Untuk kalibrasi 0,5 dtk dengan sampel berdekatan, ini cukup.)
    private static func averageQuaternion(_ samples: [CMQuaternion]) -> CMQuaternion {
        guard !samples.isEmpty else { return CMQuaternion(x: 0, y: 0, z: 0, w: 1) }
        var x = 0.0, y = 0.0, z = 0.0, w = 0.0
        for q in samples {
            // Samakan tanda supaya tidak saling meniadakan (q dan -q sama).
            let sign = (q.w * samples[0].w + q.x * samples[0].x
                + q.y * samples[0].y + q.z * samples[0].z) < 0 ? -1.0 : 1.0
            x += sign * q.x; y += sign * q.y; z += sign * q.z; w += sign * q.w
        }
        let norm = sqrt(x * x + y * y + z * z + w * w)
        guard norm > 0 else { return CMQuaternion(x: 0, y: 0, z: 0, w: 1) }
        return CMQuaternion(x: x / norm, y: y / norm, z: z / norm, w: w / norm)
    }

    /// Attitude relatif: qRel = qRef⁻¹ * qCurrent, dikonversi ke roll/pitch
    /// (Euler ZYX) — hanya roll & pitch yang dipakai Horizon Lock.
    private func relativeAttitude(
        current: CMQuaternion, reference: CMQuaternion
    ) -> (roll: Double, pitch: Double) {
        // Invers referensi (quaternion unit: konjugat).
        let inv = CMQuaternion(x: -reference.x, y: -reference.y, z: -reference.z, w: reference.w)
        // Perkalian quaternion inv * current.
        let q = CMQuaternion(
            x: inv.w * current.x + inv.x * current.w + inv.y * current.z - inv.z * current.y,
            y: inv.w * current.y - inv.x * current.z + inv.y * current.w + inv.z * current.x,
            z: inv.w * current.z + inv.x * current.y - inv.y * current.x + inv.z * current.w,
            w: inv.w * current.w - inv.x * current.x - inv.y * current.y - inv.z * current.z
        )
        // Euler: roll (sumbu X), pitch (sumbu Y) dari quaternion.
        let sinRollCosPitch = 2 * (q.w * q.x + q.y * q.z)
        let cosRollCosPitch = 1 - 2 * (q.x * q.x + q.y * q.y)
        let roll = atan2(sinRollCosPitch, cosRollCosPitch)
        let sinPitch = 2 * (q.w * q.y - q.z * q.x)
        let pitch = abs(sinPitch) >= 1
            ? copysign(Double.pi / 2, sinPitch)
            : asin(sinPitch)
        return (roll: roll, pitch: pitch)
    }

    private static func wrapDegrees(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}
