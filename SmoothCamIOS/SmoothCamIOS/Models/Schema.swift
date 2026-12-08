// schema.swift — Skema data lokal SmoothCam iOS (SwiftData)
//
// PILIHAN SKEMA: SwiftData, BUKAN schema.sql / Postgres.
// Alasan: aplikasi kamera local-first, satu pengguna per perangkat, tanpa
// akun, sinkronisasi, atau server. Satu-satunya data persisten adalah profil
// perangkat hasil audit, preferensi, laporan diagnostik, dan metadata hasil
// jepretan — semuanya tidak pernah meninggalkan perangkat kecuali pengguna
// mengekspor laporan / membagikan foto lewat share sheet. SwiftData adalah
// persistence resmi Apple, terintegrasi SwiftUI (@Model/@Query), tanpa
// server/ORM/RLS. Tidak ada tabel `users` dan tidak ada kolom `user_id`:
// tidak ada konsep pengguna; semua entitas ber-owner perangkat.
// File media (foto/video) tinggal di Photos (PHAsset); SwiftData hanya
// menyimpan `localIdentifier`-nya + thumbnail kecil untuk review sheet.
// Akses = izin sistem iOS (kamera/mikrofon/motion/foto) via Info.plist,
// dicek di data layer sebelum dipakai. Semua tanggal disimpan sebagai Date
// (UTC di bawah SwiftData). Lihat replica/architecture.md § Schema.
//
// Entitas persisten: 5.
//   DeviceProfile, Lens, CaptureSession, DiagnosticReport, AppPreferences
// Value type (bukan tabel): CameraMode (enum 8 mode), CinematicSettings
// dan StabilizationSettings (struct; nilai aktif di AppPreferences JSON,
// disalin ke CaptureSession saat merekam).

import Foundation
import SwiftData

// MARK: - Enums

/// 8 mode kamera (S03). Enum statis — bukan tabel, bukan data pengguna.
enum CameraMode: String, Codable, CaseIterable {
    case timeLapse, slowMotion, cinematic, video, photo, portrait, pro, filter
}

/// Mesin bokeh: AI penuh (Core ML penuh) vs Lite (model ringan / resolusi turun).
enum EngineTier: String, Codable {
    case ai, lite
}

/// Kualitas efek kaca dari hasil audit S01.
enum GlassQuality: String, Codable {
    case full, powerSaving
}

/// Jenis lensa (dari AVCaptureDeviceDiscoverySession).
enum LensType: String, Codable {
    case ultrawide, wide, tele, front
}

/// Mode stabilisasi (S07). Hardware = OIS perangkat + stabilisasi AVFoundation.
enum StabilizationMode: String, Codable {
    case hardware, softEIS, horizon45, horizon360
}

// MARK: - Value types (bukan tabel)

/// Titik tap-to-focus, koordinat 0–1. Struct Codable sendiri (bukan CGPoint):
/// CGPoint Apple TIDAK conform Codable, jadi menyimpan CGPoint di struct
/// Codable gagal dikompilasi. Kode yang memakai rack focus (M2) mengonversi
/// FocusPoint <-> CGPoint di batas UI. Satu-satunya perubahan dari
/// replica/schema.swift, alasannya error kompilasi — lihat build-log M1.
struct FocusPoint: Codable, Equatable {
    var x: Double
    var y: Double
}

/// Pengaturan sinematik aktif (S04). Disimpan sebagai JSON di AppPreferences,
/// disalin ke CaptureSession saat merekam.
struct CinematicSettings: Codable {
    var apertureF: Double = 1.8        // 1.4 (blur maks) – 16.0
    var engine: EngineTier = .ai
    var faceTracking: Bool = true
    var rackFocusTarget: FocusPoint?   // titik tap-to-focus, koordinat 0–1
    var mgcEffect: Bool = false        // M2: efek 3-strip rolling-shutter (Metal), default mati
    var denoise: DenoiseSettings = DenoiseSettings() // M3: tuning denoise eksplisit
}

/// Pengaturan stabilisasi aktif (S07). Angka gyro di-tune ulang di iOS
/// (angka Android 8192 sample dkk. TIDAK disalin mentah).
struct StabilizationSettings: Codable {
    var mode: StabilizationMode = .hardware
    var gyroSampleRateHz: Double = 100 // hasil tuning Core Motion (diukur di M2)
    var biasCalibratedAt: Date?
}

/// 5 kontrol manual mode Pro (S05) — dijepit ke batas sensor format aktif.
struct ProSettings: Codable {
    var iso: Float?
    var exposureDurationSeconds: Double? // 1/8000 – 1 dtk
    var lensPosition: Float?              // fokus manual 0.0–1.0
    var whiteBalanceKelvin: Double?       // 2000–8000 K
    var exposureTargetBias: Float?        // EV −3.0 – +3.0
}

