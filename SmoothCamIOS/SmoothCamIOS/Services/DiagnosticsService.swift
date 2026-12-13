// DiagnosticsService.swift — S01 first-run spec audit (F01).
//
// Menjalankan pemeriksaan spesifikasi otomatis saat pertama dibuka:
// prosesor (ProcessInfo + utsname machine id), grafis (Metal device),
// RAM (ProcessInfo.physicalMemory), sensor gerak (CMMotionManager),
// encoder video + daftar lensa (AVCaptureDeviceDiscoverySession).
// Hasilnya: DeviceProfile + Lens + DiagnosticReport, tier AI/Lite +
// glassQuality full/powerSaving. Profil baru DITULIS ke SwiftData lewat
// saveResult(in:) setelah pengguna mengetuk "Lanjutkan" di AuditView,
// supaya layar hasil sempat dibaca (bukan langsung loncat ke kamera).

import AVFoundation
import CoreMotion
import Foundation
import Metal
import SwiftData

// MARK: - Audit steps (urutan tampil di AuditView, komponen 14)

enum AuditStep: String, CaseIterable, Identifiable {
    case processor, graphics, ram, sensors, encoderLenses

    var id: String { rawValue }

    var title: String {
        switch self {
        case .processor: return "Prosesor"
        case .graphics: return "Grafis"
        case .ram: return "RAM"
        case .sensors: return "Sensor gerak"
        case .encoderLenses: return "Encoder & lensa"
        }
    }
}

enum AuditItemState {
    case checking, done, unsupported
}

struct AuditItem: Identifiable {
    let step: AuditStep
    var id: AuditStep { step }
    var detail: String
    var state: AuditItemState
}

// MARK: - Service

@MainActor
final class DiagnosticsService: ObservableObject {
    @Published private(set) var items: [AuditItem]
    @Published private(set) var result: DeviceProfile?
    @Published private(set) var resultLenses: [Lens] = []
    @Published private(set) var resultReport: DiagnosticReport?
    @Published private(set) var isRunning = false

    init() {
        items = AuditStep.allCases.map {
            AuditItem(step: $0, detail: "Memeriksa…", state: .checking)
        }
    }

    // MARK: Audit

    func runAudit() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        // 1. Prosesor — iOS tidak mengekspos nama chip lewat API publik;
        //    yang jujur dipakai: machine identifier (mis. "iPhone17,2") +
        //    jumlah inti dari ProcessInfo.
        let processorCount = ProcessInfo.processInfo.processorCount
        let cpuModel = Self.machineIdentifier()
        setItem(.processor, detail: "\(cpuModel) · \(processorCount) inti", state: .done)
        await pace()

        // 2. Grafis — nama GPU dari Metal default device.
        let gpu = MTLCreateSystemDefaultDevice()
        let gpuName = gpu?.name ?? "Tidak terdeteksi"
        setItem(.graphics, detail: gpuName, state: gpu == nil ? .unsupported : .done)
        await pace()

        // 3. RAM.
        let ramMB = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
        setItem(.ram, detail: "\(ramMB) MB", state: .done)
        await pace()

        // 4. Sensor gerak — giroskop menentukan Soft EIS / Horizon Lock (M2).
        let motion = CMMotionManager()
        let hasGyro = motion.isGyroAvailable
        setItem(
            .sensors,
            detail: hasGyro
                ? "Giroskop tersedia"
                : "Giroskop tidak tersedia — Horizon Lock tidak aktif",
            state: hasGyro ? .done : .unsupported
        )
        await pace()

