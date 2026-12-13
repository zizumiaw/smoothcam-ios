// CaptureEngine.swift — S02 viewfinder: AVCaptureSession + foto + video.
//
// M2: 8 mode penuh (S03) + Pro 5 kontrol (S05) + Filter 8 (S06) +
// Cinematic/bokeh (S04) + stabilisasi gyro/Horizon (S07) + roda zoom &
// pindah lensa (S08) + Mirror + ganti kamera + session queue khusus.
//
// M4: thermal graceful-degradation — dengarkan ProcessInfo.thermalState;
// saat panas, kualitas turun bertahap (4K/60 → 4K/30 → 1080p/60) dengan
// chip pemberitahuan di viewfinder, dan pulih saat suhu turun. TIDAK
// pernah memaksa 4K/60 buta; rekonfigurasi TIDAK dilakukan di tengah
// rekaman (ditunda sampai rekaman selesai).
//
// M1: Photo/Video saja, format 4K/60 jujur, stabilisasi hardware.
// M2 memindahkan start/stop sesi ke session queue khusus (pola AVCam) —
// catatan keterbatasan M1 sudah ditutup di sini.
//
// CATATAN JUJUR (bukan klaim):
// - Filter/bokeh/MGC tampil LIVE di preview olahan dan dibakar ke FOTO.
//   Ke VIDEO rekaman, efek dibakar via pipeline AVAssetWriter (M3 —
//   VideoRecordingPipeline) bila mode butuh efek; bila tidak, rekaman
//   tetap memakai AVCaptureMovieFileOutput (juga fallback bila pipeline
//   gagal start).
// - Time-Lapse: rekam 2 fps (selang 0,5 dtk) → putar 15x di 30 fps.
// - Slo-Mo: rekam 120/240 fps; putar lambat di review sheet (M3).
// - Pindah lensa mulus saat merekam hanya bila virtual Triple/DualCamera
//   tersedia (audit S01); bila tidak, fallback zoom digital (tidak putus
//   rekaman) atau ganti perangkat fisik saat tidak merekam.

import AVFoundation
import Foundation
import Photos
import SwiftData
import UIKit

/// Item yang ditampilkan ReviewSheet (S11) setelah jepret/rekam.
/// videoURL adalah file temp rekaman — dihapus setelah sheet ditutup
/// (file aslinya sudah aman di Photos).
struct ReviewItem: Identifiable {
    let id = UUID()
    let session: CaptureSession
    let image: UIImage?
    let videoURL: URL?
    /// True bila video direkam via pipeline AVAssetWriter (M3 — efek dibakar).
    let pipelineUsed: Bool
    /// Catatan pipeline (mis. degradasi / tanpa audio) untuk ReviewSheet.
    let pipelineNote: String?

    init(
        session: CaptureSession, image: UIImage? = nil, videoURL: URL? = nil,
        pipelineUsed: Bool = false, pipelineNote: String? = nil
    ) {
        self.session = session
        self.image = image
        self.videoURL = videoURL
        self.pipelineUsed = pipelineUsed
        self.pipelineNote = pipelineNote
    }
}

/// Batas kualitas dari suhu perangkat (M4 — thermal graceful-degradation).
/// Tangga: penuh (nominal/fair) → 4K/30 (serious) → 1080p/60 (critical).
/// Angka ini mengikuti ProcessInfo.thermalState sistem; iOS sendiri juga
/// bisa men-throttle — tangga ini menurunkan beban SEBELUM sistem memaksa.
enum ThermalCap: Equatable {
    /// Kualitas penuh hasil format selection (4K/60 bila didukung).
    case full
    /// Perangkat panas: pertahankan 4K, turunkan fps ke 30.
    case fps30
    /// Perangkat sangat panas: turunkan resolusi ke 1080p/60.
    case resolution1080p60

    static func cap(for state: ProcessInfo.ThermalState) -> ThermalCap {
        switch state {
        case .nominal, .fair:
            return .full
        case .serious:
            return .fps30
        case .critical:
            return .resolution1080p60
        @unknown default:
            return .full
        }
    }

    /// Pesan toast saat batas BERUBAH (nil bila kembali ke penuh —
    /// pemulihan punya pesannya sendiri di CaptureEngine).
    var changeToast: String? {
        switch self {
        case .full:
            return nil
        case .fps30:
            return "Perangkat mulai panas — kualitas diturunkan sementara."
        case .resolution1080p60:
            return "Perangkat sangat panas — kualitas diturunkan ke 1080p/60."
        }
    }

    /// Awalan chip thermal di viewfinder ("sangat panas" vs "panas").
    var chipPrefix: String? {
        switch self {
        case .full:
            return nil
        case .fps30:
            return "Perangkat panas"
        case .resolution1080p60:
            return "Perangkat sangat panas"
        }
    }
}

/// Nilai runtime SEBENARNYA untuk layar Diagnostik (PERBAIKAN 13 Des
/// 2026, chip 4K/60): device + format yang benar-benar aktif di sesi,
/// bukan nilai yang diminta/dihitung saat konfigurasi. Diisi
/// CaptureEngine.refreshRuntimeDiagnostics() dari videoDevice.activeFormat
/// SETELAH commitConfiguration, publish di-gate (hanya saat berubah).
/// TEMPAT INTEGRASI koordinator: nilai horizon/bokeh agent lain
/// ditambahkan sebagai field baru di struct ini + satu reportRow di
/// DiagnosticsView.runtimeSection — jangan buat seksi terpisah.
struct RuntimeDiagnostics: Equatable {
    /// Mode kamera saat ini, mis. "Video · lensa Wide".
    var modeLabel = "—"
    /// Device aktif: "Fisik · belakang · Back Camera (builtInWideAngleCamera)".
    var deviceLabel = "—"
    /// Format yang DIMINTA tangga format, mis. "3840x2160 @ 60 fps".
    var requestedFormatLabel = "—"
    /// Format AKTIF dari activeFormat, mis. "3840x2160 @ 60 fps".
    var activeFormatLabel = "—"
    /// Kenapa format dibatasi (pipeline/suhu), atau "Tanpa batas".
    var capReasonLabel = "—"
    /// Mode stabilisasi aktif (penyebab cap pipeline yang sering lupa).
    var stabilizationLabel = "—"
    /// Filter aktif (penyebab cap pipeline lain).
    var filterLabel = "—"
    /// Batas suhu aktif (thermalCap).
    var thermalLabel = "—"
}

/// Pembungkus Sendable untuk AVCaptureSession supaya bisa dipakai dari
/// session queue di bawah Swift 6 strict concurrency.
private final class SessionBox: @unchecked Sendable {
    let session: AVCaptureSession
    init(_ session: AVCaptureSession) { self.session = session }
}

@MainActor
final class CaptureEngine: NSObject, ObservableObject {
    enum EngineState: Equatable {
        case idle, configuring, ready
        case error(String)
    }

    // MARK: Published (dibaca CameraView / ReviewSheet / panel)

    @Published private(set) var state: EngineState = .idle
    /// Apakah sesi capture sudah berjalan. CameraPreviewView hanya boleh
    /// menyentuh isVideoMirrored setelah ini true (lihat updateUIView).
    @Published private(set) var sessionIsRunning = false
    /// True saat configureSession sedang berjalan (beginConfiguration …
    /// commitConfiguration belum kembali). Mirroring tidak boleh disentuh
    /// selama konfigurasi terbuka — koneksi bisa melempar NSException
    /// walau sesi sudah running (rekonfigurasi saat ganti kamera/mode).
    /// Lihat log crash v4 (9 Des 2026) + spek replica/v5-mirror-crash-fix.md.
    @Published private(set) var sessionConfiguring = false
    @Published private(set) var mode: CameraMode = .photo
    @Published private(set) var isRecording = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var resolutionLabel = ""
    @Published private(set) var fps = 0
    /// Catatan fallback format, mis. batas mode pipeline / kamera virtual.
    @Published private(set) var fallbackNote: String?
    @Published private(set) var captureInProgress = false
    @Published var reviewItem: ReviewItem?
    @Published var toastMessage: String?

    // M2 — state baru.
    @Published private(set) var isFrontCamera = false
    @Published private(set) var mirrorEnabled = false
    @Published private(set) var useProcessedPreview = false
    /// PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): true bila
    /// preview olahan dimatikan paksa karena pemrosesan gagal total
    /// (bokeh gagal beruntun / tidak ada frame masuk / Metal tidak
    /// tersedia). Selama flag ini nyala, refreshProcessingFlag TIDAK
    /// menyalakan lagi preview olahan — supaya fallback ke preview
    /// standar bertahan. Direset saat pengguna masuk mode Cinematic
    /// dari awal (setMode) — percobaan baru tiap masuk mode.
    private var processedPreviewDisabledByFailure = false
    /// Alasan preview olahan tidak aktif (untuk panel Cinematic).
    @Published private(set) var processedPreviewFailureReason: String?
    @Published private(set) var proLimits: ProLimits?
    @Published private(set) var clampedProFields: [String] = []
    @Published private(set) var activeFilter: FilterID = .natural
    @Published private(set) var zoomFactor: Double = 1.0
    @Published private(set) var zoomRange: ClosedRange<Double> = 0.5...10
    /// Titik fokus terakhir (koordinat view 0–1) untuk overlay FocusTarget.
    @Published private(set) var focusPoint: CGPoint?
    @Published private(set) var isFocusing = false
    /// Catatan mode, mis. "Selang 0,5 dtk · 15×" (Time-Lapse).
    @Published private(set) var modeNote: String?
    // M3 — state pipeline video + kontinuitas tracking.
    /// True bila rekaman terakhir memakai pipeline AVAssetWriter.
    @Published private(set) var lastRecordingUsedPipeline = false
    /// Statistik pipeline rekaman terakhir (frame drop / degradasi).
    @Published private(set) var lastPipelineStats: VideoPipelineStats?
    /// Catatan pipeline rekaman terakhir (degradasi / tanpa audio).
    @Published private(set) var lastPipelineNote: String?
    // M4 — thermal graceful-degradation.
    /// Batas kualitas aktif dari suhu perangkat (ProcessInfo.thermalState).
    @Published private(set) var thermalCap: ThermalCap = .full
    /// Chip viewfinder saat panas, mis. "Perangkat panas — memakai 4K/30".
    /// Nil bila kualitas penuh. Menggantikan fallbackNote saat panas supaya
    /// tidak ada dua chip dengan isi yang sama.
    @Published private(set) var thermalNote: String?
    /// Nilai runtime sebenarnya untuk Diagnostik — lihat
    /// RuntimeDiagnostics. Publish di-gate di refreshRuntimeDiagnostics().
    @Published private(set) var runtimeDiagnostics = RuntimeDiagnostics()

