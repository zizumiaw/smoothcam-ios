// BokehEngine.swift — Mode Cinematic (S04): bokeh real-time f/1.4–f/16.0
// + tap rack focus + face tracking + mesin AI/Lite.
//
// Padanan iOS untuk TensorFlow Lite Android: Vision person segmentation
// (VNGeneratePersonSegmentationRequest) + face rectangles
// (VNDetectFaceRectanglesRequest). Depth Core ML tidak dibundel sebagai
// model terpisah di M2 — segmentasi orang + blur bermasker sudah memberi
// bokeh latar; depth model adalah pekerjaan M3 bila dibutuhkan.
//
// KEJUJURAN PENGUKURAN (arsitektur "The parts that bite" #1): TIDAK ada
// klaim "real-time 4K/60" di sini. Engine ini MENGUKUR fps pemrosesan
// nyata (rolling average) dan MENURUNKAN resolusi segmentasi secara
// adaptif bila fps di bawah target — angka fps + resolusi aktif dipublikasi
// ke UI (panel Cinematic) supaya bisa dibaca di perangkat, bukan ditebak.
// Segmentasi TIDAK pernah jalan di 4K penuh: input di-downscale dulu,
// matte di-upscale kembali (mitigasi arsitektur).
//
// CONCURRENCY: kelas ini BUKAN @MainActor — process() jalan di antrean
// serial VideoFrameProcessor (satu-satunya pemanggil), jadi state internal
// aman tanpa lock. Nilai @Published hanya ditulis lewat Task MainActor.

import CoreImage
import CoreVideo
import Foundation
import Vision

/// Mesin bokeh sinematik. Satu instance dipakai CaptureEngine untuk
/// preview (via VideoFrameProcessor) dan untuk foto (applyToStill).
/// Referensi lemah Sendable ke BokehEngine — untuk memublikasikan nilai
/// @Published ke MainActor tanpa menangkap `self` yang task-isolated
/// (Swift 6 menolak `Task { @MainActor [weak self] }` dari konteks task,
/// karena self dikirim melintasi domain isolasi). @unchecked karena semua
/// akses properti @Published terjadi di dalam Task @MainActor.
private struct WeakBokeh: @unchecked Sendable {
    weak var engine: BokehEngine?
}

final class BokehEngine: NSObject, ObservableObject {
    // MARK: - Pengukuran (dipublikasi ke UI — jujur, bukan klaim)

    /// FPS pemrosesan bokeh yang terukur. Nil = masih mengukur (panel
    /// menampilkan "mengukur…", bukan "0 fps" yang ambigu).
    @Published private(set) var measuredFPS: Double?
    /// Sisi panjang input segmentasi aktif (px). Turun adaptif bila fps rendah.
    @Published private(set) var segmentationLongSide: Int = 960
    /// True bila resolusi sudah diturunkan dari awal karena fps rendah.
    @Published private(set) var isDegraded: Bool = false
    /// Kotak wajah terdeteksi (koordinat ternormalisasi 0–1, origin kiri-atas
    /// setelah konversi dari koordinat Vision) — untuk overlay FocusTarget.
    @Published private(set) var faceRects: [CGRect] = []
    /// True bila frame terakhir gagal diproses (mis. Vision error).
    @Published private(set) var lastError: String?
    /// Jumlah pergantian lensa yang berhasil mempertahankan face tracking
    /// (M3 — lihat noteLensSwitch). Dipublikasi untuk diagnostik.
    @Published private(set) var preservedLensSwitches: Int = 0
    /// True saat pergantian lensa sedang berlangsung: resetMeasurement()
    /// TIDAK boleh menghapus faceRects selama flag ini nyala (M3).
    private var preserveFacesAcrossLensSwitch = false

    /// Cache nilai terakhir yang dipublikasi ke MainActor (PERBAIKAN 11 Des
    /// 2026, v6 "semua menu tidak bisa ditekan"): process() jalan di
    /// antrean serial processor (bukan MainActor), jadi cache ini hanya
    /// dibaca/ditulis dari antrean itu — dipakai untuk meng-gate hop
    /// MainActor supaya @Published tidak dipublikasi tiap frame dan
    /// menginvalidasi seluruh CameraView 30–60x/dtk.
    private var lastPublishedFPS: Double?
    private var lastPublishedError: String?
    private var lastPublishedFaceRects: [CGRect] = []

    // MARK: - Tuning adaptif (angka awal — WAJIB divalidasi di perangkat)