// MARK: - Tabel 1: DeviceProfile (1 baris per perangkat, hasil audit S01)

@Model
final class DeviceProfile {
    @Attribute(.unique) var id: UUID
    var cpuModel: String
    var gpuModel: String
    var ramTotalMB: Int
    var hasGyroscope: Bool
    var hasOIS: Bool
    var maxVideoResolution: String      // mis. "3840x2160"
    var maxFPS: Int
    var supports4K60: Bool
    var supportsSlowMotion: Bool
    var recommendedEngine: EngineTier
    var glassQuality: GlassQuality
    var auditDate: Date
    var createdAt: Date
    var updatedAt: Date

    @Relationship(deleteRule: .cascade, inverse: \Lens.profile)
    var lenses: [Lens] = []

    @Relationship(deleteRule: .cascade, inverse: \DiagnosticReport.profile)
    var report: DiagnosticReport?

    init(id: UUID = UUID(), cpuModel: String, gpuModel: String,
         ramTotalMB: Int, hasGyroscope: Bool, hasOIS: Bool,
         maxVideoResolution: String, maxFPS: Int, supports4K60: Bool,
         supportsSlowMotion: Bool, recommendedEngine: EngineTier,
         glassQuality: GlassQuality, auditDate: Date = Date()) {
        self.id = id
        self.cpuModel = cpuModel
        self.gpuModel = gpuModel
        self.ramTotalMB = ramTotalMB
        self.hasGyroscope = hasGyroscope
        self.hasOIS = hasOIS
        self.maxVideoResolution = maxVideoResolution
        self.maxFPS = maxFPS
        self.supports4K60 = supports4K60
        self.supportsSlowMotion = supportsSlowMotion
        self.recommendedEngine = recommendedEngine
        self.glassQuality = glassQuality
        self.auditDate = auditDate
        self.createdAt = Date()
        self.updatedAt = Date()
    }
}

// MARK: - Tabel 2: Lens (satu baris per lensa yang ditemukan S01)

@Model
final class Lens {
    @Attribute(.unique) var id: UUID
    var type: LensType
    var minZoom: Double          // ultrawide iOS = 0.5 (bukan 0.6 Android)
    var maxZoom: Double
    var supports4K: Bool
    var deviceTypeRaw: String    // mis. "builtInTripleCamera"
    var createdAt: Date
    var updatedAt: Date

    // Relasi ke DeviceProfile. PENTING: properti ini punya nilai default
    // nil dan TIDAK PERNAH disetel di init — SwiftData MENJEBAK
    // (EXC_BREAKPOINT, SIGTRAP) bila relasi disetel sebelum objeknya
    // dimasukkan ke ModelContext. Crash 7–8 Des 2026 membuktikannya
    // (log SmoothCamIOS-2026-12-07-191141.ips: Lens.profile.setter
    // di DiagnosticsService.runAudit). Relasi dipasang SETELAH insert,
    // di DiagnosticsService.saveResult(in:).
    var profile: DeviceProfile? = nil

    init(id: UUID = UUID(), type: LensType, minZoom: Double, maxZoom: Double,
         supports4K: Bool, deviceTypeRaw: String) {
        self.id = id
        self.type = type
        self.minZoom = minZoom
        self.maxZoom = maxZoom
        self.supports4K = supports4K
        self.deviceTypeRaw = deviceTypeRaw
        self.createdAt = Date()
        self.updatedAt = Date()
        // profile sengaja TIDAK disetel di sini (lihat komentar di atas).
    }
}

// MARK: - Tabel 3: CaptureSession (metadata hasil; file di Photos)

@Model
final class CaptureSession {
    @Attribute(.unique) var id: UUID
    var mode: CameraMode
    var stabilizationMode: StabilizationMode
    var apertureF: Double?
    var engine: EngineTier?
    var startedAt: Date            // index: sort desc + pruning 100 sesi
    var durationS: Double?         // nil untuk foto
    var resolution: String
    var fps: Int
    var photoAssetLocalID: String? // PHAsset di Photos (nil bila video)
    var videoAssetLocalID: String? // PHAsset di Photos (nil bila foto)
    var thumbnailData: Data?       // ≤200 KB, hanya untuk review sheet S11
    var createdAt: Date
    var updatedAt: Date

    // Relasi ke Lens. Aturan yang sama seperti Lens.profile (lihat di
    // atas): nil di init, dipasang SETELAH insert ke ModelContext.
    var lens: Lens? = nil

