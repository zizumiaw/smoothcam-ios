// VideoRecordingPipeline.swift — Pipeline video AVAssetWriter (M3).
//
// M2: filter/bokeh/MGC hanya tampil di preview + dibakar ke FOTO.
// Ke VIDEO rekaman efek TIDAK dibakar (AVCaptureMovieFileOutput menulis
// frame mentah dari sensor). M3: jalur rekam kedua berbasis AVAssetWriter
// yang menulis frame OLAHAN (bokeh + filter + MGC + denoise + rotasi
// stabilisasi) + audio mikrofon.
//
// ALUR:
//   AVCaptureVideoDataOutput → VideoFrameProcessor (olahan, sama seperti
//   preview) → recordingFrameHandler → appendProcessedFrame (render
//   CIImage → CVPixelBuffer → AVAssetWriterInputPixelBufferAdaptor)
//   + AVCaptureAudioDataOutput → audio input (AAC).
//
// JALUR LAMA TETAP: AVCaptureMovieFileOutput tetap jadi jalur rekam untuk
// mode tanpa efek DAN fallback bila pipeline gagal start (lihat
// CaptureEngine.startRecording). Setelah pipeline start, fallback
// MovieFileOutput di tengah rekaman TIDAK mungkin (movie output tidak
// sedang merekam) — jadi degradasi dilakukan in-place (lihat bawah),
// dan bila writer gagal total, rekaman itu gagal dengan pesan jujur
// (bukan file setengah jadi yang diam-diam disimpan).
//
// TARGET & FALLBACK ADAPTIF (target tetap 4K/60):
//   - Level penuh: semua efek + denoise, frame rate penuh.
//   - Bila >10% frame terbuang dalam jendela 60 frame → level 1: lewati
//     denoise dulu (callback onDegradeToNoDenoise → processor).
//   - Bila masih >10% terbuang → level 2: tulis setengah frame rate
//     (tiap frame ke-2) dengan timestamp capture asli — durasi tetap
//     benar, gerakan sedikit kurang halus, tapi rekaman tidak putus.
//   - Angka fps pipeline nyata di iPhone BELUM diukur — level degradasi
//     + statistik (framesReceived/Appended/Dropped) dicatat di
//     CaptureSession/review supaya bisa dibaca, bukan ditebak.
//
// SLOW-MO: file 240 fps harus diputar lambat. Writer memakai timestamp
// sintetis (frame ke-n → n/30 dtk) supaya file berdurasi 8× waktu rekam
// dan diputar 30 fps = gerak lambat. Audio TIDAK direkam di jalur ini
// (audio real-time tidak bisa diregang 8× tanpa pitch-shift) — Slo-Mo
// via MovieFileOutput (tanpa efek) tetap merekam audio seperti M2.
//
// TIME-LAPSE: pipeline TIDAK dipakai (2 fps, tanpa audio — keputusan M2,
// tidak diubah).
//
// CATATAN: frame olahan sudah berorientasi potret (VideoFrameProcessor
// mengorientasikan CIImage), jadi writer menulis dimensi potret langsung
// tanpa transform rotasi. Bila extent frame pertama berbeda dari ukuran
// yang diharapkan (mis. format berubah), frame di-fit scale-to-fill +
// center-crop ke ukuran writer, bukan gagal.

import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Statistik pipeline satu rekaman (dibaca ReviewSheet lewat ReviewItem).
struct VideoPipelineStats: Equatable {
    var framesReceived: Int = 0
    var framesAppended: Int = 0
    var framesDropped: Int = 0
    var degradationLevel: VideoRecordingPipeline.DegradationLevel = .full
    /// Alasan fallback/gagal, bila ada (ditampilkan di UI, bukan disembunyi).
    var fallbackReason: String?
    // PERBAIKAN 13 Des 2026 (sudut hitam Horizon Lock, diagnostik):
    // geometri frame terakhir yang ditulis writer — untuk layar
    // Diagnostik membuktikan jalur fit mana yang benar-benar jalan.
    /// Mode fit terakhir: "identity" / "aspectFill" / "bboxNoShrink".
    var lastFitMode: String = "-"
    /// Extent frame masuk terakhir (sebelum fit), piksel.
    var lastExtentWidth: Double = 0
    var lastExtentHeight: Double = 0
    /// Skala yang diterapkan fit terakhir (1 = tanpa skala).
    var lastFitScale: Double = 1
    /// Ukuran writer (rect render), piksel.
    var videoWidth: Double = 0
    var videoHeight: Double = 0
}