        // 5. Encoder video + daftar lensa.
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera,
                .builtInUltraWideCamera, .builtInWideAngleCamera,
                .builtInTelephotoCamera, .builtInTrueDepthCamera,
            ],
            mediaType: .video,
            position: .unspecified
        )
        let caps = Self.evaluateDevices(discovery.devices)
        setItem(
            .encoderLenses,
            detail: "\(caps.lensRows.count) lensa · \(caps.maxResolution) · "
                + (caps.supports4K60 ? "4K/60 kamera utama didukung" : "4K/60 kamera utama tidak didukung"),
            state: caps.lensRows.isEmpty ? .unsupported : .done
        )
        await pace()

        // Tier perangkat — ATURAN M1 (dicatat, bisa di-tune di M2 setelah
        // pengukuran fps nyata): AI penuh bila RAM ≥ 6 GB, 4K/60 didukung,
        // dan ≥ 6 inti CPU. Selain itu Lite + kaca hemat daya.
        let engine: EngineTier =
            (ramMB >= 6_144 && caps.supports4K60 && processorCount >= 6) ? .ai : .lite
        let glass: GlassQuality = engine == .ai ? .full : .powerSaving

        // PERBAIKAN CRASH 7–8 Des 2026 (log SmoothCamIOS-2026-12-07-191141.ips
        // dan SmoothCamIOS-2026-12-08-145156.ips — EXC_BREAKPOINT di
        // Lens.profile.setter dari map ini): SwiftData MENJEBAK bila relasi
        // @Model disetel sebelum objeknya dimasukkan ke ModelContext.
        // Jadi di sini TIDAK ADA relasi yang dipasang: Lens dibuat tanpa
        // profile, report dibuat tanpa profile, dan profile.lenses /
        // profile.report TIDAK disentuh. Semua relasi dipasang di
        // saveResult(in:), SETELAH semua objek dimasukkan ke context.
        let profile = DeviceProfile(
            cpuModel: cpuModel,
            gpuModel: gpuName,
            ramTotalMB: ramMB,
            hasGyroscope: hasGyro,
            hasOIS: caps.hasOIS,
            maxVideoResolution: caps.maxResolution,
            maxFPS: caps.maxFPS,
            supports4K60: caps.supports4K60,
            supportsSlowMotion: caps.supportsSlowMotion,
            recommendedEngine: engine,
            glassQuality: glass
        )
        let lenses = caps.lensRows.map {
            Lens(
                type: $0.type, minZoom: $0.minZoom, maxZoom: $0.maxZoom,
                supports4K: $0.supports4K, deviceTypeRaw: $0.deviceTypeRaw
            )
        }
        let report = DiagnosticReport(
            lensesJSON: Self.jsonData(caps.lensesJSON),
            sensorsJSON: Self.jsonData([
                "gyroscope": hasGyro,
                "accelerometer": motion.isAccelerometerAvailable,
                "deviceMotion": motion.isDeviceMotionAvailable,
            ]),
            encoderCapsJSON: Self.jsonData([
                "maxResolution": caps.maxResolution,
                "maxFPS": caps.maxFPS,
                "supports4K60": caps.supports4K60,
                "supports4K60MainCamera": caps.supports4K60,
                "supports4K60VirtualCamera": caps.virtualSupports4K60,
                "supportsSlowMotion": caps.supportsSlowMotion,
                "hasOIS": caps.hasOIS,
            ])
        )

        resultLenses = lenses
        resultReport = report
        result = profile
    }

    /// Menulis hasil audit (yang sudah dibangun runAudit) ke SwiftData.
    /// Dipanggil dari AuditView saat pengguna mengetuk "Lanjutkan".
    /// URUTAN INI WAJIB: masukkan objek ke context DULU, baru pasang
    /// relasi — memasang relasi sebelum insert adalah yang membuat
    /// aplikasi force close di audit (lihat komentar di runAudit).
    func saveResult(in context: ModelContext) {
        guard let profile = result else { return }
        context.insert(profile)
        for lens in resultLenses {
            context.insert(lens)
            lens.profile = profile
        }
        profile.lenses = resultLenses
        if let report = resultReport {
            context.insert(report)
            report.profile = profile
            profile.report = report
        }
        try? context.save()
    }

    // MARK: Helpers

    private func setItem(_ step: AuditStep, detail: String, state: AuditItemState) {
        if let index = items.firstIndex(where: { $0.step == step }) {
            items[index].detail = detail
            items[index].state = state
        }
    }

    /// Jeda kecil antar langkah supaya progres audit terbaca di layar.
    /// Auditnya sendiri nyata & sinkron; jeda ini hanya pacing tampilan.
    private func pace() async {
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    private static func machineIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    private static func jsonData(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    // MARK: Device capability evaluation

    private struct LensRow {
        var type: LensType
        var minZoom: Double
        var maxZoom: Double
        var supports4K: Bool
        var deviceTypeRaw: String
    }

    private struct DeviceCaps {
        var maxResolution = "—"
        var maxFPS = 0
        /// 4K/60 pada kamera utama FISIK belakang (yang dipakai mode Video).
        var supports4K60 = false
        /// 4K/60 pada virtual device (sering plafonnya lebih rendah).
        var virtualSupports4K60 = false
        var supportsSlowMotion = false
        var hasOIS = false
        var lensRows: [LensRow] = []

        var lensesJSON: [[String: Any]] {
            lensRows.map {
                [
                    "type": $0.type.rawValue,
                    "minZoom": $0.minZoom,
                    "maxZoom": $0.maxZoom,
                    "supports4K": $0.supports4K,
                    "deviceType": $0.deviceTypeRaw,
                ]
            }
        }
    }

    private static func evaluateDevices(_ devices: [AVCaptureDevice]) -> DeviceCaps {
        var caps = DeviceCaps()
        var bestPixels: Int32 = 0

        for device in devices {
            let type: LensType = {
                switch (device.deviceType, device.position) {
                case (.builtInUltraWideCamera, _): return .ultrawide
                case (.builtInTelephotoCamera, _): return .tele
                case (_, .front): return .front
                default: return .wide
                }
            }()
            // minZoom relatif terhadap lensa wide (1.0x). Ultrawide iOS
            // adalah 0.5x (bukan 0.6x Android — perbedaan jujur, lihat recon).
            // Triple camera: minAvailableVideoZoomFactor-nya sudah 0.5.
            let minZoom: Double = type == .ultrawide
                ? 0.5 : Double(device.minAvailableVideoZoomFactor)
            let maxZoom = Double(device.maxAvailableVideoZoomFactor)
            let supports4K = device.formats.contains { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return dims.width >= 3840 && dims.height >= 2160
            }
            let isVirtual = device.deviceType == .builtInTripleCamera
                || device.deviceType == .builtInDualCamera
                || device.deviceType == .builtInDualWideCamera
            // Baris lensa hanya device fisik — virtual terklasifikasi
            // wide dan membuat baris wide ganda.
            if !isVirtual {
                caps.lensRows.append(LensRow(
                    type: type, minZoom: minZoom, maxZoom: maxZoom,
                    supports4K: supports4K, deviceTypeRaw: device.deviceType.rawValue
                ))
            }

            for format in device.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let maxFPS = format.videoSupportedFrameRateRanges
                    .map(\.maxFrameRate).max() ?? 0
                // Resolusi video tertinggi: format video nyata device
                // fisik saja (bukan format foto / virtual).
                let pixels = dims.width * dims.height
                if !isVirtual, maxFPS >= 24, pixels > bestPixels {
                    bestPixels = pixels
                    caps.maxResolution = "\(dims.width)x\(dims.height)"
                }
                caps.maxFPS = max(caps.maxFPS, Int(maxFPS))
                if dims.width >= 3840 && dims.height >= 2160 && maxFPS >= 60 {
                    if isVirtual {
                        caps.virtualSupports4K60 = true
                    } else if device.deviceType == .builtInWideAngleCamera,
                              device.position == .back {
                        caps.supports4K60 = true
                    }
                }
                if maxFPS >= 120 {
                    caps.supportsSlowMotion = true
                }
                // OIS tidak diekspos langsung oleh API publik; proksi jujur:
                // format mendukung stabilisasi sinematik/standar AVFoundation.
                if device.position == .back
                    && (format.isVideoStabilizationModeSupported(.cinematic)
                        || format.isVideoStabilizationModeSupported(.standard)) {
                    caps.hasOIS = true
                }
            }
        }
        return caps
    }
}