    /// Target fps pemrosesan bokeh. Di bawah ini → turun resolusi.
    static let targetFPS: Double = 24
    /// Di atas ini selama 5 detik → coba naik resolusi lagi.
    static let recoverFPS: Double = 28
    /// Sisi panjang segmentasi per tingkat (AI mulai 960 = 540×960 pada
    /// potret 9:16, Lite mulai 720). Versi lama memakai lebar 720 =
    /// 720×1280, jauh lebih berat dari label "720p"-nya.
    static let resolutionSteps = [960, 720, 540, 360]

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    /// State internal — HANYA disentuh dari antrean pemrosesan (satu antrean).
    private var frameTimes: [Date] = []
    private var currentLongSide = 960
    private var lastFaceDetection = Date.distantPast
    private var belowTargetSince: Date?
    private var aboveRecoverSince: Date?
    private var resetRequested = true
    private let resetLock = NSLock()
    private var initialLongSide = 960

    // MARK: - Aperture → blur

    /// Petakan f-stop ke radius blur (px, pada gambar 1080p).
    /// Logaritmik: f/1.4 = blur penuh, f/16 = nyaris tajam.
    /// Radius maks 28 px — angka awal, di-tune dari hasil visual di perangkat.
    static func blurRadius(forAperture f: Double, maxRadius: CGFloat = 28) -> CGFloat {
        let clamped = min(max(f, 1.4), 16.0)
        let ratio = log(16.0 / clamped) / log(16.0 / 1.4)
        return maxRadius * CGFloat(ratio)
    }

    // MARK: - Proses frame video (dipanggil VideoFrameProcessor)

    /// Terapkan bokeh ke pixel buffer. Mengembalikan CIImage hasil
    /// atau nil bila gagal. `orientation` = orientasi gambar untuk Vision
    /// (potret belakang = .right). Pengaturan dilewat sebagai parameter
    /// supaya tidak ada race dengan UI yang mengubahnya.
    nonisolated func process(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        apertureF: Double,
        engine: EngineTier,
        faceTrackingEnabled: Bool
    ) -> CIImage? {
        let start = Date()
        defer { recordFrameTime(start, engine: engine) }

        if consumeResetRequest() {
            initialLongSide = engine == .ai ? 960 : 720
            currentLongSide = initialLongSide
            frameTimes.removeAll()
            belowTargetSince = nil
            aboveRecoverSince = nil
            lastPublishedFPS = nil
            publish(longSide: currentLongSide, degraded: false, fps: nil)
        }

        // Orientasi dulu: segmentasi jalan pada gambar yang SUDAH
        // diorientasikan (potret), supaya mask sejajar dengan gambar
        // hasil — bukan pada buffer mentah landscape.
        let source = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)

        // 1. Downscale input ke resolusi segmentasi aktif (sisi panjang).
        let sourceLongSide = max(source.extent.width, source.extent.height)
        let scale = CGFloat(currentLongSide) / sourceLongSide
        let small = source.transformed(
            by: CGAffineTransform(scaleX: scale, y: scale)
        )
        guard let smallBuffer = renderToPixelBuffer(small) else {
            publishError("Gagal menyiapkan frame untuk segmentasi.")
            return nil
        }

        // 2. Person segmentation (Vision). Gambar sudah terorientasi,
        //    jadi handler memakai orientasi .up.
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = engine == .ai && currentLongSide > 720 ? .balanced : .fast
        let handler = VNImageRequestHandler(
            cvPixelBuffer: smallBuffer,
            orientation: .up,
            options: [:]
        )
        do {
            try handler.perform([request])
        } catch {
            publishError("Segmentasi gagal: \(error.localizedDescription)")
            return nil
        }
        guard let observation = request.results?.first as? VNPixelBufferObservation else {
            publishError("Segmentasi tidak mengembalikan mask.")
            return nil
        }