/// Pembungkus Sendable untuk nilai callback — membawa closure non-Sendable
/// dari antrean pipeline ke MainActor tanpa melanggar aturan pengiriman
/// Swift 6. Polanya sama seperti SessionBox / WeakBokeh: @unchecked karena
/// isi kotak hanya dipakai di MainActor (di dalam DispatchQueue.main.async).
private final class SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Pipeline rekam video berbasis AVAssetWriter. BUKAN @MainActor —
// append dipanggil dari antrean pemrosesan; semua interaksi writer
// diserialkan di antrean pipeline sendiri.
final class VideoRecordingPipeline: NSObject {
    /// Tingkat degradasi adaptif (lihat header).
    enum DegradationLevel: String, Equatable {
        /// Semua efek, frame rate penuh.
        case full
        /// Denoise dilewati (biaya per-frame yang paling aman dilepas).
        case noDenoise
        /// Tulis setengah frame rate (tiap frame ke-2).
        case halfFrameRate
    }

    // MARK: - Callback ke CaptureEngine

    /// Dipanggil saat degradasi mencapai level noDenoise — CaptureEngine
    /// mematikan denoise di processor untuk frame berikutnya.
    var onDegradeToNoDenoise: (() -> Void)?
    /// Dipanggil saat writer gagal total di tengah rekaman (file batal).
    var onWriterFailed: ((String) -> Void)?

    // MARK: - State (hanya disentuh di antrean pipeline, kecuali start/finish)

    private let statsLock = NSLock()
    private var _stats = VideoPipelineStats()
    /// Snapshot statistik aman dibaca dari MainActor.
    var stats: VideoPipelineStats {
        get { statsLock.withLock { _stats } }
        set { statsLock.withLock { _stats = newValue } }
    }
    private(set) var isActive = false
    /// Gerbang latest-wins: satu frame render writer pada satu waktu.
    private let inFlightLock = NSLock()
    private var frameInFlight = false
    private var droppedBeforeQueue = 0

    private let pipelineQueue = DispatchQueue(
        label: "com.xel.liquidcam.video-pipeline", qos: .userInitiated
    )
    /// Antrean delegate audio (AVCaptureAudioDataOutput).
    let audioQueue = DispatchQueue(
        label: "com.xel.liquidcam.video-pipeline-audio", qos: .userInitiated
    )
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?

    private var videoSize: CGSize = .zero
    private var retimeForSlowMotion = false
    private var writerSessionStarted = false
    private var appendedFrameIndex = 0
    private var firstFrameTime: CMTime = .zero

    // Jendela drop adaptif: 60 frame terakhir.
    private var windowReceived = 0
    private var windowDropped = 0
    private static let degradationWindow = 60
    private static let degradationDropThreshold = 6  // >10% terbuang

    // MARK: - Start / finish

    /// Buat writer + input. Mengembalikan false bila writer tidak bisa
    /// dibuat/start — pemanggil (CaptureEngine) lalu memakai fallback
    /// AVCaptureMovieFileOutput. `videoSize` = dimensi POTRET frame olahan
    /// (mis. 2160×3840 untuk sensor 4K), `fps` = fps sesi.
    func start(
        url: URL,
        videoSize: CGSize,
        fps: Double,
        retimeForSlowMotion: Bool,
        includeAudio: Bool
    ) -> Bool {
        self.videoSize = videoSize
        self.retimeForSlowMotion = retimeForSlowMotion
        outputURL = url
        stats = VideoPipelineStats()
        writerSessionStarted = false
        appendedFrameIndex = 0
        windowReceived = 0
        windowDropped = 0

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        } catch {
            stats.fallbackReason = "AVAssetWriter gagal dibuat: \(error.localizedDescription)"
            return false
        }

