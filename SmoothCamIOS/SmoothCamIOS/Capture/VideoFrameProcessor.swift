// VideoFrameProcessor.swift — Jalur pemrosesan frame video live.
//
// AVCaptureVideoDataOutput menerima tiap frame (selaluDiscardsLate = true)
// dan memprosesnya di satu antrean serial:
//   1. Histogram (bila aktif — di-throttle ~10 Hz)
//   2. Bokeh sinematik (mode Cinematic — via BokehEngine, resolusi adaptif)
//   3. Filter (mode Filter / filter aktif apa pun — via FilterPipeline)
//   4. Efek MGC 3-strip (mode Cinematic + toggle mgcEffect)
// Hasil akhir disimpan sebagai CIImage terbaru untuk ProcessedPreviewView
// (MTKView). Preview standar (AVCaptureVideoPreviewLayer) dipakai bila
// tidak ada pemrosesan aktif — nol overhead saat mode Photo/Video biasa.
//
// CATATAN JUJUR: filter/bokeh/MGC di sini tampil LIVE di preview dan
// dibakar ke FOTO saat disimpan. Ke VIDEO rekaman, efek dibakar lewat
// VideoRecordingPipeline (M3 — recordingFrameHandler di bawah) bila mode
// butuh efek; bila tidak, rekaman tetap AVCaptureMovieFileOutput (M1/M2).

import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Pemroses frame video. BUKAN @MainActor — delegate dipanggil di antrean
/// pemrosesan; nilai @Published hanya ditulis lewat Task MainActor.
/// Referensi lemah Sendable ke VideoFrameProcessor — untuk memublikasikan
/// nilai @Published ke MainActor tanpa menangkap `self` yang task-isolated
/// (Swift 6 menolak `Task { @MainActor [weak self] }` dari konteks task).
/// @unchecked karena semua akses properti @Published terjadi di MainActor.
private struct WeakProcessor: @unchecked Sendable {
    weak var processor: VideoFrameProcessor?
}

/// Pembungkus Sendable untuk callback kegagalan pemrosesan — membawa
/// closure non-Sendable dari antrean pemrosesan ke MainActor tanpa
/// melanggar aturan pengiriman Swift 6 (pola yang sama seperti
/// SendableBox di VideoRecordingPipeline). Isi kotak hanya dipanggil
/// di dalam Task @MainActor (lihat reportFailure di bawah).
/// PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic).
private final class SendableHandler: @unchecked Sendable {
    let value: ((String) -> Void)?
    init(_ value: ((String) -> Void)?) { self.value = value }
}