        // 3. Komposit: latar blur + subjek tajam via mask orang.
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): JANGAN
        // biarkan gambar hasil blur punya extent TAK BERHINGGA.
        // `clampedToExtent()` membuat extent tak berhingga; bila gambar
        // itu masuk sebagai background CIBlendWithMask, output blend ikut
        // tak berhingga — lalu ProcessedPreviewView menghitung skala dari
        // extent tak berhingga (skala 0, lebar NaN) dan tidak ada satu
        // piksel pun yang tergambar: preview hitam total sejak frame
        // pertama. Jadi blur selalu di-crop kembali ke extent sumber,
        // dan hasil blend pun di-crop ke extent sumber.
        // Blur jalan di setengah resolusi (sigma ikut diskala) supaya
        // iPhone 12 tidak kewalahan blur 4K penuh tiap frame — latar
        // yang di-blur tidak butuh ketajaman penuh.
        let rawMask = CIImage(cvPixelBuffer: observation.pixelBuffer)
        let mask = rawMask.transformed(by: CGAffineTransform(
            scaleX: source.extent.width / rawMask.extent.width,
            y: source.extent.height / rawMask.extent.height
        ))
        let radius = Self.blurRadius(forAperture: apertureF)
        let blurScale: CGFloat = 0.5
        let blurredSmall = source
            .transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius) * blurScale)
        let blurred = blurredSmall
            .transformed(by: CGAffineTransform(scaleX: 1 / blurScale, y: 1 / blurScale))
            .cropped(to: source.extent)
        let blended = Self.blendForeground(source, background: blurred, mask: mask)
            .cropped(to: source.extent)

        // 4. Face tracking (di-throttle: maks 1x per 250 ms, antrean sama).
        if faceTrackingEnabled,
           Date().timeIntervalSince(lastFaceDetection) > 0.25 {
            lastFaceDetection = Date()
            detectFaces(in: smallBuffer)
        }
        publishError(nil)
        return blended
    }

    /// Bokeh untuk foto (still image) — dipakai mode Portrait & Cinematic
    /// saat menyimpan jepretan. Sinkron; panggil dari background task.
    nonisolated func applyToStill(image: CIImage, apertureF: Double) -> CIImage {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return image
        }
        guard let observation = request.results?.first as? VNPixelBufferObservation else {
            return image
        }
        let rawMask = CIImage(cvPixelBuffer: observation.pixelBuffer)
        let mask = rawMask.transformed(by: CGAffineTransform(
            scaleX: image.extent.width / rawMask.extent.width,
            y: image.extent.height / rawMask.extent.height
        ))
        let radius = Self.blurRadius(forAperture: apertureF)
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): crop hasil
        // blur + hasil blend ke extent gambar asli — `clampedToExtent()`
        // membuat extent tak berhingga dan CIBlendWithMask mewarisinya,
        // sehingga preview MTKView menghitung transform NaN dan hitam.
        // Lihat catatan yang sama di process() di atas.
        let blurred = image.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius))
            .cropped(to: image.extent)
        return Self.blendForeground(image, background: blurred, mask: mask)
            .cropped(to: image.extent)
    }

    /// Minta reset pengukuran (dipanggil saat masuk mode Cinematic /
    /// mesin diganti). Reset internal terjadi di process() berikutnya.
    /// M3: selama pergantian lensa berlangsung (preserveFacesAcrossLensSwitch),
    /// faceRects TIDAK dihapus — itu inti should-have "face tracking tetap
    /// aktif saat ganti lensa".
    func resetMeasurement() {
        resetLock.lock()
        resetRequested = true
        resetLock.unlock()
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            guard let engine = box.engine else { return }
            if !engine.preserveFacesAcrossLensSwitch {
                engine.faceRects = []
            }
            engine.lastError = nil
        }
    }

    // MARK: - Face tracking lintas ganti lensa (M3)

    /// Dipanggil CaptureEngine SEBELUM ganti lensa: lindungi faceRects
    /// dari reset selama rekonfigurasi sesi. Tracker (instance ini) tidak
    /// dibuat ulang saat ganti lensa — yang dijaga di sini adalah agar
    /// tidak ada reset yang menghapus kotak wajah di tengah jalan.
    func noteLensSwitch() {
        preserveFacesAcrossLensSwitch = true
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            guard let engine = box.engine else { return }
            engine.preservedLensSwitches += 1
        }
    }

    /// Dipanggil CaptureEngine SETELAH ganti lensa selesai (perangkat baru
    /// sudah aktif + rack focus diterapkan ulang): buka lagi perlindungan,
    /// deteksi wajah normal berlanjut dari frame berikutnya.
    func lensSwitchCompleted() {
        preserveFacesAcrossLensSwitch = false
    }

    // MARK: - Face tracking

    private func detectFaces(in pixelBuffer: CVPixelBuffer) {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: .up,
            options: [:]
        )
        do {
            try handler.perform([request])
        } catch {
            return
        }
        let rects = (request.results ?? []).map { observation -> CGRect in
            // Vision: origin kiri-bawah. UI: origin kiri-atas.
            let box = observation.boundingBox
            return CGRect(
                x: box.minX,
                y: 1 - box.maxY,
                width: box.width,
                height: box.height
            )
        }
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // detectFaces jalan tiap 150 ms — hanya hop ke MainActor bila
        // kotak wajahnya benar-benar berubah (termasuk kosong → ada).
        guard rects != lastPublishedFaceRects else { return }
        lastPublishedFaceRects = rects
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.faceRects = rects
        }
    }

    // MARK: - Komposit

    /// CIBlendWithMask: mask putih = foreground (subjek) tajam,
    /// mask hitam = background blur.
    nonisolated static func blendForeground(
        _ foreground: CIImage, background: CIImage, mask: CIImage
    ) -> CIImage {
        guard let filter = CIFilter(name: "CIBlendWithMask") else { return foreground }
        filter.setValue(foreground, forKey: kCIInputImageKey)
        filter.setValue(background, forKey: "inputBackgroundImage")
        filter.setValue(mask, forKey: "inputMaskImage")
        return filter.outputImage ?? foreground
    }

    // MARK: - FPS adaptif

    private func recordFrameTime(_ start: Date, engine: EngineTier) {
        let now = Date()
        frameTimes.append(now)
        frameTimes.removeAll { now.timeIntervalSince($0) > 3 }
        // PERBAIKAN 13 Des 2026 (panel selamanya "0 fps"): versi lama
        // menuntut 10 frame selesai dalam 2 detik sebelum FPS/adaptasi
        // dievaluasi — di bawah ±4,5 fps keduanya mati total dan
        // resolusi tidak pernah turun. Sekarang FPS dihitung dari
        // minimal 2 frame dan adaptasi berbasis waktu berlalu.
        guard frameTimes.count >= 2,
              let first = frameTimes.first else { return }
        let span = now.timeIntervalSince(first)
        guard span > 0 else { return }
        let fps = Double(frameTimes.count - 1) / span

        let steps = Self.resolutionSteps
        guard let index = steps.firstIndex(of: currentLongSide) else { return }

        if fps < Self.targetFPS {
            aboveRecoverSince = nil
            if belowTargetSince == nil { belowTargetSince = now }
            if let since = belowTargetSince,
               now.timeIntervalSince(since) > 1.5,
               index + 1 < steps.count {
                currentLongSide = steps[index + 1]
                belowTargetSince = nil
                publish(
                    longSide: currentLongSide,
                    degraded: currentLongSide != initialLongSide,
                    fps: fps
                )
            } else {
                publishFPS(fps)
            }
        } else {
            belowTargetSince = nil
            if fps > Self.recoverFPS, index > 0,
               steps[index - 1] <= initialLongSide {
                if aboveRecoverSince == nil { aboveRecoverSince = now }
                if let since = aboveRecoverSince,
                   now.timeIntervalSince(since) > 5 {
                    currentLongSide = steps[index - 1]
                    aboveRecoverSince = nil
                    publish(
                        longSide: currentLongSide,
                        degraded: currentLongSide != initialLongSide,
                        fps: fps
                    )
                } else {
                    publishFPS(fps)
                }
            } else {
                aboveRecoverSince = nil
                publishFPS(fps)
            }
        }
    }

    private func consumeResetRequest() -> Bool {
        resetLock.lock()
        defer { resetLock.unlock() }
        let requested = resetRequested
        resetRequested = false
        return requested
    }

    // MARK: - Publikasi ke MainActor

    private func publish(longSide: Int, degraded: Bool, fps: Double?) {
        lastPublishedFPS = fps
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.segmentationLongSide = longSide
            box.engine?.isDegraded = degraded
            box.engine?.measuredFPS = fps
        }
    }

    private func publishFPS(_ fps: Double) {
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // dipanggil tiap frame — hanya hop ke MainActor bila fps berubah
        // ≥0,5 (panel Cinematic menampilkan 1 desimal, jadi selisih ini
        // tidak terlihat).
        if let lastPublishedFPS, abs(fps - lastPublishedFPS) < 0.5 { return }
        lastPublishedFPS = fps
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.measuredFPS = fps
        }
    }

    private func publishError(_ message: String?) {
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // process() memanggil publishError(nil) tiap frame sukses —
        // hanya hop bila pesannya benar-benar berubah.
        guard message != lastPublishedError else { return }
        lastPublishedError = message
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.lastError = message
        }
    }

    // MARK: - Util

    private func renderToPixelBuffer(_ image: CIImage) -> CVPixelBuffer? {
        let width = Int(image.extent.width)
        let height = Int(image.extent.height)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, nil, &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else { return nil }
        ciContext.render(image, to: pixelBuffer)
        return pixelBuffer
    }
}