        let bitrate = Self.bitrate(forWidth: Int(videoSize.width))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(videoSize.width),
            AVVideoHeightKey: Int(videoSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(max(fps, 1)),
            ],
        ]
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: videoSettings
        )
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            stats.fallbackReason = "Input video AVAssetWriter ditolak perangkat."
            return false
        }
        writer.add(videoInput)
        self.videoInput = videoInput

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(videoSize.width),
                kCVPixelBufferHeightKey as String: Int(videoSize.height),
            ]
        )
        pixelBufferAdaptor = adaptor

        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
            ]
            let audioInput = AVAssetWriterInput(
                mediaType: .audio, outputSettings: audioSettings
            )
            audioInput.expectsMediaDataInRealTime = true
            if writer.canAdd(audioInput) {
                writer.add(audioInput)
                self.audioInput = audioInput
            }
            // Bila audio input ditolak: rekam video tanpa audio (bukan gagal
            // total) — dicatat di stats supaya terlihat di review.
            else {
                stats.fallbackReason = "Input audio ditolak — video tanpa audio."
            }
        }

        guard writer.startWriting() else {
            stats.fallbackReason =
                "AVAssetWriter gagal start: \(writer.error?.localizedDescription ?? "tidak diketahui")"
            return false
        }
        self.writer = writer
        isActive = true
        return true
    }

    /// Selesaikan writer. Completion dipanggil di main actor dengan URL
    /// file bila berhasil, nil bila gagal (pemanggil menghapus file temp).
    /// Catatan: bila stop ditekan sebelum frame pertama sempat ditulis
    /// (writer session belum start), finishWriting bisa gagal — pemanggil
    /// menampilkan toast, bukan file kosong yang diam-diam disimpan.
    func finish(completion: @escaping (URL?) -> Void) {
        isActive = false
        pipelineQueue.async { [weak self] in
            guard let self, let writer = self.writer else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            let url = self.outputURL
            writer.finishWriting {
                let success = writer.status == .completed
                DispatchQueue.main.async {
                    completion(success ? url : nil)
                }
            }
        }
    }

    /// Batalkan rekaman pipeline (mis. pengguna keluar mendadak).
    func cancel() {
        isActive = false
        pipelineQueue.async { [weak self] in
            self?.writer?.cancelWriting()
            self?.writer = nil
        }
    }

    // MARK: - Append frame olahan

    /// Tulis satu frame olahan (CIImage potret dari VideoFrameProcessor).
    /// Dipanggil dari antrean pemrosesan; pekerjaan writer diserialkan di
    /// antrean pipeline. Frame yang datang saat input belum siap DIBUANG
    /// (dihitung, bukan di-antre tanpa batas — antrean menumpuk = lag).
    func appendProcessedFrame(_ image: CIImage, at presentationTime: CMTime) {
        // PERBAIKAN 13 Des 2026: jangan antre tanpa batas bila render
        // writer lebih lambat dari frame masuk — frame terbaru menang,
        // yang datang saat sibuk dibuang dan dihitung.
        let accepted = inFlightLock.withLock { () -> Bool in
            if frameInFlight {
                droppedBeforeQueue += 1
                return false
            }
            frameInFlight = true
            return true
        }
        guard accepted else { return }
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.inFlightLock.withLock { self.frameInFlight = false }
            }
            let dropped = self.inFlightLock.withLock { () -> Int in
                let value = self.droppedBeforeQueue
                self.droppedBeforeQueue = 0
                return value
            }
            if dropped > 0 {
                self.stats.framesReceived += dropped
                self.stats.framesDropped += dropped
                self.windowReceived += dropped
                self.windowDropped += dropped
            }
            self.appendFrameOnQueue(image, at: presentationTime)
        }
    }

    private func appendFrameOnQueue(_ image: CIImage, at presentationTime: CMTime) {
        guard let writer, let videoInput, let adaptor = pixelBufferAdaptor,
              isActive else {
            stats.framesDropped += 1
            noteDrop()
            return
        }
        guard writer.status == .writing else {
            stats.framesDropped += 1
            noteDrop()
            return
        }
        stats.framesReceived += 1
        windowReceived += 1

        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): jangan
        // beri writer frame yang extent-nya tak berhingga/kosong
        // (mis. hasil blend bokeh yang tidak di-crop — lihat
        // BokehEngine). fitToVideoSize menghitung skala dari extent
        // begitu (0/NaN) dan render ke pixel buffer gagal / merusak
        // writer. Buang frame ini saja dan hitung sebagai drop —
        // processor sudah jatuh ke frame mentah yang valid.
        let extent = image.extent
        guard !extent.isNull, !extent.isInfinite,
              extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else {
            stats.framesDropped += 1
            noteDrop()
            return
        }

        // Level halfFrameRate: tulis tiap frame ke-2 saja.
        if stats.degradationLevel == .halfFrameRate, stats.framesReceived % 2 == 0 {
            stats.framesDropped += 1
            noteDrop()
            return
        }

        // Timestamp: Slo-Mo = sintetis (n/30 dtk → putar lambat);
        // normal = timestamp capture asli.
        let timestamp: CMTime
        if retimeForSlowMotion {
            timestamp = CMTime(value: CMTimeValue(appendedFrameIndex * 20), timescale: 600)
        } else {
            timestamp = presentationTime
        }
        if !writerSessionStarted {
            writer.startSession(atSourceTime: timestamp)
            firstFrameTime = timestamp
            writerSessionStarted = true
        }

        guard videoInput.isReadyForMoreMediaData else {
            stats.framesDropped += 1
            noteDrop()
            return
        }

        let fitted = fitToVideoSize(image)
        guard let buffer = makePixelBuffer(for: fitted) else {
            stats.framesDropped += 1
            noteDrop()
            return
        }
        // PERBAIKAN 13 Des 2026 (sudut hitam Horizon Lock): render
        // dengan bounds eksplisit rect writer origin-nol. Varian
        // render(_:to:) tanpa bounds menyerahkan region render ke
        // extent gambar — bila extent itu bounding box rotasi /
        // berorigin bukan nol, frame ter-fit mengecil dan sudutnya
        // hitam. Bounds eksplisit membuat region render selalu persis
        // rect frame writer.
        ciContext.render(
            fitted,
            to: buffer,
            bounds: CGRect(origin: .zero, size: videoSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        if adaptor.append(buffer, withPresentationTime: timestamp) {
            stats.framesAppended += 1
            appendedFrameIndex += 1
        } else {
            stats.framesDropped += 1
            noteDrop()
            checkWriterFailed()
        }
        maybeDegrade()
    }

    // MARK: - Degradasi adaptif

    /// Jendela 60 frame: >10% terbuang → naik satu tingkat degradasi.
    private func maybeDegrade() {
        guard windowReceived >= Self.degradationWindow else { return }
        let dropped = windowDropped
        windowReceived = 0
        windowDropped = 0
        guard dropped > Self.degradationDropThreshold else { return }
        switch stats.degradationLevel {
        case .full:
            stats.degradationLevel = .noDenoise
            // Jangan tangkap self: self terisolasi ke antrean pipeline,
            // mengirimnya ke main actor = data race (Swift 6). Callback-nya
            // pun task-isolated — bungkus di kotak Sendable (pola SessionBox)
            // supaya boleh dikirim ke DispatchQueue.main.
            if let callback = onDegradeToNoDenoise {
                let box = SendableBox(callback)
                DispatchQueue.main.async { box.value() }
            }
        case .noDenoise:
            stats.degradationLevel = .halfFrameRate
        case .halfFrameRate:
            break  // tingkat terakhir — tetap rekam, jangan putus
        }
    }

    private func noteDrop() {
        windowDropped += 1
    }

    private func checkWriterFailed() {
        guard let writer, writer.status == .failed else { return }
        let reason = writer.error?.localizedDescription ?? "writer gagal tanpa pesan"
        stats.fallbackReason = "Pipeline gagal di tengah rekaman: \(reason)"
        isActive = false
        if let callback = onWriterFailed {
            let box = SendableBox(callback)
            DispatchQueue.main.async { box.value(reason) }
        }
    }

    // MARK: - Util

    /// Bitrate awal per lebar frame (titik awal — ukur di perangkat).
    /// 4K ≈ 45 Mbps, 1080p ≈ 20 Mbps, di bawah itu ≈ 8 Mbps.
    private static func bitrate(forWidth width: Int) -> Int {
        if width >= 3840 { return 45_000_000 }
        if width >= 1920 { return 20_000_000 }
        return 8_000_000
    }

    /// Fit frame ke ukuran writer. Bila ukuran sudah sama DAN origin
    /// nol, kembalikan apa adanya (nol biaya).
    ///
    /// PERBAIKAN 13 Des 2026 (sudut hitam Horizon Lock): guard lama
    /// hanya membandingkan ukuran — frame seukuran writer tetapi
    /// berorigin bukan nol (hasil `oriented`/rotasi) lolos apa adanya
    /// dan region render-nya bergeser/mengecil. Sekarang origin bukan
    /// nol dinormalisasi ke origin-nol, dan jalur fit umum di bawah
    /// juga selalu menghasilkan extent rect writer origin-nol.
    ///
    /// PERBAIKAN 13 Des 2026 (sudut hitam MASIH ADA di v10 — penegakan
    /// di titik render terakhir): pengukuran video rekaman v10 xel
    /// menunjukkan skala konten efektif persis model lama
    /// max(W/Wbbox, H/Hbbox) (selisih ≤0,01 di 8 titik θ=21–161°),
    /// artinya extent yang sampai ke sini masih bounding box hasil
    /// rotasi dan scale-to-fill di bawah MENGECILKAN konten,
    /// membatalkan skala penutup sudut processor persis sebesar
    /// faktor fit-nya. Jadi fit TIDAK BOLEH mengecilkan extent yang
    /// aspeknya tidak sama dengan aspek writer: extent begitu adalah
    /// bbox rotasi (konten di dalamnya sudah diskala penutup sudut
    /// ≥1× mengelilingi tengahnya), bukan frame utuh beresolusi lain.
    /// Untuk extent itu: pusatkan tengah extent ke tengah writer
    /// TANPA skala turun (skala ≥1 hanya bila extent lebih kecil dari
    /// writer di suatu sisi, mis. frame landscape), lalu crop ke
    /// rect writer — konten tetap pada skala penutupnya dan menutup
    /// keempat sudut frame. Scale-to-fill biasa hanya untuk extent
    /// se-aspek writer (beda resolusi murni, mis. frame 4K → writer
    /// 1080p), yang memang harus diskala uniform dan tetap menutup.
    private func fitToVideoSize(_ image: CIImage) -> CIImage {
        let extent = image.extent
        stats.lastExtentWidth = Double(extent.width)
        stats.lastExtentHeight = Double(extent.height)
        stats.videoWidth = Double(videoSize.width)
        stats.videoHeight = Double(videoSize.height)
        if extent.width == videoSize.width, extent.height == videoSize.height {
            stats.lastFitMode = "identity"
            stats.lastFitScale = 1
            guard extent.origin != .zero else { return image }
            return image.transformed(by: CGAffineTransform(
                translationX: -extent.origin.x, y: -extent.origin.y
            )).cropped(to: CGRect(origin: .zero, size: videoSize))
        }
        let extentAspect = extent.width / extent.height
        let videoAspect = videoSize.width / videoSize.height
        let scale: CGFloat
        if abs(extentAspect - videoAspect) <= 0.01 * videoAspect {
            // Beda resolusi murni: scale-to-fill uniform, tetap menutup.
            stats.lastFitMode = "aspectFill"
            scale = max(
                videoSize.width / extent.width, videoSize.height / extent.height
            )
        } else {
            // Bbox rotasi bocor ke pipeline: JANGAN mengecilkan —
            // itu yang membatalkan skala penutup sudut (lihat atas).
            stats.lastFitMode = "bboxNoShrink"
            scale = max(
                1,
                videoSize.width / extent.width,
                videoSize.height / extent.height
            )
        }
        stats.lastFitScale = Double(scale)
        let scaled = image.transformed(by: CGAffineTransform(
            translationX: -extent.midX, y: -extent.midY
        ).concatenating(CGAffineTransform(scaleX: scale, y: scale))
        .concatenating(CGAffineTransform(
            translationX: videoSize.width / 2, y: videoSize.height / 2
        )))
        return scaled.cropped(to: CGRect(origin: .zero, size: videoSize))
    }

    /// Pixel buffer dari pool adaptor (bila ada), else dibuat baru.
    private func makePixelBuffer(for image: CIImage) -> CVPixelBuffer? {
        let width = Int(videoSize.width)
        let height = Int(videoSize.height)
        if let pool = pixelBufferAdaptor?.pixelBufferPool {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard status == kCVReturnSuccess, let buffer else { return nil }
            return buffer
        }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, nil, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        return buffer
    }
}

// MARK: - AVCaptureAudioDataOutputSampleBufferDelegate (mikrofon)

extension VideoRecordingPipeline: AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        pipelineQueue.async { [weak self] in
            guard let self, self.isActive,
                  let writer = self.writer,
                  let audioInput = self.audioInput,
                  writer.status == .writing,
                  self.writerSessionStarted,
                  audioInput.isReadyForMoreMediaData else { return }
            audioInput.append(sampleBuffer)
        }
    }
}