    let session: AVCaptureSession
    let stabilization = StabilizationEngine()
    let zoomController = ZoomController()
    let processor = VideoFrameProcessor()

    // MARK: Private

    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var videoDataOutput: AVCaptureVideoDataOutput?
    /// Output audio mikrofon untuk pipeline AVAssetWriter (M3). Ditambahkan
    /// ke sesi untuk mode video (kecuali Time-Lapse); delegate baru disetel
    /// saat merekam via pipeline — di luar itu buffer dibuang.
    private var audioDataOutput: AVCaptureAudioDataOutput?
    /// Pipeline AVAssetWriter (M3): menulis frame olahan + audio.
    private let recordingPipeline = VideoRecordingPipeline()
    /// True saat rekaman berjalan via pipeline (bukan MovieFileOutput).
    private var pipelineRecording = false
    /// Dimensi sensor format aktif (landscape, mis. 3840×2160) — dipakai
    /// pipeline untuk ukuran video potret (dibalik: 2160×3840).
    private var videoDimensions = CGSize(width: 3840, height: 2160)
    /// Label format yang terakhir DIMINTA tangga format (untuk
    /// Diagnostik: membedakan "tangga memilih 30 fps" vs "sesi
    /// mengubah format setelah diminta 60 fps").
    private var lastRequestedFormatLabel = "—"
    /// Snapshot tracking lintas ganti lensa (M3 — FaceTrackingContinuity).
    private var trackingContinuity = FaceTrackingContinuity()
    private let store: CaptureStore
    private let profile: DeviceProfile?
    private var currentLens: Lens?
    private var videoDevice: AVCaptureDevice?
    private var recordingMode: CameraMode = .photo
    /// File temp video terakhir — dipegang terpisah dari reviewItem, karena
    /// reviewItem sudah nil saat onDismiss sheet terpanggil.
    private var pendingVideoURL: URL?
    /// Antrean khusus sesi (pola AVCam) — start/stop tidak blokir UI.
    private let sessionQueue = DispatchQueue(
        label: "com.xel.liquidcam.session", qos: .userInitiated
    )
    private let sessionBox: SessionBox
    private var cinematicSettings = CinematicSettings()
    private var proSettings = ProSettings()
    private var isLiteTier: Bool = false
    /// True bila suhu berubah saat merekam — rekonfigurasi thermal ditunda
    /// sampai rekaman selesai (M4).
    private var pendingThermalReconfigure = false