    init(id: UUID = UUID(), mode: CameraMode,
         stabilizationMode: StabilizationMode, apertureF: Double? = nil,
         engine: EngineTier? = nil, startedAt: Date = Date(),
         durationS: Double? = nil, resolution: String, fps: Int,
         photoAssetLocalID: String? = nil, videoAssetLocalID: String? = nil,
         thumbnailData: Data? = nil) {
        self.id = id
        self.mode = mode
        self.stabilizationMode = stabilizationMode
        self.apertureF = apertureF
        self.engine = engine
        self.startedAt = startedAt
        self.durationS = durationS
        self.resolution = resolution
        self.fps = fps
        self.photoAssetLocalID = photoAssetLocalID
        self.videoAssetLocalID = videoAssetLocalID
        self.thumbnailData = thumbnailData
        self.createdAt = Date()
        self.updatedAt = Date()
        // lens sengaja TIDAK disetel di sini (lihat komentar di atas).
    }
}

// MARK: - Tabel 4: DiagnosticReport (laporan kemampuan kamera, S09)

@Model
final class DiagnosticReport {
    @Attribute(.unique) var id: UUID
    var lensesJSON: Data           // daftar lensa + kemampuan, dari discovery session
    var sensorsJSON: Data          // giroskop / sensor gerak
    var encoderCapsJSON: Data      // encoder video + format yang didukung
    var generatedAt: Date
    var isSaved: Bool              // sudah diekspor/dibagikan lewat share sheet
    var createdAt: Date
    var updatedAt: Date

    // Relasi ke DeviceProfile. Aturan yang sama seperti Lens.profile
    // (lihat di atas): nil di init, dipasang SETELAH insert ke ModelContext.
    var profile: DeviceProfile? = nil

    init(id: UUID = UUID(), lensesJSON: Data, sensorsJSON: Data,
         encoderCapsJSON: Data, generatedAt: Date = Date(),
         isSaved: Bool = false) {
        self.id = id
        self.lensesJSON = lensesJSON
        self.sensorsJSON = sensorsJSON
        self.encoderCapsJSON = encoderCapsJSON
        self.generatedAt = generatedAt
        self.isSaved = isSaved
        self.createdAt = Date()
        self.updatedAt = Date()
        // profile sengaja TIDAK disetel di sini (lihat komentar di atas).
    }
}

// MARK: - Tabel 5: AppPreferences (singleton, 1 baris)

@Model
final class AppPreferences {
    @Attribute(.unique) var id: UUID
    var accentColorHex: String     // mis. "#0A84FF"
    var glassClarity: Double       // 0–1, divalidasi di SettingsStore
    var mirrorEnabled: Bool
    var gridEnabled: Bool
    var levelerEnabled: Bool
    var histogramEnabled: Bool
    var zoomCurveJSON: Data        // kurva ramp zoom kustom (ease function)
    var perModeTogglesJSON: Data   // toggle grid/leveler/histogram per mode
    var accentPresetsJSON: Data    // preset aksen/kejernihan tersimpan
    var engineOverride: EngineTier? // nil = auto dari hasil audit
    var cinematicJSON: Data        // CinematicSettings aktif
    var stabilizationJSON: Data    // StabilizationSettings aktif
    var filterPerModeJSON: Data    // M2: [CameraMode.rawValue: FilterID.rawValue]
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID = UUID(), accentColorHex: String = "#0A84FF",
         glassClarity: Double = 0.8, mirrorEnabled: Bool = false,
         gridEnabled: Bool = false, levelerEnabled: Bool = true,
         histogramEnabled: Bool = false, zoomCurveJSON: Data = Data(),
         perModeTogglesJSON: Data = Data(), accentPresetsJSON: Data = Data(),
         engineOverride: EngineTier? = nil, cinematicJSON: Data = Data(),
         stabilizationJSON: Data = Data(), filterPerModeJSON: Data = Data()) {
        self.id = id
        self.accentColorHex = accentColorHex
        self.glassClarity = glassClarity
        self.mirrorEnabled = mirrorEnabled
        self.gridEnabled = gridEnabled
        self.levelerEnabled = levelerEnabled
        self.histogramEnabled = histogramEnabled
        self.zoomCurveJSON = zoomCurveJSON
        self.perModeTogglesJSON = perModeTogglesJSON
        self.accentPresetsJSON = accentPresetsJSON
        self.engineOverride = engineOverride
        self.cinematicJSON = cinematicJSON
        self.stabilizationJSON = stabilizationJSON
        self.filterPerModeJSON = filterPerModeJSON
        self.createdAt = Date()
        self.updatedAt = Date()
    }
}