final class VideoFrameProcessor: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    // MARK: - Pengaturan aktif (diatur CaptureEngine saat mode berubah)

    /// Mode yang sedang aktif (menentukan bokeh / filter / MGC).
    var mode: CameraMode = .photo
    /// Filter aktif (tersimpan per-mode; .natural = tanpa filter).
    var activeFilter: FilterID = .natural
    /// True bila perangkat tier Lite (filter berat disederhanakan).
    var isLite: Bool = false
    var histogramEnabled: Bool = false
    /// True bila Soft EIS/Horizon aktif: preview olahan + pipeline
    /// rekaman harus jalan supaya koreksi kontinu terlihat dan terbakar.
    var stabilizationActive: Bool = false
    var isFrontCamera: Bool = false
    var mirrorEnabled: Bool = false

    /// Pengaturan sinematik aktif (bukaan, mesin, face tracking, MGC).
    var cinematic = CinematicSettings()

    // MARK: - Sink rekaman pipeline (M3)

    /// Dipanggil (dari antrean pemrosesan) setiap frame olahan selesai,
    /// HANYA saat CaptureEngine merekam via VideoRecordingPipeline.
    /// Parameter: (frame olahan potret, timestamp presentasi capture).
    /// Nil = tidak merekam via pipeline (jalur MovieFileOutput M1/M2).
    var recordingFrameHandler: ((CIImage, CMTime) -> Void)?

    /// Koreksi visual stabilisasi (derajat positif = searah jarum jam)
    /// yang dibakar ke frame rekaman pipeline. Preview memakai nilai
    /// yang sama lewat ProcessedPreviewView/CameraView. Diatur
    /// CaptureEngine dari StabilizationEngine (0 di mode Hardware).
    var recordingRotationDegrees: Double = 0

    // MARK: - Output (dibaca UI)

    /// Histogram terbaru (untuk HistogramView).
    @Published private(set) var histogram: HistogramResult?
    /// True bila ada frame yang sudah diproses (preview olahan siap).
    @Published private(set) var hasProcessedFrame = false
    /// Pesan kegagalan pemrosesan terakhir, bila ada (10 Des 2026 —
    /// layar hitam mode Cinematic): nil = pemrosesan sehat. Dibaca
    /// CaptureEngine/panel untuk toast; dihapus saat frame sehat
    /// kembali masuk atau saat preview olahan dimulai ulang.
    @Published private(set) var processingError: String?

    /// Dipanggil (di MainActor) saat pemrosesan gagal total dan preview
    /// olahan tidak bisa menampilkan apa-apa — mis. bokeh gagal
    /// berulang kali, atau tidak ada frame masuk sama sekali setelah
    /// preview olahan dimulai. CaptureEngine memakai ini untuk jatuh
    /// kembali ke preview standar + toast (lihat patch yang diusulkan
    /// di laporan 10 Des 2026 — flip `useProcessedPreview` ada di
    /// CaptureEngine, bukan di sini). Nil = belum dipasang.
    /// PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic).
    var onProcessingFailed: ((String) -> Void)?

    /// Diagnostik rotasi horizon rekaman terakhir (13 Des 2026 —
    /// sudut hitam Horizon Lock): θ koreksi visual, skala penutup
    /// sudut yang diterapkan, ukuran frame masuk, dan extent hasil
    /// setelah crop (harus persis ukuran frame; bila extent hasil
    /// lebih besar, itu bbox rotasi yang bocor ke pipeline).
    /// Dipublikasikan ter-gate (perubahan θ ≥0,1° atau extent
    /// berubah) supaya tidak ada badai publish dari antrean frame.
    struct HorizonDiagnostics: Equatable, Sendable {
        var rotationDegrees: Double = 0
        var cornerScale: Double = 1
        var frameWidth: Double = 0
        var frameHeight: Double = 0
        var resultExtentWidth: Double = 0
        var resultExtentHeight: Double = 0
        var appliedCount: Int = 0
    }
    @Published private(set) var horizonDiagnostics = HorizonDiagnostics()
    /// Nilai diagnostik terakhir yang dipublikasikan (antrean
    /// pemrosesan saja — pembanding gate publikasi).
    private var lastPublishedHorizon = HorizonDiagnostics()
    private var horizonAppliedCount = 0

    /// Frame olahan terbaru untuk ProcessedPreviewView (MTKView).
    /// Diakses dari antrean pemrosesan + antrean draw MTKView — dilindungi lock.
    private let frameLock = NSLock()
    private var _latestImage: CIImage?
    var latestImage: CIImage? {
        get { frameLock.withLock { _latestImage } }
        set { frameLock.withLock { _latestImage = newValue } }
    }

    /// Dipanggil (dari antrean pemrosesan) setiap frame baru selesai.
    /// ProcessedPreviewView memakai ini untuk setNeedsDisplay.
    var onNewFrame: (() -> Void)?

    /// Orientasi gambar untuk Vision (potret: belakang .right, depan .left).
    var visionOrientation: CGImagePropertyOrientation {
        isFrontCamera ? .left : .right
    }

    // MARK: - Private

    let bokeh = BokehEngine()
    private let processingQueue = DispatchQueue(
        label: "com.xel.liquidcam.frame-processing",
        qos: .userInitiated
    )
    private var lastHistogramAt = Date.distantPast
    private var didPublishFirstFrame = false

    // MARK: - Kesehatan pemrosesan (10 Des 2026 — layar hitam Cinematic)

    /// Waktu frame olahan terakhir berhasil diterbitkan. Dipakai watchdog
    /// untuk mendeteksi "videoDataOutput tidak pernah mengirim frame".
    private var lastFrameAt = Date.distantPast
    /// Generasi watchdog aktif — naik tiap preview olahan dimulai ulang,
    /// supaya timer lama tidak melaporkan kegagalan sesi yang sudah lewat.
    private var watchdogGeneration = 0
    /// True bila kegagalan sudah dilaporkan untuk episode ini (mencegah
    /// toast/callback berulang tiap frame).
    private var failureReported = false
    /// Gagal bokeh beruntun (nil ATAU extent hasil tidak valid). Ambang
    /// di bawah = lewati bokeh, tampilkan frame mentah — JANGAN hitam.
    private var consecutiveBokehFailures = 0
    private static let bokehFailureThreshold = 10
    /// True bila bokeh dimatikan sementara karena gagal beruntun. Tetap
    /// nyala sampai preview olahan dimulai ulang / resetProcessingHealth.
    private var bokehBypassed = false
    /// Batas tunggu frame pertama setelah preview olahan dimulai.
    private static let firstFrameTimeout: TimeInterval = 3.0

    /// Apakah gambar bisa digambar (extent berhingga, lebar & tinggi > 0).
    /// Menangkap hasil filter yang extent-nya tak berhingga (mis. blend
    /// dengan background `clampedToExtent()` yang tidak di-crop) sebelum
    /// gambar itu sampai ke MTKView — gambar begitu membuat transform
    /// preview jadi NaN dan layar hitam.
    private static func isDrawable(_ image: CIImage) -> Bool {
        let extent = image.extent
        return !extent.isNull && !extent.isInfinite
            && extent.width.isFinite && extent.height.isFinite
            && extent.width > 0 && extent.height > 0
    }

    /// Dipanggil ProcessedPreviewView saat preview olahan dibuat (masuk
    /// mode Cinematic/Filter): reset status sehat + mulai watchdog —
    /// bila tidak ada frame olahan masuk dalam `firstFrameTimeout`,
    /// laporkan kegagalan supaya UI jatuh ke preview standar + toast,
    /// bukan membiarkan layar hitam tanpa penjelasan.
    func noteProcessedPreviewStarted() {
        processingQueue.async { [weak self] in
            guard let self else { return }
            self.watchdogGeneration += 1
            let generation = self.watchdogGeneration
            let startedAt = Date()
            self.resetHealthLocked()
            self.processingQueue.asyncAfter(
                deadline: .now() + Self.firstFrameTimeout
            ) { [weak self] in
                guard let self,
                      self.watchdogGeneration == generation,
                      !self.failureReported,
                      self.lastFrameAt <= startedAt else { return }
                self.reportFailure(
                    "Preview sinematik tidak menerima frame — kembali ke preview standar."
                )
            }
        }
    }

    /// Reset status sehat (bypass bokeh + error + hitungan gagal).
    /// Dipanggil saat preview olahan dimulai ulang dan oleh
    /// CaptureEngine saat pengguna masuk mode Cinematic dari awal
    /// (lihat patch yang diusulkan di laporan 10 Des 2026).
    func resetProcessingHealth() {
        processingQueue.async { [weak self] in
            self?.resetHealthLocked()
        }
    }

    /// Laporkan kegagalan dari luar antrean pemrosesan (mis. Metal tidak
    /// tersedia — dipanggil ProcessedPreviewView dari makeUIView).
    func reportExternalFailure(_ message: String) {
        processingQueue.async { [weak self] in
            guard let self, !self.failureReported else { return }
            self.reportFailure(message)
        }
    }

    /// Reset state sehat — HANYA dari antrean pemrosesan.
    private func resetHealthLocked() {
        consecutiveBokehFailures = 0
        bokehBypassed = false
        failureReported = false
        publishProcessingError(nil)
    }

    /// Publikasikan processingError ke MainActor (pola WeakProcessor).
    private func publishProcessingError(_ message: String?) {
        let box = WeakProcessor(processor: self)
        Task { @MainActor in
            box.processor?.processingError = message
        }
    }

    /// Laporkan kegagalan total: set processingError + panggil
    /// onProcessingFailed di MainActor (sekali per episode).
    private func reportFailure(_ message: String) {
        guard !failureReported else { return }
        failureReported = true
        publishProcessingError(message)
        let box = SendableHandler(onProcessingFailed)
        Task { @MainActor in
            box.value?(message)
        }
    }

    /// Apakah pemrosesan perlu jalan sama sekali (bila tidak, preview
    /// standar dipakai dan output ini tidak ditambahkan ke sesi).
    var needsProcessing: Bool {
        histogramEnabled
            || stabilizationActive
            || mode == .cinematic
            || mode == .filter
            || activeFilter != .natural
    }

    /// AVCaptureVideoDataOutput yang sudah dikonfigurasi (ditambahkan ke
    /// sesi oleh CaptureEngine bila needsProcessing).
    func makeOutput() -> AVCaptureVideoDataOutput {
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: processingQueue)
        return output
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = Date()

        // 1. Histogram (~10 Hz).
        if histogramEnabled, now.timeIntervalSince(lastHistogramAt) > 0.1 {
            lastHistogramAt = now
            if let result = HistogramEngine.compute(from: pixelBuffer) {
                let box = WeakProcessor(processor: self)
                Task { @MainActor in
                    box.processor?.histogram = result
                }
            }
        }

        // 2. Gambar dasar (orientasi potret untuk preview olahan).
        // `baseImage` disimpan: bila langkah berat di bawah gagal /
        // menghasilkan extent tidak valid, frame MENTAH inilah yang
        // diterbitkan — preview menampilkan gambar kamera apa adanya,
        // JANGAN PERNAH hitam. (10 Des 2026 — layar hitam Cinematic.)
        let baseImage = CIImage(cvPixelBuffer: pixelBuffer)
            .oriented(visionOrientation)
        var image = baseImage

        // 2b. Jalur murah saat bokeh sudah di-bypass (gagal beruntun)
        // dan tidak sedang merekam via pipeline: frame olahan tidak
        // ditampilkan siapa pun (preview sudah jatuh ke standar), jadi
        // jangan bakar CPU untuk denoise/filter 4K yang tak terlihat.
        // Saat merekam via pipeline, jalur penuh tetap jalan (frame
        // dipakai writer) — hanya bokeh yang dilewati.
        if mode == .cinematic, bokehBypassed, recordingFrameHandler == nil {
            publishFrame(baseImage, at: sampleBuffer)
            return
        }

        // 3. Bokeh (mode Cinematic). BokehEngine mengembalikan gambar yang
        //    sudah diorientasikan (potret) — pakai langsung, TAPI hanya
        //    bila hasilnya bisa digambar: nil ATAU extent tak berhingga /
        //    kosong = gagal. Gagal beruntun ≥ ambang → bypass bokeh
        //    (preview tanpa blur) + laporkan sekali, bukan hitam.
        //    (10 Des 2026 — layar hitam Cinematic.)
        if mode == .cinematic, !bokehBypassed {
            if let bokehed = bokeh.process(
                pixelBuffer: pixelBuffer,
                orientation: visionOrientation,
                apertureF: cinematic.apertureF,
                engine: cinematic.engine,
                faceTrackingEnabled: cinematic.faceTracking
            ), Self.isDrawable(bokehed) {
                image = bokehed
                consecutiveBokehFailures = 0
            } else {
                consecutiveBokehFailures += 1
                if consecutiveBokehFailures >= Self.bokehFailureThreshold {
                    bokehBypassed = true
                    reportFailure(
                        "Bokeh sinematik tidak bisa jalan di perangkat ini — preview tanpa blur."
                    )
                }
            }
        }

        // 4. Filter (mode Filter atau filter aktif di mode lain).
        if activeFilter != .natural {
            image = FilterPipeline.apply(activeFilter, to: image, lite: isLite)
        }

        // 5. MGC 3-strip (mode Cinematic + toggle).
        if mode == .cinematic, cinematic.mgcEffect {
            image = FilterPipeline.applyMGC(to: image, time: now.timeIntervalSince1970)
        }

        // 5b. Denoise eksplisit (M3 — kriteria v5.1 "Fixed Over Denoise"):
        // setelah bokeh/filter, sebelum MGC supaya noise tidak ikut
        // digeser strip-nya. Nilai konservatif (lihat DenoiseSettings).
        // Preview Cinematic melewati denoise full-res (biaya besar,
        // efek visual kecil); rekaman pipeline tetap memakainya —
        // tidak ada lagi degradasi yang mematikannya di tengah rekaman
        // (PERBAIKAN 13 Des 2026, kualitas tetap).
        let denoiseActive = cinematic.denoise.enabled
            && (mode != .cinematic || recordingFrameHandler != nil)
        if denoiseActive {
            image = FilterPipeline.applyDenoise(to: image, settings: cinematic.denoise)
        }

        // 6. Mirror kamera depan (preview olahan): cerminkan horizontal.
        if isFrontCamera, mirrorEnabled {
            let width = image.extent.width
            image = image.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -width, y: 0)
            )
        }

        // 6b. Validasi akhir (10 Des 2026 — layar hitam Cinematic):
        // apa pun yang terjadi di langkah 3–6, JANGAN PERNAH terbitkan
        // gambar yang extent-nya tak berhingga/kosong — MTKView akan
        // menghitung transform NaN dan menampilkan hitam. Jatuh ke
        // frame mentah bila hasil olahan tidak bisa digambar.
        if !Self.isDrawable(image) {
            image = baseImage
        }

        publishFrame(image, at: sampleBuffer)

        // 7. Sink rekaman pipeline (M3): kirim frame olahan ke
        // VideoRecordingPipeline. Rotasi stabilisasi hanya berlaku untuk
        // salinan rekaman ini, bukan preview (preview diputar di level
        // UIView oleh CameraView — supaya tidak dobel rotasi).
        if let recordingFrameHandler {
            var recordingImage = image
            if stabilizationActive, recordingRotationDegrees != 0 {
                // Kamera depan tercermin membalik arah visual koreksi.
                let visualCorrection = isFrontCamera && mirrorEnabled
                    ? -recordingRotationDegrees
                    : recordingRotationDegrees
                let rotated = Self.applyRecordingRotation(
                    to: recordingImage, visualCorrectionDegrees: visualCorrection
                )
                recordingImage = rotated.image
                noteHorizonDiagnostics(
                    rotationDegrees: visualCorrection,
                    cornerScale: rotated.cornerScale,
                    frameSize: rotated.frameSize,
                    resultExtent: recordingImage.extent
                )
            }
            recordingFrameHandler(
                recordingImage, CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            )
        }
    }

    /// Terbitkan satu frame olahan ke preview: simpan sebagai
    /// latestImage, tandai frame pertama, catat waktu frame (untuk
    /// watchdog), dan beri tahu MTKView untuk menggambar ulang.
    /// Dipakai jalur normal dan jalur murah (bypass bokeh). Bila
    /// sebelumnya ada laporan kegagalan watchdog dan bokeh tidak
    /// di-bypass, frame sehat ini menghapus pesan error-nya.
    /// (10 Des 2026 — layar hitam mode Cinematic.)
    private func publishFrame(_ image: CIImage, at sampleBuffer: CMSampleBuffer) {
        latestImage = image
        lastFrameAt = Date()
        if !didPublishFirstFrame {
            didPublishFirstFrame = true
            let box = WeakProcessor(processor: self)
            Task { @MainActor in
                box.processor?.hasProcessedFrame = true
            }
        }
        if failureReported, !bokehBypassed {
            failureReported = false
            publishProcessingError(nil)
        }
        onNewFrame?()
    }

    /// Rotasi koreksi stabilisasi untuk frame rekaman. CIImage y-up:
    /// tanda dibalik dari koreksi visual searah jarum jam. Skala
    /// penutup sudut minimum eksak cos|θ| + max(r, 1/r)·sin|θ|
    /// (r = W/H; untuk potret 9:16 pada 45° itu ≈1,96× — rumus
    /// cos + (9/16)·sin ≈1,11× hanya menutup dua sudut, dua sudut
    /// lain tetap hitam), lalu crop kembali ke rect frame.
    ///
    /// PERBAIKAN 13 Des 2026 (sudut hitam Horizon Lock): extent frame
    /// masuk bisa berorigin bukan nol (hasil `oriented`/bokeh), dan
    /// extent yang sampai ke VideoRecordingPipeline berperilaku
    /// seperti bounding box hasil rotasi — `fitToVideoSize` lalu
    /// meng-fit bbox itu scale-to-fill ke ukuran writer, mengecilkan
    /// konten di bawah 1× (terukur 0,81–0,90× pada rekaman xel) dan
    /// menyisakan sudut hitam besar. Sekarang frame dinormalisasi ke
    /// rect origin-nol dulu, dirotasi+diskala mengelilingi tengahnya,
    /// dan di-crop eksplisit ke rect origin-nol itu, sehingga extent
    /// yang dikirim ke pipeline selalu persis rect frame.
    private static func applyRecordingRotation(
        to image: CIImage, visualCorrectionDegrees: Double
    ) -> (image: CIImage, cornerScale: Double, frameSize: CGSize) {
        let extent = image.extent
        let frameRect = CGRect(origin: .zero, size: extent.size)
        let normalized = image.transformed(by: CGAffineTransform(
            translationX: -extent.origin.x, y: -extent.origin.y
        ))
        let radians = -CGFloat(visualCorrectionDegrees) * .pi / 180
        // Skala penutup eksak rect konten vs rect tujuan lewat rumus
        // bersama (di sini keduanya rect frame 9:16, jadi nilainya
        // sama seperti rumus lama cos + max(r,1/r)·sin — 1,96× pada
        // 45° adalah minimum geometrisnya). Sudutnya sudut tampil
        // terhaluskan, jadi skala berubah sehalus sudutnya.
        let cornerScale = StabilizationEngine.coverScale(
            contentSize: extent.size,
            destinationSize: extent.size,
            rotationDegrees: visualCorrectionDegrees
        )
        let transform = CGAffineTransform(
            translationX: -frameRect.midX, y: -frameRect.midY
        )
            .concatenating(CGAffineTransform(rotationAngle: radians))
            .concatenating(CGAffineTransform(scaleX: cornerScale, y: cornerScale))
            .concatenating(CGAffineTransform(
                translationX: frameRect.midX, y: frameRect.midY
            ))
        // PERBAIKAN 13 Des 2026 (sudut hitam masih ada di v10): crop
        // eksplisit ke rect frame dipertahankan, DAN pipeline kini
        // menolak mengecilkan extent bbox bila crop ini tidak
        // efektif di binary yang jalan (lihat fitToVideoSize) —
        // dua lapis, karena pengukuran video v10 membuktikan satu
        // lapis saja tidak sampai ke hasil rekaman.
        let result = normalized.transformed(by: transform).cropped(to: frameRect)
        return (result, Double(cornerScale), extent.size)
    }

    /// Catat diagnostik rotasi horizon frame rekaman ini dan
    /// publikasikan ter-gate ke MainActor (θ berubah ≥0,1°, skala
    /// berubah, atau extent berubah) — pola WeakProcessor yang sama
    /// seperti histogram/processingError. Antrean pemrosesan saja.
    /// PERBAIKAN 13 Des 2026 (diagnostik sudut hitam Horizon Lock).
    private func noteHorizonDiagnostics(
        rotationDegrees: Double,
        cornerScale: Double,
        frameSize: CGSize,
        resultExtent: CGRect
    ) {
        horizonAppliedCount += 1
        let next = HorizonDiagnostics(
            rotationDegrees: rotationDegrees,
            cornerScale: cornerScale,
            frameWidth: Double(frameSize.width),
            frameHeight: Double(frameSize.height),
            resultExtentWidth: Double(resultExtent.width),
            resultExtentHeight: Double(resultExtent.height),
            appliedCount: horizonAppliedCount
        )
        let last = lastPublishedHorizon
        guard abs(next.rotationDegrees - last.rotationDegrees) >= 0.1
            || abs(next.cornerScale - last.cornerScale) >= 0.001
            || next.frameWidth != last.frameWidth
            || next.frameHeight != last.frameHeight
            || next.resultExtentWidth != last.resultExtentWidth
            || next.resultExtentHeight != last.resultExtentHeight
        else { return }
        lastPublishedHorizon = next
        let box = WeakProcessor(processor: self)
        Task { @MainActor in
            box.processor?.horizonDiagnostics = next
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // Frame dibuang karena antrean sibuk (alwaysDiscardsLateVideoFrames).
        // Bukan error — bokeh/filter memang boleh tertinggal dari preview.
    }
}
