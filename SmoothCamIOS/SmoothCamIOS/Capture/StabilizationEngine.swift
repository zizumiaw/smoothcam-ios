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
// low-pass vektor gravitasi berbasis konstanta waktu (bukan sudut,
// supaya tidak lompat di wrap ±180°), deadband level 0,5°.
//
// PERBAIKAN 13 Des 2026 (horizon getar + zoom tidak pas): low-pass
// lama alpha tetap 0,25/sample pada 100 Hz = konstanta waktu hanya
// ±35 ms, jadi tremor tangan 8–12 Hz masih lolos; deadband keras
// 0,5° membuat koreksi melompat 0→0,5° saat ambang dilewati; gate
// publikasi 0,1° membuat sudut + skala penutup bergerak berlangkah
// kasar (zoom "bernapas"). Sekarang: gravitasi di-low-pass dengan
// tau 80 ms dari timestamp motion sebenarnya, deadband lunak
// (smoothstep 0,25–0,9°, tanpa lompatan), sudut koreksi TAMPIL
// dihaluskan lagi tau 40 ms + rate-limit 150°/dtk, dan skala
// penutup di semua jalur dihitung dari sudut tampil yang sama —
// HP diam miring = sudut & zoom diam; sudut berubah = transisi
// halus tanpa sudut hitam sesaat. Gate publikasi koreksi 0,04°
// (langkah <1 px di sudut frame); gate UI leveler tidak berubah.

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
    /// Konstanta waktu low-pass vektor gravitasi (detik). Alpha per
    /// sampel dihitung dari dt timestamp motion: 1 − exp(−dt/tau),
    /// jadi kehalusan tidak berubah bila laju sampel/hop MainActor
    /// bergetar.
    static let gravityTimeConstant: TimeInterval = 0.08
    /// Konstanta waktu penghalusan sudut koreksi tampil (detik).
    static let correctionTimeConstant: TimeInterval = 0.04
    /// Batas laju perubahan sudut koreksi tampil (°/detik) — menahan
    /// lonjakan sesaat tanpa membuat horizon telat mengikuti miring
    /// yang disengaja.
    static let maxCorrectionRateDegreesPerSecond: Double = 150
    /// Deadband level: |θ| di bawah ini dianggap level (label saja;
    /// koreksi memakai deadband lunak, bukan potongan keras).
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

    /// Dipanggil (di MainActor) setiap kali sudut koreksi tampil
    /// berubah ≥0,04° — CaptureEngine meneruskannya ke pipeline
    /// rekaman. Nilai yang sama dipakai preview, jadi skala penutup
    /// di kedua jalur selalu cocok dengan sudut yang diterapkan.
    var rotationHandler: ((Double) -> Void)?

    // MARK: - Private

    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private var filteredGravityX: Double?
    private var filteredGravityY: Double = 0
    private var filteredGravityZ: Double = 0
    private var lastPublishedRotation: Double = 0
    /// Timestamp motion sampel terakhir (untuk dt low-pass).
    private var lastMotionTimestamp: TimeInterval?
    /// Sudut koreksi tampil terhaluskan — inilah yang dipublikasi ke
    /// preview + rekaman (bukan target mentah per sampel).
    private var displayCorrectionDegrees: Double = 0

    var isGyroAvailable: Bool { motionManager.isDeviceMotionAvailable }

    // MARK: - Mode

    func setMode(_ newMode: StabilizationMode) {
        mode = newMode
        // Tidak ada kalibrasi ulang: θ absolut terhadap gravitasi.
        // Paksa publikasi ulang supaya ganti mode langsung berlaku walau
        // sudut koreksinya kebetulan sama dengan sebelumnya.
        lastPublishedRotation = .nan
        publishRotation(displayCorrectionDegrees)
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
            let timestamp = motion.timestamp
            Task { @MainActor in
                self.handleMotion(
                    gravityX: gx, gravityY: gy, gravityZ: gz,
                    timestamp: timestamp
                )
            }
        }
    }

    func stopMotion() {
        motionManager.stopDeviceMotionUpdates()
        isCalibrated = false
        filteredGravityX = nil
        lastMotionTimestamp = nil
        // displayCorrectionDegrees dipertahankan: saat motion jalan
        // lagi koreksi berangkat dari sudut terakhir, bukan melompat
        // dari 0.
    }

    private func handleMotion(
        gravityX: Double, gravityY: Double, gravityZ: Double,
        timestamp: TimeInterval
    ) {
        // dt dari timestamp motion sebenarnya, dijepit supaya jeda
        // panjang (app background) tidak membuat filter melompat.
        let dt: TimeInterval
        if let lastMotionTimestamp {
            dt = min(max(timestamp - lastMotionTimestamp, 0.001), 0.05)
        } else {
            dt = Self.motionUpdateInterval
        }
        lastMotionTimestamp = timestamp

        // Low-pass pada vektor, diinisialisasi dari sampel pertama.
        // Alpha dari konstanta waktu: tau 80 ms pada 100 Hz ≈ alpha
        // 0,12/sample (lama 0,25 = tau ±35 ms, tremor masih lolos).
        if let filteredX = filteredGravityX {
            let alpha = 1 - exp(-dt / Self.gravityTimeConstant)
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

        // Gate publikasi UI (v7; diperketat 13 Des 2026 tombol tidak
        // responsif): pitch tidak digambar UI mana pun. Hardware:
        // roll hanya untuk leveler (label derajat bulat, garis
        // terkuantisasi 0,25°) — gate 0,25° cukup. Roll yang
        // dipublikasi adalah θ sebenarnya (label leveler jujur);
        // deadband lunak hanya untuk target koreksi di bawah.
        let rollGate = mode == .hardware ? 0.25 : 0.1
        if abs(Self.wrapDegrees(theta - rollDegrees)) >= rollGate {
            rollDegrees = theta
        }
        if abs(pitch - pitchDegrees) >= 0.5 { pitchDegrees = pitch }
        let level = abs(theta) < Self.levelDeadbandDegrees
        if level != isLevel { isLevel = level }

        // Target koreksi dari θ ber-deadband LUNAK: di bawah 0,25°
        // koreksi 0, di atas 0,9° koreksi penuh, di antaranya
        // smoothstep — tidak ada lompatan 0→0,5° seperti deadband
        // keras lama yang terasa sebagai getaran di sekitar level.
        let target = correction(forTheta: Self.softDeadband(theta))

        // Sudut tampil mengejar target secara eksponensial (tau
        // 40 ms) dengan rate-limit: tremor sisa diredam, miring
        // disengaja diikuti dengan lag total ±120 ms (gravitasi
        // 80 ms + tampil 40 ms), dan skala penutup yang dihitung
        // dari sudut tampil ini berubah sehalus sudutnya (zoom
        // tidak "bernapas" saat HP diam miring).
        let delta = Self.wrapDegrees(target - displayCorrectionDegrees)
        let alpha = 1 - exp(-dt / Self.correctionTimeConstant)
        let maxStep = Self.maxCorrectionRateDegreesPerSecond * dt
        let step = min(max(delta * alpha, -maxStep), maxStep)
        displayCorrectionDegrees = Self.wrapDegrees(
            displayCorrectionDegrees + step
        )
        publishRotation(displayCorrectionDegrees)
    }

    /// Deadband lunak: 0 di |θ| ≤ 0,25°, penuh di |θ| ≥ 0,9°,
    /// smoothstep di antaranya. Kontinu di kedua ambang.
    private static func softDeadband(_ theta: Double) -> Double {
        let magnitude = abs(theta)
        let t = min(max((magnitude - 0.25) / 0.65, 0), 1)
        let blend = t * t * (3 - 2 * t)
        return theta * blend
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

    /// Publikasikan sudut koreksi tampil. Gate 0,04° (lama 0,1°):
    /// langkah 0,1° di sudut frame ≈2,3 px dan terlihat berlangkah;
    /// 0,04° <1 px. Saat HP diam, sudut terhaluskan nyaris tidak
    /// berubah sehingga gate tetap menahan badai publish; yang
    /// terinvalidasi saat bergerak hanya subtree preview (isolasi
    /// v11), bukan kontrol bawah.
    private func publishRotation(_ rotation: Double) {
        guard lastPublishedRotation.isNaN
            || abs(Self.wrapDegrees(rotation - lastPublishedRotation)) >= 0.04
        else { return }
        lastPublishedRotation = rotation
        horizonRotationDegrees = rotation
        rotationHandler?(rotation)
    }

    /// Skala penutup sudut EKSAK untuk memutar rect konten
    /// `contentSize` sebesar `rotationDegrees` mengelilingi tengahnya
    /// sampai menutup rect tujuan `destinationSize` (kedua rect
    /// sepusat). Syarat keempat sudut tujuan tertutup:
    ///   s ≥ (destW·cos|θ| + destH·sin|θ|) / contentW
    ///   s ≥ (destW·sin|θ| + destH·cos|θ|) / contentH
    /// Satu rumus untuk preview olahan, preview standar, dan
    /// rekaman — dihitung dari rect sebenarnya tiap jalur, bukan
    /// aspek tujuan saja. (Rumus lama cos + max(r,1/r)·sin hanya
    /// eksak bila konten dan tujuan se-aspek; di preview olahan
    /// konten aspect-fill lebih lebar dari drawable sehingga rumus
    /// lama over-zoom ±22%: 2,24× vs kebutuhan 1,84× pada 45°.)
    nonisolated static func coverScale(
        contentSize: CGSize,
        destinationSize: CGSize,
        rotationDegrees: Double
    ) -> CGFloat {
        guard contentSize.width > 0, contentSize.height > 0,
              destinationSize.width > 0, destinationSize.height > 0
        else { return 1 }
        let radians = abs(rotationDegrees) * .pi / 180
        let cosValue = cos(radians)
        let sinValue = sin(radians)
        let scaleX = (destinationSize.width * cosValue
            + destinationSize.height * sinValue) / contentSize.width
        let scaleY = (destinationSize.width * sinValue
            + destinationSize.height * cosValue) / contentSize.height
        return max(scaleX, scaleY)
    }

    private static func wrapDegrees(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}