    init(store: CaptureStore, profile: DeviceProfile?) {
        // Sesi dibuat dulu sebagai lokal, supaya sessionBox (yang membungkus
        // sesi yang SAMA) bisa diinisialisasi sebelum super.init() — Swift
        // tidak mengizinkan properti di-assign setelah super.init(), baik
        // let maupun var.
        let session = AVCaptureSession()
        self.session = session
        self.sessionBox = SessionBox(session)
        self.store = store
        self.profile = profile
        self.isLiteTier = profile?.recommendedEngine == .lite
        super.init()
        stabilization.rotationHandler = { [weak self] degrees in
            self?.applyHorizonRotation(degrees)
        }
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): bila
        // pemrosesan frame gagal total, JANGAN biarkan layar hitam —
        // jatuh ke preview standar (AVCaptureVideoPreviewLayer) +
        // toast penjelasan. Dipanggil processor di MainActor.
        processor.onProcessingFailed = { [weak self] message in
            guard let self, self.useProcessedPreview else { return }
            self.processedPreviewDisabledByFailure = true
            self.processedPreviewFailureReason = message
            self.useProcessedPreview = false
            self.toastMessage = message
        }
    }

    // MARK: - Pengaturan dari luar (CameraView / panel)

    /// Dipanggil CameraView saat preferensi berubah (cinematic, filter,
    /// histogram, engine, kurva zoom). Menerapkan ke processor + engine.
    func updateSettings(
        cinematic: CinematicSettings,
        filter: FilterID,
        histogramEnabled: Bool,
        effectiveEngine: EngineTier,
        zoomCurve: ZoomCurve
    ) {
        let previousEngine = processor.cinematic.engine
        let previousProcessedCap = processedFormatCapActive
        cinematicSettings = cinematic
        var cinematic = cinematic
        cinematic.engine = effectiveEngine
        processor.cinematic = cinematic
        processor.mode = mode
        processor.activeFilter = filter
        processor.isLite = isLiteTier
        processor.histogramEnabled = histogramEnabled
        processor.isFrontCamera = isFrontCamera
        processor.mirrorEnabled = mirrorEnabled
        zoomController.curve = zoomCurve
        activeFilter = filter
        if effectiveEngine != previousEngine {
            processor.bokeh.resetMeasurement()
        }
        // Bila kebutuhan pemrosesan atau batas format pipeline berubah,
        // sesi direkonfigurasi supaya output/format mengikuti. Tidak
        // saat merekam.
        let processingChanged = refreshProcessingFlag()
        if (processingChanged || processedFormatCapActive != previousProcessedCap),
           state == .ready, !isRecording {
            configureSession(mode: mode, lens: currentLens)
        }
        // Filter/kurva bisa berubah tanpa rekonfigurasi — label
        // Diagnostik tetap harus ikut (publish di-gate, murah).
        refreshRuntimeDiagnostics()
    }

    /// Mode stabilisasi (S07) — diterapkan ke gyro + pipeline.
    /// PERBAIKAN 13 Des 2026: JANGAN sentuh videoRotationAngle di sini.
    /// Versi lama menyetelnya 0° saat kembali ke Hardware, menimpa
    /// orientasi portrait koneksi movie sehingga rekaman berikutnya
    /// landscape ("malah horizontal"). Orientasi diskrit portrait hanya
    /// disetel sekali di configureSession.
    func setStabilizationMode(_ newMode: StabilizationMode) {
        let changed = stabilization.mode != newMode
        stabilization.setMode(newMode)
        processor.stabilizationActive = newMode != .hardware
        applyStabilizationToConnection()
        // Horizon/Soft EIS butuh preview olahan + pipeline rekaman dan
        // batas format pipeline; rekonfigurasi bila sudah siap.
        if changed, state == .ready, !isRecording {
            refreshProcessingFlag()
            configureSession(mode: mode, lens: currentLens)
        }
        refreshRuntimeDiagnostics()
    }

    /// Mirror (S10) — hanya berlaku kamera depan.
    func setMirrorEnabled(_ enabled: Bool) {
        mirrorEnabled = enabled
        processor.mirrorEnabled = enabled
        applyMirrorToConnection()
    }

    // MARK: - Thermal graceful-degradation (M4)

    /// Baca suhu saat ini dan terapkan batasnya. Dipanggil saat viewfinder
    /// muncul (CameraView.ensurePermissionsAndStart) + tiap notifikasi
    /// ProcessInfo.thermalStateDidChangeNotification (CameraView.onReceive).
    func refreshThermalState() {
        applyThermalState(ProcessInfo.processInfo.thermalState)
    }

    /// Terapkan batas kualitas dari suhu perangkat. Bila suhu berubah saat
    /// merekam, rekonfigurasi DITUNDA sampai rekaman selesai — sesi tidak
    /// boleh direkonfigurasi di tengah rekaman (akan memutus file).
    /// Pemulihan ke penuh juga otomatis saat suhu turun.
    func applyThermalState(_ state: ProcessInfo.ThermalState) {
        let newCap = ThermalCap.cap(for: state)
        guard newCap != thermalCap else { return }
        let wasDegraded = thermalCap != .full
        thermalCap = newCap
        if newCap == .full {
            thermalNote = nil
            if wasDegraded {
                toastMessage = "Suhu perangkat normal — kualitas penuh dipulihkan."
            }
        } else {
            toastMessage = newCap.changeToast
        }
        if isRecording {
            pendingThermalReconfigure = true
            refreshRuntimeDiagnostics()
            return
        }
        if self.state == .ready {
            configureSession(mode: mode, lens: currentLens)
        }
        refreshRuntimeDiagnostics()
    }

    /// Terapkan rekonfigurasi thermal yang tertunda (dipanggil setelah
    /// rekaman selesai, di kedua jalur simpan video).
    private func applyPendingThermalReconfigureIfNeeded() {
        guard pendingThermalReconfigure, !isRecording, state == .ready else {
            return
        }
        pendingThermalReconfigure = false
        configureSession(mode: mode, lens: currentLens)
    }

    // MARK: Configure (arsitektur: configureSession(mode:lens:))

    func configureSession(mode: CameraMode, lens: Lens?) {
        self.mode = mode
        self.currentLens = lens
        self.isFrontCamera = lens?.type == .front
        state = .configuring
        sessionConfiguring = true
        session.beginConfiguration()
        // Defer jalan LIFO: yang didaftarkan TERAKHIR dieksekusi PERTAMA —
        // jadi commitConfiguration() jalan dulu, baru flag jatuh. Urutan
        // ini penting: mirror hanya boleh disentuh setelah konfigurasi
        // benar-benar di-commit (log crash v4, 9 Des 2026).
        // PERBAIKAN 13 Des 2026 (chip 30 fps): jalur sukses commit
        // EKSPLISIT di akhir fungsi (didCommit) supaya chip/diagnostik
        // membaca activeFormat SETELAH commit — sesi bisa mengubah
        // format saat output ditambahkan/di-commit, dan membaca
        // sebelum commit melaporkan format yang diminta, bukan yang
        // aktif. Defer hanya menutup jalur error/return dini.
        var didCommit = false
        defer { sessionConfiguring = false }
        defer { if !didCommit { session.commitConfiguration() } }
        session.sessionPreset = .inputPriority

        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        videoDataOutput = nil

        // Kemampuan zoom/lensa dari discovery session (bukan asumsi model).
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera,
                .builtInUltraWideCamera, .builtInWideAngleCamera,
                .builtInTelephotoCamera, .builtInTrueDepthCamera,
            ],
            mediaType: .video,
            position: .unspecified
        )
        let capability = ZoomCapability.detect(from: discovery.devices)
        zoomController.updateCapability(capability)
        zoomRange = zoomController.range

        // PERBAIKAN 13 Des 2026 (4K/60 salah lapor): mode Video belakang
        // memakai kamera FISIK per lensa. Virtual DualWide iPhone 12
        // tidak menyediakan 3840×2160@60 (plafonnya di bawah itu),
        // sedangkan kamera utama fisik menyediakannya — memilih virtual
        // untuk semua mode membuat Video ikut turun ke 1080p/60 dan
        // chip menyalahkan perangkat. Mode lain tetap virtual untuk
        // pindah lensa mulus/kontinuitas tracking.
        let usePhysicalRearDevice = !isFrontCamera && mode == .video
        let position: AVCaptureDevice.Position = isFrontCamera ? .front : .back
        let device: AVCaptureDevice? = {
            if !isFrontCamera, !usePhysicalRearDevice,
               let virtual = capability.virtualDeviceType {
                return AVCaptureDevice.default(virtual, for: .video, position: .back)
            }
            let type: AVCaptureDevice.DeviceType = {
                switch lens?.type {
                case .ultrawide: return .builtInUltraWideCamera
                case .tele: return .builtInTelephotoCamera
                case .front: return .builtInTrueDepthCamera
                default: return .builtInWideAngleCamera
                }
            }()
            // PERBAIKAN 13 Des 2026: utamakan device FISIK dari hasil
            // discovery yang sudah diambil di atas. Fallback lama
            // AVCaptureDevice.default(for: .video) mengembalikan
            // kamera VIRTUAL DualWide — diam-diam membatalkan
            // perbaikan 4K/60 mode Video bila lookup tipe gagal.
            // Fallback itu kini jalan terakhir saja, dan Diagnostik
            // menampilkan tipe device aktif apa adanya.
            return discovery.devices.first {
                $0.deviceType == type && $0.position == position
            } ?? AVCaptureDevice.default(type, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video)
        }()
        guard let device else {
            state = .error("Tidak ada kamera yang tersedia di perangkat ini.")
            return
        }
        videoDevice = device

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                state = .error("Tidak dapat menambahkan input kamera.")
                return
            }
            session.addInput(input)
        } catch {
            state = .error("Tidak dapat membuka kamera: \(error.localizedDescription)")
            return
        }

        // Mikrofon — best-effort; video tanpa audio tetap bisa direkam.
        // Time-Lapse tidak memakai audio (frame 2 fps).
        if mode != .timeLapse,
           let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInput(audioInput)
        }

        processor.stabilizationActive = stabilization.mode != .hardware
        // Format per mode (thermal + batas pipeline olahan). Dipilih di
        // sini, tapi DITERAPKAN setelah semua output ditambahkan
        // (PERBAIKAN 13 Des 2026): menambah output (foto/movie/data/
        // audio) bisa membuat sesi mengganti activeFormat, jadi format
        // yang dipasang sebelum output belum tentu yang aktif.
        let (format, fpsValue, note) = Self.format(
            for: device, mode: mode, thermalCap: thermalCap,
            processedCap: processedFormatCapActive,
            processedCapNote: processedCapNote
        )
        let requestedDims = CMVideoFormatDescriptionGetDimensions(
            format.formatDescription
        )
        let requestedFPS = mode == .timeLapse ? 2 : fpsValue
        lastRequestedFormatLabel =
            "\(requestedDims.width)x\(requestedDims.height) @ \(Int(requestedFPS.rounded())) fps"

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.isHighResolutionCaptureEnabled = true
        }
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }

        // Jalur pemrosesan frame (bokeh/filter/histogram/MGC) bila perlu.
        refreshProcessingFlag()
        if useProcessedPreview {
            let output = processor.makeOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                // PERBAIKAN 13 Des 2026: JANGAN setel videoOrientation
                // portrait di koneksi data output — processor/Bokeh
                // menegakkan buffer mentah landscape via CIImage.oriented.
                // Orientasi di kedua tempat = rotasi ganda.
                videoDataOutput = output
                processedPreviewFailureReason = nil
            } else {
                // Kegagalan tidak boleh diam: matikan preview olahan,
                // beri alasan ke panel + toast.
                let reason = "Output pemrosesan frame tidak bisa ditambahkan ke sesi kamera."
                processedPreviewDisabledByFailure = true
                processedPreviewFailureReason = reason
                useProcessedPreview = false
                toastMessage = reason
            }
        }

        // Output audio untuk pipeline AVAssetWriter (M3): hanya mode video
        // (kecuali Time-Lapse yang tanpa audio). Delegate disetel saat
        // merekam via pipeline; di luar itu output ini diam (buffer dibuang).
        // MovieFileOutput tidak terganggu — ia tetap mengambil audio dari
        // input mikrofon yang sama.
        audioDataOutput = nil
        if mode.isVideoMode, mode != .timeLapse {
            let audioOutput = AVCaptureAudioDataOutput()
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
                audioDataOutput = audioOutput
            }
        }

        // Terapkan format + zoom SETELAH semua output masuk sesi.
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            // Time-Lapse rekam 2 fps (selang 0,5 dtk) → putar 15x di
            // 30 fps; mode lain fps tangga format. Durasi dijepit ke
            // rentang format (PERBAIKAN 13 Des 2026): menyetel di luar
            // rentang melempar NSException, dan format 59,94 fps tidak
            // boleh dipaksa 1/60 persis.
            let frameDuration = Self.clampedFrameDuration(
                fps: mode == .timeLapse ? 2 : fpsValue, format: format
            )
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            // Zoom awal dalam skala UI: 0.5x bila lensa ultrawide dipilih,
            // else 1.0x. Pada ultrawide FISIK, device 1.0x = UI 0.5x.
            // Jepit ke rentang device AKTIF (menyetel di bawah min bisa
            // melempar NSException).
            let isVirtual = device.deviceType == .builtInTripleCamera
                || device.deviceType == .builtInDualCamera
                || device.deviceType == .builtInDualWideCamera
            let uiZoomScale = !isVirtual && lens?.type == .ultrawide ? 0.5 : 1.0
            zoomController.noteActiveDevice(
                isVirtual: isVirtual, uiZoomScale: uiZoomScale
            )
            let startZoomUI = lens?.type == .ultrawide ? 0.5 : 1.0
            let deviceLower = Double(device.minAvailableVideoZoomFactor)
            let deviceUpper = Double(device.maxAvailableVideoZoomFactor)
            let startZoomDevice = min(
                max(startZoomUI / uiZoomScale, deviceLower), deviceUpper
            )
            device.videoZoomFactor = CGFloat(startZoomDevice)
            zoomFactor = startZoomDevice * uiZoomScale
            zoomController.syncFactor(zoomFactor)
            // Rentang roda dalam skala UI. Kamera fisik wide mulai 1.0x
            // (0.5x lewat chip = ganti device); ultrawide fisik 0.5x.
            zoomRange = (deviceLower * uiZoomScale)...(deviceUpper * uiZoomScale)
            device.unlockForConfiguration()
        } catch {
            state = .error("Tidak dapat mengatur format kamera: \(error.localizedDescription)")
            return
        }
        proLimits = ProLimits.from(device: device)

        applyStabilizationToConnection()
        applyMirrorToConnection()
        if let connection = movieOutput.connection(with: .video) {
            connection.videoOrientation = .portrait
        }

        // Commit EKSPLISIT sebelum membaca label (lihat didCommit di
        // atas): chip harus melaporkan format yang benar-benar aktif
        // sesudah sesi selesai dikonfigurasi, bukan yang diminta.
        session.commitConfiguration()
        didCommit = true

        // PERBAIKAN 13 Des 2026: bila sesi tetap mengganti format saat
        // commit (mis. kombinasi output tidak sanggup 4K/60), pasang
        // ulang format pilihan SEKALI di luar blok konfigurasi. Bila
        // sesudah itu pun tidak cocok, chip + catatan melaporkan
        // nilai aktif apa adanya — tidak mengklaim 4K/60.
        var effectiveNote = note
        if !Self.activeFormatMatches(
            device: device, format: format,
            fps: mode == .timeLapse ? 2 : fpsValue
        ) {
            do {
                try device.lockForConfiguration()
                device.activeFormat = format
                let frameDuration = Self.clampedFrameDuration(
                    fps: mode == .timeLapse ? 2 : fpsValue, format: format
                )
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
                device.unlockForConfiguration()
            } catch {
                // Gagal kunci: label di bawah tetap dari activeFormat
                // sebenarnya, jadi kegagalan ini tidak disembunyikan.
            }
            if !Self.activeFormatMatches(
                device: device, format: format,
                fps: mode == .timeLapse ? 2 : fpsValue
            ) {
                let actual = Self.activeFormatLabel(for: device)
                effectiveNote = [effectiveNote, "Format aktif \(actual)"]
                    .compactMap { $0 }.joined(separator: " · ")
            }
        }

        let dims = CMVideoFormatDescriptionGetDimensions(
            device.activeFormat.formatDescription
        )
        videoDimensions = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
        resolutionLabel = "\(dims.width)x\(dims.height)"
        // FPS chip dari frame duration AKTIF perangkat, bukan fpsValue
        // yang diminta tangga format (PERBAIKAN 13 Des 2026).
        fps = Self.actualFPS(for: device)
        if thermalCap == .full {
            fallbackNote = effectiveNote
            thermalNote = nil
        } else {
            // Saat panas, catatan format tampil sebagai chip thermal saja
            // (bukan dua chip dengan isi yang sama).
            fallbackNote = nil
            thermalNote = effectiveNote ?? "\(thermalCap.chipPrefix ?? "Perangkat panas") — memakai \(resolutionLabel) · \(fps) fps"
        }
        modeNote = Self.modeNote(
            for: mode, fps: Double(fps),
            bokehActive: useProcessedPreview && processedPreviewFailureReason == nil
        )
        refreshRuntimeDiagnostics()
        state = .ready
        // Motion jalan selama viewfinder aktif (leveler butuh attitude di
        // semua mode stabilisasi, termasuk Hardware).
        stabilization.startMotion()
    }

    /// Pilih format terbaik per mode.
    /// - Time-Lapse: 1080p/30 atau 4K/30 (frame duration diatur 0,5 dtk).
    /// - Slo-Mo: format high-frame-rate (240, else 120 fps). Slo-Mo TIDAK
    ///   dibatasi thermal (burst singkat) — hanya fallback-nya yang ikut
    ///   thermalCap bila perangkat tanpa high-frame-rate.
    /// - Lainnya: bestFormat M1 (4K/60 → 1080p/60 → 4K/30 → tertinggi),
    ///   dibatasi thermalCap (M4): serious → 4K/30, critical → 1080p/60.
    /// True bila frame harus dibakar lewat pipeline olahan pada mode
    /// video (bokeh/filter/Horizon) — format dibatasi 1080p/30 supaya
    /// pipeline benar-benar sanggup, dengan pesan yang jujur.
    private var processedFormatCapActive: Bool {
        guard mode.isVideoMode, mode != .slowMotion, mode != .timeLapse else {
            return false
        }
        return mode == .cinematic || mode == .filter
            || activeFilter != .natural
            || stabilization.mode != .hardware
    }

    /// Alasan SPESIFIK batas pipeline 1080p/30 (PERBAIKAN 13 Des 2026,
    /// chip Video "30 fps"): catatan lama "Efek live dibatasi…"
    /// generik — pengguna yang lupa Horizon/filter masih aktif dari
    /// tes sebelumnya tidak tahu kenapa Video biasa ikut 30 fps, dan
    /// tidak tahu cara kembali ke 4K/60. Stabilisasi + filter
    /// tersimpan di preferensi, jadi batas ini bertahan antar sesi.
    private var processedCapNote: String? {
        guard processedFormatCapActive else { return nil }
        switch mode {
        case .cinematic:
            return "Cinematic dibatasi 1080p/30 agar bokeh live stabil"
        case .filter:
            return "Filter dibatasi 1080p/30 agar efek live stabil"
        default:
            break
        }
        if stabilization.mode != .hardware {
            let name = stabilization.mode == .softEIS
                ? "Soft EIS" : "Horizon Lock"
            return "\(name) aktif — Video 1080p/30. Hardware = 4K/60"
        }
        if activeFilter != .natural {
            return "Filter \(activeFilter.displayName) aktif — Video 1080p/30. Natural = 4K/60"
        }
        return "Efek live dibatasi 1080p/30 agar stabil"
    }

    // MARK: - Format aktif sebenarnya (chip + Diagnostik)

    /// FPS sebenarnya perangkat: dari activeVideoMinFrameDuration
    /// yang aktif; bila tidak valid, plafon format aktif.
    private static func actualFPS(for device: AVCaptureDevice) -> Int {
        let duration = device.activeVideoMinFrameDuration
        if duration.isValid, duration.seconds > 0 {
            return Int((1 / duration.seconds).rounded())
        }
        let maxFPS = device.activeFormat.videoSupportedFrameRateRanges
            .map(\.maxFrameRate).max() ?? 0
        return Int(maxFPS.rounded())
    }

    /// Label format aktif, mis. "3840x2160 @ 60 fps" (+ " · binned").
    private static func activeFormatLabel(for device: AVCaptureDevice) -> String {
        let dims = CMVideoFormatDescriptionGetDimensions(
            device.activeFormat.formatDescription
        )
        let binned = device.activeFormat.isVideoBinned ? " · binned" : ""
        return "\(dims.width)x\(dims.height) @ \(actualFPS(for: device)) fps\(binned)"
    }

    /// True bila format aktif = format pilihan (dimensi sama) dan fps
    /// aktif mencapai fps pilihan (toleransi 1 fps untuk 59,94).
    private static func activeFormatMatches(
        device: AVCaptureDevice, format: AVCaptureDevice.Format, fps: Double
    ) -> Bool {
        let active = CMVideoFormatDescriptionGetDimensions(
            device.activeFormat.formatDescription
        )
        let chosen = CMVideoFormatDescriptionGetDimensions(
            format.formatDescription
        )
        guard active.width == chosen.width, active.height == chosen.height
        else { return false }
        return Double(actualFPS(for: device)) >= fps - 1
    }

    /// Durasi frame untuk fps target, dijepit ke rentang frame-rate
    /// format. Menyetel activeVideoMin/MaxFrameDuration di luar
    /// rentang melempar NSException (mis. memaksa 1/60 pada format
    /// plafon 59,94 fps, atau 0,5 dtk pada format min 24 fps).
    private static func clampedFrameDuration(
        fps: Double, format: AVCaptureDevice.Format
    ) -> CMTime {
        let ranges = format.videoSupportedFrameRateRanges
        let range = ranges.first { $0.maxFrameRate >= fps - 0.5 }
            ?? ranges.max { $0.maxFrameRate < $1.maxFrameRate }
        guard let range else {
            return CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
        }
        var seconds = 1 / max(fps, 0.1)
        seconds = max(seconds, range.minFrameDuration.seconds)
        seconds = min(seconds, range.maxFrameDuration.seconds)
        return CMTime(seconds: seconds, preferredTimescale: 60_000)
    }

    /// Isi ulang runtimeDiagnostics dari keadaan sebenarnya.
    /// Publish di-gate: hanya assign bila berubah (aturan v7).
    private func refreshRuntimeDiagnostics() {
        var next = RuntimeDiagnostics()
        next.modeLabel = mode.displayName
            + (currentLens.map { " · lensa \($0.type.displayName)" } ?? "")
        next.requestedFormatLabel = lastRequestedFormatLabel
        next.stabilizationLabel = stabilization.mode.displayName
        next.filterLabel = activeFilter.displayName
        next.thermalLabel = thermalCap == .full
            ? "Normal — tanpa batas suhu"
            : (thermalCap.chipPrefix ?? "Panas")
        if thermalCap != .full {
            next.capReasonLabel = "Suhu perangkat — kualitas diturunkan"
        } else if let capNote = processedCapNote {
            next.capReasonLabel = capNote
        } else {
            next.capReasonLabel = "Tanpa batas pipeline/suhu"
        }
        if let device = videoDevice {
            let isVirtual = device.deviceType == .builtInTripleCamera
                || device.deviceType == .builtInDualCamera
                || device.deviceType == .builtInDualWideCamera
            let kind = isVirtual ? "Virtual" : "Fisik"
            let position = device.position == .front ? "depan" : "belakang"
            next.deviceLabel = "\(kind) · \(position) · "
                + "\(device.localizedName) (\(device.deviceType.rawValue))"
            next.activeFormatLabel = Self.activeFormatLabel(for: device)
        }
        if next != runtimeDiagnostics {
            runtimeDiagnostics = next
        }
    }

    private static func format(
        for device: AVCaptureDevice, mode: CameraMode,
        thermalCap: ThermalCap = .full,
        processedCap: Bool = false,
        processedCapNote: String? = nil
    ) -> (AVCaptureDevice.Format, Double, String?) {
        switch mode {
        case .slowMotion:
            return bestSlowMotionFormat(for: device, thermalCap: thermalCap)
        case .timeLapse:
            return bestFormat(for: device, thermalCap: thermalCap)
        default:
            return bestFormat(
                for: device, mode: mode, thermalCap: thermalCap,
                processedCap: processedCap,
                processedCapNote: processedCapNote
            )
        }
    }

    private static func modeNote(
        for mode: CameraMode, fps: Double, bokehActive: Bool = true
    ) -> String? {
        switch mode {
        case .timeLapse:
            return "Selang 0,5 dtk · putar 15×"
        case .slowMotion:
            return "Rekam \(Int(fps)) fps · putar lambat di review"
        case .cinematic:
            return bokehActive
                ? "Bokeh live · ketuk subjek untuk rack focus"
                : "Bokeh tidak aktif — lihat panel Cinematic"
        default:
            return nil
        }
    }

    /// Pilih format terbaik. Mode pipeline olahan dibatasi eksplisit
    /// 1080p/30 (bokeh/filter/Horizon dibakar per frame — 4K/60 BGRA
    /// tidak sanggup di iPhone 12) dengan catatan jujur. Di luar itu:
    /// 4K/60 → 1080p/60 → 4K/30, diutamakan format yang mendukung
    /// stabilisasi dan bukan binned. Thermal tetap menang.
    private static func bestFormat(
        for device: AVCaptureDevice,
        mode: CameraMode = .video,
        thermalCap: ThermalCap = .full,
        processedCap: Bool = false,
        processedCapNote: String? = nil
    ) -> (AVCaptureDevice.Format, Double, String?) {
        let formats = device.formats

        func dims(_ f: AVCaptureDevice.Format) -> (width: Int32, height: Int32) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return (d.width, d.height)
        }
        func maxFPS(_ f: AVCaptureDevice.Format) -> Double {
            f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        func candidate(
            width: Int32, height: Int32, fps: Double
        ) -> AVCaptureDevice.Format? {
            // Toleransi 0,5 fps (PERBAIKAN 13 Des 2026): format
            // berplafon 59,94 fps adalah format "60 fps" — syarat
            // kaku >= 60 akan membuangnya dan tangga jatuh ke 30 fps.
            // Syarat stabilisasi/binned di bawah hanya PREFERENSI
            // urutan, bukan saringan: fallback terakhir matches.first,
            // jadi keduanya tidak pernah membuang kandidat 60 fps.
            let matches = formats.filter {
                let d = dims($0)
                return d.width == width && d.height == height
                    && maxFPS($0) >= fps - 0.5
            }
            func stabilized(_ f: AVCaptureDevice.Format) -> Bool {
                f.isVideoStabilizationModeSupported(.cinematic)
                    || f.isVideoStabilizationModeSupported(.standard)
            }
            return matches.first(where: {
                maxFPS($0) >= fps && !$0.isVideoBinned && stabilized($0)
            }) ?? matches.first(where: {
                !$0.isVideoBinned && stabilized($0)
            }) ?? matches.first(where: { !$0.isVideoBinned })
                ?? matches.first
        }
        let isVirtual = device.deviceType == .builtInTripleCamera
            || device.deviceType == .builtInDualCamera
            || device.deviceType == .builtInDualWideCamera

        if processedCap {
            // Catatan spesifik dari engine (Horizon/filter disebut
            // namanya); label generik hanya fallback pemanggil lama.
            let label: String
            if let processedCapNote {
                label = processedCapNote
            } else {
                switch mode {
                case .cinematic:
                    label = "Cinematic dibatasi 1080p/30 agar bokeh live stabil"
                case .filter:
                    label = "Filter dibatasi 1080p/30 agar efek live stabil"
                default:
                    label = "Efek live dibatasi 1080p/30 agar stabil"
                }
            }
            if let f = candidate(width: 1920, height: 1080, fps: 30) {
                return (f, 30, thermalCap == .full ? label : nil)
            }
        }

        switch thermalCap {
        case .fps30:
            if let f = candidate(width: 3840, height: 2160, fps: 30) {
                return (f, 30, "Perangkat panas — memakai 4K/30")
            }
            if let f = candidate(width: 1920, height: 1080, fps: 60) {
                return (f, 60, "Perangkat panas — memakai 1080p/60")
            }
            if let f = candidate(width: 1920, height: 1080, fps: 30) {
                return (f, 30, "Perangkat panas — memakai 1080p/30")
            }
        case .resolution1080p60:
            if let f = candidate(width: 1920, height: 1080, fps: 60) {
                return (f, 60, "Perangkat sangat panas — memakai 1080p/60")
            }
            if let f = candidate(width: 1920, height: 1080, fps: 30) {
                return (f, 30, "Perangkat sangat panas — memakai 1080p/30")
            }
        case .full:
            if let f = candidate(width: 3840, height: 2160, fps: 60) {
                return (f, 60, nil)
            }
            if let f = candidate(width: 1920, height: 1080, fps: 60) {
                let note = isVirtual
                    ? "Kamera virtual dibatasi 1080p/60 di mode ini"
                    : "Kamera ini tidak menyediakan 4K/60 — memakai 1080p/60"
                return (f, 60, note)
            }
            if let f = candidate(width: 3840, height: 2160, fps: 30) {
                let note = isVirtual
                    ? "Kamera virtual dibatasi 4K/30 di mode ini"
                    : "Kamera ini tidak menyediakan 4K/60 — memakai 4K/30"
                return (f, 30, note)
            }
        }
        let best = formats.max(by: {
            dims($0).width * dims($0).height < dims($1).width * dims($1).height
        }) ?? device.activeFormat
        let fps = min(30, maxFPS(best))
        let d = dims(best)
        if thermalCap == .full {
            return (best, fps, "Format terbaik kamera ini: \(d.width)×\(d.height) @ \(Int(fps)) fps")
        }
        let prefix = thermalCap.chipPrefix ?? "Perangkat panas"
        return (best, fps, "\(prefix) — memakai \(d.width)×\(d.height) @ \(Int(fps)) fps")
    }

    /// Format Slo-Mo: 240 fps bila ada, else 120 fps (1080p diutamakan).
    private static func bestSlowMotionFormat(
        for device: AVCaptureDevice, thermalCap: ThermalCap = .full
    ) -> (AVCaptureDevice.Format, Double, String?) {
        func dims(_ f: AVCaptureDevice.Format) -> (width: Int32, height: Int32) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return (d.width, d.height)
        }
        func maxFPS(_ f: AVCaptureDevice.Format) -> Double {
            f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        for targetFPS in [240.0, 120.0] {
            if let f = device.formats.first(where: {
                dims($0).width == 1920 && dims($0).height == 1080 && maxFPS($0) >= targetFPS
            }) {
                return (f, targetFPS, nil)
            }
            if let f = device.formats.first(where: { maxFPS($0) >= targetFPS }) {
                let d = dims(f)
                return (f, targetFPS, "Slo-Mo \(Int(targetFPS)) fps pada \(d.width)×\(d.height)")
            }
        }
        // Perangkat tanpa high-frame-rate: fallback ke format biasa.
        let (format, fpsValue, note) = bestFormat(for: device, thermalCap: thermalCap)
        let combined = [note, "Slo-Mo tidak didukung — memakai \(Int(fpsValue)) fps"]
            .compactMap { $0 }.joined(separator: " · ")
        return (format, fpsValue, combined)
    }

    // MARK: Session lifecycle (session queue — M2 menutup catatan M1)

    /// PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
    /// konfigurasi ulang setelah state `.error`. Sekali `.error`,
    /// tidak ada pemanggil yang mengembalikan state ke `.ready`
    /// (ensurePermissionsAndStart hanya mengonfigurasi bila `.idle`) —
    /// tombol "Coba lagi" di overlay error memanggil ini.
    func retryConfiguration() {
        // `case .error` — `.error` tanpa nilai asosiasi ambigu bagi
        // type-checker (error build #105: teresolusi ke
        // UnicodeDecodingResult.error), jadi pakai pattern matching.
        guard case .error = state else { return }
        configureSession(mode: mode, lens: currentLens)
        startSession()
    }

    func startSession() {
        guard !session.isRunning, state == .ready else { return }
        let box = sessionBox
        sessionQueue.async { [weak self] in
            box.session.startRunning()
            // startRunning() baru kembali setelah sesi berjalan — koneksi
            // sudah live, baru aman setel mirroring (lihat 9 Des 2026:
            // menyetel sebelum sesi jalan MELEMPAR NSException).
            // PERBAIKAN KOMPILASI 10 Des 2026 (run #81 gagal Swift 6):
            // CaptureEngine @MainActor — applyMirrorToConnection() tidak
            // boleh dipanggil sinkron dari closure sessionQueue yang
            // nonisolated. Lompati ke MainActor via Task (pola yang sama
            // dipakai di 4 tempat lain file ini).
            Task { @MainActor [weak self] in
                self?.applyMirrorToConnection()
                self?.sessionIsRunning = true
            }
        }
    }

    func stopSession() {
        guard session.isRunning else { return }
        stabilization.stopMotion()
        let box = sessionBox
        sessionQueue.async { [weak self] in
            box.session.stopRunning()
            // Pola yang sama seperti startSession: lompat ke MainActor
            // via Task, bukan DispatchQueue.main.async.
            Task { @MainActor [weak self] in
                self?.sessionIsRunning = false
            }
        }
    }

    // MARK: Mode (M2: 8 mode penuh)

    func setMode(_ newMode: CameraMode) {
        guard !isRecording, newMode != mode else { return }
        // Keluar dari Pro: kembalikan kontrol manual ke otomatis.
        if mode == .pro {
            resetProToAuto()
        }
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): masuk
        // mode Cinematic dari awal = percobaan baru — buka lagi
        // preview olahan yang dulu dimatikan paksa karena gagal, dan
        // reset status sehat processor (bypass bokeh + error).
        if newMode == .cinematic {
            processedPreviewDisabledByFailure = false
            processedPreviewFailureReason = nil
            processor.resetProcessingHealth()
            processor.bokeh.resetMeasurement()
        }
        configureSession(mode: newMode, lens: currentLens)
        // PERBAIKAN 13 Des 2026 (bug laten dari diagnosis v7 "menu bawah
        // tidak bisa ditekan"): bila konfigurasi awal error, sesi tak
        // pernah jalan; ketuk chip mode membuat state .ready tapi preview
        // tetap hitam karena tidak ada yang memanggil startSession.
        // startSession ter-guard (state .ready + belum jalan), jadi aman
        // dipanggil di sini — pola yang sama dengan retryConfiguration.
        startSession()
    }

    /// Mode yang didukung perangkat (untuk carousel — Slo-Mo disembunyikan
    /// bila perangkat tidak dukung high-frame-rate).
    func supportedModes() -> [CameraMode] {
        guard let profile else { return CameraMode.allCases }
        if profile.supportsSlowMotion {
            return CameraMode.allCases
        }
        return CameraMode.allCases.filter { $0 != .slowMotion }
    }

    // MARK: - Ganti kamera & Mirror

    /// Ganti depan/belakang. Ditolak saat merekam (toast). Transisi blur
    /// 250 ms ditangani CameraView di sekitar pemanggilan ini.
    /// M3: face tracking + rack focus dipertahankan (begin/finishLensSwitch).
    func switchCamera() {
        guard !isRecording, state == .ready else {
            if isRecording {
                toastMessage = "Tidak bisa ganti kamera saat merekam."
            }
            return
        }
        let target: LensType = isFrontCamera ? .wide : .front
        // Ganti depan/belakang SELALU ganti perangkat fisik (bukan ramp
        // virtual device) — jadi outcome dipaksa .reconfiguredPreserved:
        // rack focus wajib diterapkan ulang ke perangkat baru.
        _ = beginLensSwitch(to: target)
        let lens = profile?.lenses.first(where: { $0.type == target })
        configureSession(mode: mode, lens: lens)
        finishLensSwitch(to: target, outcome: .reconfiguredPreserved)
    }

    private func applyMirrorToConnection() {
        // PERBAIKAN CRASH 9 Des 2026 (log SmoothCamIOS-2026-12-09-144722.ips,
        // v4 MASIH SIGABRT di updateUIView 0,19 dtk): menyetel isVideoMirrored
        // MELEMPAR NSException bila sesi BELUM BERJALAN, walau inputPorts
        // ada dan isVideoMirroringSupported true. Jadi: hanya setel bila
        // sesi berjalan + koneksi punya input port + mirroring didukung.
        // Dipanggil dari configureSession (no-op bila sesi belum jalan ATAU
        // konfigurasi masih terbuka — startSession menerapkannya lagi
        // setelah startRunning, updateUIView setelah configuring selesai)
        // dan dari setMirrorEnabled (tombol Mirror, sesi sudah jalan).
        guard session.isRunning,
              !sessionConfiguring,
              let connection = movieOutput.connection(with: .video),
              !connection.inputPorts.isEmpty,
              connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = mirrorEnabled && isFrontCamera
    }

    // MARK: - Stabilisasi (S07)

    private func applyStabilizationToConnection() {
        // PERBAIKAN 10 Des 2026: jangan sentuh koneksi yang belum punya
        // input port — isVideoStabilizationSupported (dipakai
        // avStabilizationMode sebagai fallback) MELEMPAR NSException pada
        // koneksi tanpa port, pola yang sama dengan crash rotasi 10 Des
        // 2026. Selama configureSession, input sudah ditambahkan sebelum
        // titik ini, jadi guard ini lolos di jalur normal.
        guard let connection = movieOutput.connection(with: .video),
              !connection.inputPorts.isEmpty else { return }
        connection.preferredVideoStabilizationMode =
            stabilization.avStabilizationMode(for: connection)
    }

    /// Dipanggil StabilizationEngine setiap koreksi horizon berubah.
    /// PERBAIKAN 13 Des 2026 ("malah horizontal"): koreksi kontinu
    /// HANYA diteruskan ke pipeline/preview. Versi lama juga menyetel
    /// videoRotationAngle koneksi movie; sudut kontinu ditolak API,
    /// tetapi tepat 0° saat level lolos dan menimpa orientasi
    /// portrait (90°) sehingga rekaman jadi landscape. Koneksi movie
    /// tidak disentuh lagi di sini — orientasi diskritnya tetap
    /// portrait dari configureSession.
    private func applyHorizonRotation(_ degrees: Double) {
        processor.recordingRotationDegrees =
            stabilization.mode == .hardware ? 0 : degrees
    }

    // MARK: - Face tracking lintas ganti lensa (M3)

    /// Snapshot tracking sebelum ganti lensa + lindungi faceRects dari
    /// reset selama rekonfigurasi. Mengembalikan outcome keputusan
    /// (FaceTrackingContinuity) untuk dicatat/ditampilkan bila perlu.
    private func beginLensSwitch(to lens: LensType) -> LensSwitchTrackingOutcome {
        trackingContinuity = trackingContinuity.snapshot(
            faceRects: processor.bokeh.faceRects,
            rackFocusTarget: cinematicSettings.rackFocusTarget
        )
        processor.bokeh.noteLensSwitch()
        let outcome = FaceTrackingContinuity.outcome(
            hasVirtualDevice: zoomController.activeDeviceIsVirtual,
            isRecording: isRecording
        )
        return outcome
    }

    /// Selesai ganti lensa: buka perlindungan faceRects, terapkan ulang
    /// rack focus ke perangkat BARU (bila ada target tersimpan), catat
    /// switch yang dipertahankan.
    private func finishLensSwitch(
        to lens: LensType, outcome: LensSwitchTrackingOutcome
    ) {
        processor.bokeh.lensSwitchCompleted()
        if outcome == .reconfiguredPreserved {
            refocusAfterLensSwitch()
        }
        trackingContinuity = trackingContinuity.notingPreservedSwitch(to: lens)
    }

    /// Terapkan ulang rack focus tersimpan ke perangkat aktif. Target
    /// disimpan sebagai FocusPoint dalam koordinat PERANGKAT (dari
    /// applyFocus) — dipakai langsung; titik view dihitung balik hanya
    /// untuk overlay (belakang: (x,y)→(1−y,x); depan: (x,y)→(y,x)).
    private func refocusAfterLensSwitch() {
        guard let target = trackingContinuity.rackFocusTarget else { return }
        let devicePoint = CGPoint(x: target.x, y: target.y)
        let viewPoint = isFrontCamera
            ? CGPoint(x: devicePoint.y, y: devicePoint.x)
            : CGPoint(x: 1 - devicePoint.y, y: devicePoint.x)
        applyFocus(devicePoint: devicePoint, viewPoint: viewPoint)
    }

    // MARK: - Zoom & lensa (S08)

    func setZoomFactor(_ factor: Double) {
        // Di ultrawide fisik, target 1.0x berarti kembali ke kamera
        // utama (ganti device), bukan zoom digital 2x di FOV ultrawide.
        if !zoomController.activeDeviceIsVirtual,
           currentLens?.type == .ultrawide,
           abs(factor - 1.0) < 0.01 {
            switchToWide()
            return
        }
        // PERBAIKAN 10 Des 2026 (0.5x tidak pindah): hanya publikasikan
        // faktor bila ramp benar-benar diterapkan ke perangkat — sebelumnya
        // zoomFactor mengklaim nilai baru walau kunci perangkat gagal
        // (lihat ZoomController.setZoomFactor), jadi label zoom dan lensa
        // aktif bisa berbohong.
        guard zoomController.setZoomFactor(factor, on: videoDevice) else {
            if let note = zoomController.fallbackNote {
                toastMessage = note
            }
            return
        }
        // PERBAIKAN 13 Des 2026 (tombol tidak responsif): @Published
        // menembak walau nilai identik — jangan publish ulang.
        if zoomFactor != zoomController.factor {
            zoomFactor = zoomController.factor
        }
        if let note = zoomController.fallbackNote, toastMessage != note {
            toastMessage = note
        }
    }

    /// Pindah ke lensa ultrawide (0.5x) — tap chip 0.5x di roda zoom.
    /// M3: face tracking + rack focus dipertahankan di kedua jalur
    /// (virtual ramp maupun ganti perangkat fisik).
    func switchToUltrawide() {
        // PERBAIKAN 10 Des 2026 (0.5x tidak pindah — iPhone 12): ultrawide
        // hanya ada di kamera BELAKANG. Di kamera depan, ramp ke 0.5x
        // dijepit perangkat aktif ke 1.0x (min kamera depan) dan diam-diam
        // tidak pindah — beri tahu pengguna, jangan diam.
        guard !isFrontCamera else {
            toastMessage = "Lensa ultrawide hanya tersedia di kamera belakang."
            return
        }
        guard videoDevice != nil else {
            toastMessage = "Kamera belum siap — coba lagi sebentar lagi."
            return
        }
        let outcome = beginLensSwitch(to: .ultrawide)
        let smooth = zoomController.switchToLens(
            .ultrawide,
            on: videoDevice,
            isRecording: isRecording
        ) { [weak self] lensType in
            guard let self else { return false }
            // PERBAIKAN 10 Des 2026: bila lensa tidak ketemu di profile,
            // JANGAN rekonfigurasi dengan lens nil — configureSession(nil)
            // jatuh ke kamera wide lagi dan tap 0.5x tampak tidak
            // melakukan apa-apa, tanpa pesan apa pun.
            guard let lens = self.profile?.lenses.first(where: { $0.type == lensType }) else {
                self.toastMessage = "Lensa ultrawide tidak ditemukan di perangkat ini."
                return false
            }
            self.configureSession(mode: self.mode, lens: lens)
            // configureSession hanya sukses bila state kembali .ready.
            return self.state == .ready
        }
        // Jalur virtual (ramp): tidak ada rekonfigurasi — tracking utuh
        // tanpa jeda; jalur fisik: rekonfigurasi sudah terjadi di closure
        // di atas, fokus diterapkan ulang di finishLensSwitch.
        finishLensSwitch(to: .ultrawide, outcome: outcome)
        if smooth {
            // PERBAIKAN 10 Des 2026: sinkronkan currentLens. Sebelumnya
            // jalur virtual TIDAK PERNAH mengubah currentLens (tetap wide),
            // jadi rekonfigurasi berikutnya (ganti mode / thermal /
            // histogram / pengaturan) mengembalikan zoom ke 1.0x lewat
            // startZoom di configureSession — 0.5x "tidak nempel".
            currentLens = profile?.lenses.first(where: { $0.type == .ultrawide })
            // zoomController.factor sudah 0.5x di kedua jalur (virtual:
            // ramp terverifikasi; fisik: disinkronkan switchToLens) —
            // JANGAN pakai Double(device.videoZoomFactor) mentah di jalur
            // fisik: perangkat ultrawide fisik menjepitnya ke 1.0x (skala
            // perangkat sendiri), padahal FOV-nya setara 0.5x.
            zoomFactor = zoomController.factor
        } else if zoomController.fallbackNote == nil {
            // switchToLens sudah mengeset fallbackNote/toast bila penyebabnya
            // diketahui (mis. gagal kunci perangkat); bila belum ada pesan
            // apa pun, jangan biarkan kegagalan ini diam.
            toastMessage = "Lensa ultrawide tidak tersedia di perangkat ini."
        }
        if let note = zoomController.fallbackNote {
            toastMessage = note
        }
    }

    /// Kembali ke kamera utama (1x) dari ultrawide fisik — simetris
    /// switchToUltrawide. Di virtual device cukup ramp zoom.
    func switchToWide() {
        guard !isFrontCamera, videoDevice != nil else { return }
        let outcome = beginLensSwitch(to: .wide)
        let smooth = zoomController.switchToLens(
            .wide, on: videoDevice, isRecording: isRecording
        ) { [weak self] lensType in
            guard let self,
                  let lens = self.profile?.lenses.first(where: { $0.type == lensType })
            else { return false }
            self.configureSession(mode: self.mode, lens: lens)
            return self.state == .ready
        }
        finishLensSwitch(to: .wide, outcome: outcome)
        if smooth {
            currentLens = profile?.lenses.first(where: { $0.type == .wide })
            zoomFactor = zoomController.factor
        }
        if let note = zoomController.fallbackNote {
            toastMessage = note
        }
    }

    // MARK: - Pro (S05)

    /// Terapkan ProSettings (dijepit ke batas sensor). Mengembalikan field
    /// yang dijepit untuk peringatan UI.
    func applyProSettings(_ settings: ProSettings) {
        guard let device = videoDevice, let limits = proLimits else { return }
        let result = ProControls.clamp(settings, to: limits)
        do {
            try ProControls.apply(result.applied, to: device)
            proSettings = result.applied
            clampedProFields = result.clampedFields
        } catch {
            toastMessage = "Gagal menerapkan kontrol manual: \(error.localizedDescription)"
        }
    }

    /// Kembalikan semua kontrol manual ke otomatis (tombol "Otomatis" di
    /// ProPanel + saat keluar dari mode Pro).
    func resetProToAuto() {
        guard let device = videoDevice else { return }
        try? ProControls.resetToAuto(device: device)
        proSettings = ProSettings()
        clampedProFields = []
    }

    // MARK: - Fokus (S02/S04: tap-to-focus / rack focus)

    /// Tap-to-focus dari preview OLAHAN (MTKView): titik dalam koordinat
    /// view 0–1 (origin kiri-atas, potret). Dikonversi ke device point of
    /// interest — sensor iPhone landscape, jadi potret memakai rumus
    /// (x, y) → (y, 1−x) untuk kamera belakang; kamera depan (preview
    /// cermin) memakai (x, y) → (y, x). Rumus ini pendekatan standar;
    /// verifikasi di perangkat (lihat build-log M2).
    func focusAt(viewPoint: CGPoint) {
        let point = CGPoint(
            x: min(max(viewPoint.x, 0), 1),
            y: min(max(viewPoint.y, 0), 1)
        )
        let devicePoint = isFrontCamera
            ? CGPoint(x: point.y, y: point.x)
            : CGPoint(x: point.y, y: 1 - point.x)
        applyFocus(devicePoint: devicePoint, viewPoint: point)
    }

    /// Tap-to-focus dari preview STANDAR (AVCaptureVideoPreviewLayer):
    /// titik perangkat sudah dikonversi layer
    /// (captureDevicePointConverted) — pakai langsung.
    func focusAtDevicePoint(_ devicePoint: CGPoint, viewPoint: CGPoint) {
        applyFocus(devicePoint: devicePoint, viewPoint: viewPoint)
    }

    private func applyFocus(devicePoint: CGPoint, viewPoint: CGPoint) {
        guard let device = videoDevice, state == .ready else { return }
        focusPoint = viewPoint
        isFocusing = true
        cinematicSettings.rackFocusTarget = FocusPoint(
            x: Double(devicePoint.x), y: Double(devicePoint.y)
        )
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
        } catch {
            toastMessage = "Gagal memfokuskan: \(error.localizedDescription)"
        }
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            isFocusing = false
        }
    }

    /// Fokus ke tengah frame (alternatif tap — komponen 5).
    func focusAtCenter() {
        focusAt(viewPoint: CGPoint(x: 0.5, y: 0.5))
    }

    // MARK: - Pemrosesan frame

    /// Hitung ulang apakah preview olahan dibutuhkan. Mengembalikan true
    /// bila flag berubah (pemanggil memutuskan rekonfigurasi sesi).
    @discardableResult
    private func refreshProcessingFlag() -> Bool {
        processor.mode = mode
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): bila
        // preview olahan dimatikan paksa karena gagal total, jangan
        // nyalakan lagi lewat rekonfigurasi sesi — fallback standar
        // bertahan sampai pengguna masuk mode Cinematic dari awal.
        let needs = processor.needsProcessing && !processedPreviewDisabledByFailure
        guard needs != useProcessedPreview else { return false }
        useProcessedPreview = needs
        return true
    }

    /// Dipanggil CameraView saat toggle histogram berubah (dari S09) —
    /// menambah/menghapus videoDataOutput lewat rekonfigurasi ringan.
    /// Saat merekam, perubahan ditunda (toast) — sesi tidak direkonfigurasi
    /// di tengah rekaman.
    func setHistogramEnabled(_ enabled: Bool) {
        processor.histogramEnabled = enabled
        guard refreshProcessingFlag() else { return }
        if isRecording {
            toastMessage = "Histogram aktif setelah rekaman selesai."
            return
        }
        if state == .ready {
            configureSession(mode: mode, lens: currentLens)
        }
    }

    // MARK: Photo

    func capturePhoto() {
        guard state == .ready, !mode.isVideoMode, !captureInProgress else { return }
        captureInProgress = true
        let settings = AVCapturePhotoSettings()
        settings.isHighResolutionPhotoEnabled = photoOutput.isHighResolutionCaptureEnabled
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    // MARK: Video

    /// True bila rekaman mode ini butuh efek dibakar ke video (bokeh /
    /// filter / MGC). Histogram saja TIDAK memicu pipeline (overlay UI,
    /// bukan efek yang dibakar).
    private var needsBakedEffects: Bool {
        mode == .cinematic || mode == .filter || activeFilter != .natural
            || stabilization.mode != .hardware
    }

    func startRecording() {
        guard state == .ready, mode.isVideoMode, !movieOutput.isRecording,
              !pipelineRecording else { return }
        recordingMode = mode
        // Time-Lapse: selalu MovieFileOutput (2 fps, tanpa audio — M2).
        if needsBakedEffects, mode != .timeLapse, videoDataOutput != nil {
            if startPipelineRecording() { return }
            // Pipeline gagal start → jatuh ke MovieFileOutput + toast
            // (file tetap jadi, efek tidak dibakar — jujur di UI).
            toastMessage = recordingPipeline.stats.fallbackReason
                ?? "Pipeline efek gagal start — rekaman standar."
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        movieOutput.startRecording(to: url, recordingDelegate: self)
    }

    /// Coba mulai rekaman via pipeline AVAssetWriter (M3). True bila jalan.
    /// Frame olahan (bokeh + filter + MGC + denoise + rotasi stabilisasi)
    /// ditulis ke file; audio dari mikrofon (kecuali Slo-Mo).
    private func startPipelineRecording() -> Bool {
        // Ukuran video POTRET = dimensi sensor dibalik (sensor landscape).
        let videoSize = CGSize(
            width: videoDimensions.height, height: videoDimensions.width
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        let isSlowMotion = recordingMode == .slowMotion
        // Slo-Mo pipeline: tanpa audio (timestamp sintetis 8×; audio
        // real-time tidak bisa diregang tanpa pitch-shift).
        let includeAudio = !isSlowMotion
        recordingPipeline.onDegradeToNoDenoise = { [weak self] in
            self?.processor.recordingDenoiseEnabled = false
            self?.lastPipelineNote = "Denoise dilewati sementara (frame drop)."
        }
        recordingPipeline.onWriterFailed = { [weak self] reason in
            self?.toastMessage = "Pipeline video gagal: \(reason)"
        }
        guard recordingPipeline.start(
            url: url, videoSize: videoSize, fps: Double(fps),
            retimeForSlowMotion: isSlowMotion, includeAudio: includeAudio
        ) else {
            return false
        }
        // Audio mikrofon → pipeline (bila ada output + audio diikutkan).
        if includeAudio, let audioOutput = audioDataOutput {
            audioOutput.setSampleBufferDelegate(
                recordingPipeline, queue: recordingPipeline.audioQueue
            )
        }
        // Frame olahan → pipeline.
        processor.recordingDenoiseEnabled = true
        processor.recordingFrameHandler = { [weak self] image, pts in
            self?.recordingPipeline.appendProcessedFrame(image, at: pts)
        }
        // Rotasi stabilisasi saat ini langsung berlaku untuk frame
        // rekaman (0 di Hardware — jangan warisi sudut lama).
        processor.recordingRotationDegrees = stabilization.mode == .hardware
            ? 0
            : stabilization.horizonRotationDegrees
        pipelineRecording = true
        lastRecordingUsedPipeline = true
        lastPipelineStats = nil
        lastPipelineNote = isSlowMotion
            ? "Slo-Mo pipeline: video tanpa audio (timestamp 8×)."
            : nil
        // Delegate MovieFileOutput tidak terpanggil di jalur ini — tandai
        // mulai merekam langsung.
        handleRecordingStarted()
        return true
    }

    func stopRecording() {
        if pipelineRecording {
            stopPipelineRecording()
            return
        }
        guard movieOutput.isRecording else { return }
        movieOutput.stopRecording()
    }

    /// Hentikan rekaman pipeline: selesaikan writer, simpan ke Photos.
    private func stopPipelineRecording() {
        guard pipelineRecording else { return }
        pipelineRecording = false
        processor.recordingFrameHandler = nil
        audioDataOutput?.setSampleBufferDelegate(nil, queue: recordingPipeline.audioQueue)
        let mode = recordingMode
        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) }
        recordingStartedAt = nil
        isRecording = false
        recordingPipeline.finish { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastPipelineStats = self.recordingPipeline.stats
                // Rekaman selesai: terapkan rekonfigurasi thermal yang
                // tertunda saat merekam (M4), bila ada — sebelum guard url,
                // supaya tetap diterapkan walau file gagal disimpan.
                self.applyPendingThermalReconfigureIfNeeded()
                guard let url else {
                    self.toastMessage = "Rekaman pipeline gagal disimpan."
                    return
                }
                self.saveVideoFile(
                    url: url, mode: mode, duration: duration, pipelineUsed: true
                )
            }
        }
    }

    /// Simpan file video hasil rekaman (kedua jalur: pipeline M3 dan
    /// MovieFileOutput M1/M2) ke Photos + metadata + ReviewSheet.
    private func saveVideoFile(
        url: URL, mode: CameraMode, duration: TimeInterval?, pipelineUsed: Bool
    ) {
        let pipelineNote: String? = pipelineUsed ? lastPipelineNote : nil
        Task {
            do {
                let localID = try await PhotoLibraryService.saveVideo(fileURL: url)
                let thumb = PhotoLibraryService.makeThumbnail(fromVideoAt: url)
                let record = store.saveCapture(
                    mode: mode, lens: currentLens,
                    stabilizationMode: stabilization.mode,
                    apertureF: mode == .cinematic ? cinematicSettings.apertureF : nil,
                    engine: profile?.recommendedEngine,
                    durationS: duration,
                    resolution: resolutionLabel, fps: fps,
                    videoAssetLocalID: localID, thumbnailData: thumb
                )
                pendingVideoURL = url
                reviewItem = ReviewItem(
                    session: record, image: nil, videoURL: url,
                    pipelineUsed: pipelineUsed, pipelineNote: pipelineNote
                )
            } catch {
                toastMessage = "Video direkam, tapi gagal disimpan ke Foto: \(error.localizedDescription)"
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Review cleanup

    /// Dipanggil saat ReviewSheet ditutup: hapus file temp video.
    func discardReviewTempFile() {
        if let url = pendingVideoURL {
            try? FileManager.default.removeItem(at: url)
            pendingVideoURL = nil
        }
        reviewItem = nil
    }
}

// MARK: - AVCapturePhotoCaptureDelegate
//
// CATATAN: AVFoundation memanggil delegate ini dari antrean yang tidak
// dijamin main thread, sementara CaptureEngine @MainActor — jadi metode
// delegate ditandai nonisolated dan melompat ke MainActor lewat Task.

extension CaptureEngine: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        // Ekstrak nilai Sendable (Data/String) SEBELUM hop ke MainActor —
        // AVCapturePhoto/Error bukan Sendable (Swift 6 strict).
        let data = photo.fileDataRepresentation()
        let errorMessage = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.handleFinishedPhoto(data: data, errorMessage: errorMessage)
        }
    }

    // PERBAIKAN 13 Des 2026 (bug laten dari diagnosis v7 "menu bawah
    // tidak bisa ditekan"): captureInProgress sebelumnya hanya di-reset
    // di handleFinishedPhoto (dari didFinishProcessingPhoto). Bila
    // capture gagal sebelum tahap processing (mis. sesi tidak berjalan),
    // delegate itu tidak pernah terpanggil dan shutter disabled
    // permanen. didFinishCaptureFor adalah titik selesai resmi
    // AVFoundation untuk tiap capture — reset di sini juga. Urutan aman:
    // callback ini datang setelah didFinishProcessingPhoto, dan kedua
    // hop MainActor berjalan FIFO, jadi reset tidak mendahului
    // pemrosesan data foto.
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            self?.captureInProgress = false
        }
    }

    private func handleFinishedPhoto(data: Data?, errorMessage: String?) {
        captureInProgress = false
        if let errorMessage {
            toastMessage = "Gagal mengambil foto: \(errorMessage)"
            return
        }
        guard let data,
              var image = UIImage(data: data) else {
            toastMessage = "Gagal membaca data foto."
            return
        }
        let captureMode = mode
        let filter = activeFilter
        let aperture = cinematicSettings.apertureF
        let denoiseSettings = cinematicSettings.denoise
        let needsBokeh = captureMode == .portrait || captureMode == .cinematic
        let bokehEngine = processor.bokeh
        Task {
            // Bokeh untuk Portrait/Cinematic + filter dibakar ke foto.
            // Vision di still bisa 100–300 ms — jalan di Task ini (sekali
            // per foto, captureInProgress aktif); bokeh real-time preview
            // tetap di antrean pemrosesan (bukan main thread).
            if needsBokeh, let cgImage = image.cgImage {
                let ciImage = CIImage(cgImage: cgImage)
                let bokehed = bokehEngine.applyToStill(image: ciImage, apertureF: aperture)
                let context = CIContext(options: [.useSoftwareRenderer: false])
                if let output = context.createCGImage(bokehed, from: bokehed.extent) {
                    image = UIImage(
                        cgImage: output,
                        scale: image.scale,
                        orientation: image.imageOrientation
                    )
                }
            }
            if filter != .natural {
                image = FilterPipeline.apply(filter, to: image, lite: isLiteTier)
            }
            // Denoise eksplisit M3 (foto juga — nilai konservatif yang sama
            // seperti pipeline video; lihat DenoiseSettings).
            if denoiseSettings.enabled, let cgImage = image.cgImage {
                let ciImage = CIImage(cgImage: cgImage)
                let denoised = FilterPipeline.applyDenoise(
                    to: ciImage, settings: denoiseSettings
                )
                let context = CIContext(options: [.useSoftwareRenderer: false])
                if let output = context.createCGImage(denoised, from: denoised.extent) {
                    image = UIImage(
                        cgImage: output,
                        scale: image.scale,
                        orientation: image.imageOrientation
                    )
                }
            }
            do {
                let localID = try await PhotoLibraryService.savePhoto(image: image)
                let thumb = PhotoLibraryService.makeThumbnail(from: image)
                let record = store.saveCapture(
                    mode: captureMode, lens: currentLens,
                    stabilizationMode: stabilization.mode,
                    apertureF: needsBokeh ? aperture : nil,
                    engine: profile?.recommendedEngine,
                    resolution: resolutionLabel, fps: fps,
                    photoAssetLocalID: localID, thumbnailData: thumb
                )
                reviewItem = ReviewItem(session: record, image: image, videoURL: nil)
            } catch {
                toastMessage = "Foto diambil, tapi gagal disimpan ke Foto: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - AVCaptureFileOutputRecordingDelegate
//
// Sama seperti delegate foto: nonisolated + hop ke MainActor.

extension CaptureEngine: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor [weak self] in
            self?.handleRecordingStarted()
        }
    }

    private func handleRecordingStarted() {
        isRecording = true
        recordingStartedAt = Date()
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        // URL Sendable; error diubah ke String sebelum hop (Swift 6 strict).
        let errorMessage = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.handleRecordingFinished(fileURL: outputFileURL, errorMessage: errorMessage)
        }
    }

    private func handleRecordingFinished(fileURL: URL, errorMessage: String?) {
        isRecording = false
        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) }
        recordingStartedAt = nil
        // Rekaman selesai (berhasil/gagal): terapkan rekonfigurasi thermal
        // yang tertunda saat merekam (M4), bila ada.
        applyPendingThermalReconfigureIfNeeded()
        if let errorMessage {
            toastMessage = "Rekaman gagal: \(errorMessage)"
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        // Jalur MovieFileOutput (M1/M2): efek TIDAK dibakar — file mentah
        // sensor. Jalur pipeline (M3) tidak lewat sini (stopPipelineRecording).
        lastRecordingUsedPipeline = false
        lastPipelineStats = nil
        lastPipelineNote = nil
        saveVideoFile(url: fileURL, mode: recordingMode, duration: duration, pipelineUsed: false)
    }
}
