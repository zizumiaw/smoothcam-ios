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
    /// Mask frame sebelumnya (sudah dihaluskan temporal) untuk meredam
    /// flicker tepi. Hanya disentuh dari antrean pemrosesan.
    /// PERBAIKAN 13 Des 2026 (rapikan tepi blur).
    private var previousMaskBuffer: CVPixelBuffer?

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
            // PERBAIKAN 13 Des 2026 (rapikan tepi blur): masuk mode /
            // ganti mesin = adegan baru, riwayat mask dibuang supaya
            // tidak ada ghost dari frame sesi sebelumnya.
            previousMaskBuffer = nil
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

        // PERBAIKAN 13 Des 2026 (rapikan tepi blur): bukaan nyaris f/16
        // = radius blur < 1 px, tidak terlihat — lewati segmentasi +
        // komposit sama sekali (hemat FPS), face tracking tetap jalan.
        let radius = Self.blurRadius(forAperture: apertureF)
        if radius < 0.75 {
            maybeDetectFaces(in: smallBuffer, enabled: faceTrackingEnabled)
            publishError(nil)
            return source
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
        // PERBAIKAN 13 Des 2026 (rapikan tepi blur — keluhan xel
        // "blurnya kurang sempurna"): cara lama mem-blur gambar utuh
        // termasuk subjek, jadi warna subjek bocor jadi halo di tepi;
        // mask mentah di-upscale tanpa feather, jadi transisi berupa
        // pita potongan keras; dan mask flicker antar-frame. Sekarang:
        // mask dihaluskan temporal dulu, lalu compositeBokeh menghitung
        // latar dengan normalized convolution (subjek di-nol-kan
        // sebelum blur) + feather mask. Disiplin extent 10 Des 2026
        // (crop semua blur, jangan extent tak berhingga) dijaga di
        // dalam compositeBokeh. Blur tetap di setengah resolusi supaya
        // iPhone 12 tidak kewalahan — latar blur tidak butuh tajam.
        let rawMask = CIImage(cvPixelBuffer: observation.pixelBuffer)
        let mask = temporallySmoothedMask(rawMask)
        let blended = Self.compositeBokeh(
            source: source,
            mask: mask,
            radius: radius,
            blurScale: 0.5,
            featherSigma: Self.featherSigma(
                forRadius: radius, longSide: currentLongSide
            )
        )

        // 4. Face tracking (di-throttle: maks 1x per 250 ms, antrean sama).
        maybeDetectFaces(in: smallBuffer, enabled: faceTrackingEnabled)
        publishError(nil)
        return blended
    }

    /// Bokeh untuk foto (still image) — dipakai mode Portrait & Cinematic
    /// saat menyimpan jepretan. Sinkron; panggil dari background task.
    nonisolated func applyToStill(image: CIImage, apertureF: Double) -> CIImage {
        let radius = Self.blurRadius(forAperture: apertureF)
        // PERBAIKAN 13 Des 2026 (rapikan tepi blur): f/16 ≈ tanpa blur,
        // tidak usah segmentasi.
        guard radius >= 0.75 else { return image }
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
        // PERBAIKAN 13 Des 2026 (rapikan tepi blur): komposit tepi rapi
        // yang sama dengan video (normalized convolution + feather,
        // disiplin crop extent 10 Des 2026 di dalam compositeBokeh),
        // tapi blurScale 1 — foto sekali jalan, kualitas penuh. Tanpa
        // smoothing temporal: satu gambar, tidak ada frame sebelumnya.
        return Self.compositeBokeh(
            source: image,
            mask: rawMask,
            radius: radius,
            blurScale: 1,
            featherSigma: Self.featherSigma(forRadius: radius, longSide: 960)
        )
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

    /// Deteksi wajah ter-throttle (maks 1x per 250 ms) bila diaktifkan.
    /// Dipakai jalur normal dan jalur f/16 tanpa bokeh.
    private func maybeDetectFaces(in pixelBuffer: CVPixelBuffer, enabled: Bool) {
        guard enabled,
              Date().timeIntervalSince(lastFaceDetection) > 0.25 else { return }
        lastFaceDetection = Date()
        detectFaces(in: pixelBuffer)
    }

    /// Haluskan mask antar-frame: 70% frame ini + 30% hasil frame
    /// sebelumnya. Meredam shimmer/flicker tepi (rambut, bahu) tanpa
    /// ghosting berarti saat subjek bergerak. Hasil dirender ke pixel
    /// buffer supaya rantai CIImage tidak menumpuk antar-frame; beda
    /// ukuran mask (ganti tier/orientasi) = riwayat dibuang.
    /// PERBAIKAN 13 Des 2026 (rapikan tepi blur).
    private func temporallySmoothedMask(_ rawMask: CIImage) -> CIImage {
        var smoothed = rawMask
        if let previousMaskBuffer {
            let previous = CIImage(cvPixelBuffer: previousMaskBuffer)
            if previous.extent.size == rawMask.extent.size,
               let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(previous, forKey: kCIInputImageKey)
                dissolve.setValue(rawMask, forKey: "inputTargetImage")
                dissolve.setValue(NSNumber(value: 0.7), forKey: "inputTime")
                if let output = dissolve.outputImage {
                    smoothed = output.cropped(to: rawMask.extent)
                }
            }
        }
        if let buffer = renderToPixelBuffer(smoothed) {
            previousMaskBuffer = buffer
            return CIImage(cvPixelBuffer: buffer)
        }
        previousMaskBuffer = nil
        return rawMask
    }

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

    /// Komposit bokeh dengan tepi rapi. PERBAIKAN 13 Des 2026
    /// (rapikan tepi blur — keluhan xel "blurnya kurang sempurna"):
    ///
    /// Cara lama mem-blur gambar utuh (termasuk subjek) untuk latar,
    /// jadi warna subjek bocor menyebar ke latar di sekitar tepi =
    /// halo/fringe terang mengelilingi subjek. Di sini latar dihitung
    /// dengan normalized convolution: subjek di-nol-kan dulu sebelum
    /// blur (source × (1−mask)), lalu hasilnya dibagi blur (1−mask)
    /// untuk renormalisasi — warna latar di dekat tepi diekstrapolasi
    /// dari latar asli, bukan dari subjek. CIDivideBlendMode =
    /// background ÷ input, jadi background=numerator, input=denominator.
    ///
    /// Mask juga di-feather (gaussian kecil) supaya transisi tajam→blur
    /// tidak berupa pita potongan keras, apalagi saat mask tier rendah
    /// di-upscale 3–5x. Semua kerja berat di resolusi blurScale
    /// (video 0,5x; foto 1x) — latar blur tidak butuh resolusi penuh.
    ///
    /// Disiplin extent 10 Des 2026 tetap dijaga: setiap blur di-crop
    /// kembali, hasil akhir di-crop ke extent sumber — tidak ada
    /// extent tak berhingga yang sampai ke preview (layar hitam).
    nonisolated static func compositeBokeh(
        source: CIImage,
        mask: CIImage,
        radius: CGFloat,
        blurScale: CGFloat,
        featherSigma: CGFloat
    ) -> CIImage {
        let sourceWork = source.transformed(
            by: CGAffineTransform(scaleX: blurScale, y: blurScale)
        )
        let workExtent = sourceWork.extent
        // Mask ke resolusi kerja + feather.
        let maskWork = mask
            .transformed(by: CGAffineTransform(
                scaleX: workExtent.width / mask.extent.width,
                y: workExtent.height / mask.extent.height
            ))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(featherSigma * blurScale))
            .cropped(to: workExtent)
        let upscale = CGAffineTransform(
            scaleX: 1 / blurScale, y: 1 / blurScale
        )
        let featherMask = maskWork.transformed(by: upscale)
            .cropped(to: source.extent)
        let sigma = Double(radius * blurScale)

        guard let invert = CIFilter(name: "CIColorInvert"),
              let multiply = CIFilter(name: "CIMultiplyCompositing"),
              let clamp = CIFilter(name: "CIColorClamp"),
              let divide = CIFilter(name: "CIDivideBlendMode") else {
            // Fallback cara lama bila filter tidak tersedia (tidak
            // terjadi di iOS 17) — latar blur biasa + mask feather.
            let background = sourceWork.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: workExtent)
                .transformed(by: upscale)
                .cropped(to: source.extent)
            return blendForeground(
                source, background: background, mask: featherMask
            ).cropped(to: source.extent)
        }

        invert.setValue(maskWork, forKey: kCIInputImageKey)
        guard let invMask = invert.outputImage?.cropped(to: workExtent) else {
            return source
        }
        multiply.setValue(sourceWork, forKey: kCIInputImageKey)
        multiply.setValue(invMask, forKey: "inputBackgroundImage")
        guard let weighted = multiply.outputImage?.cropped(to: workExtent) else {
            return source
        }
        let numerator = weighted.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: workExtent)
        // Denominator di-clamp dari bawah: jauh di dalam subjek nilainya
        // →0 dan pembagian meledak; area itu tertutup mask=1 di blend
        // akhir, clamp hanya mencegah noise/NaN bocor ke zona transisi.
        clamp.setValue(
            invMask.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: workExtent),
            forKey: kCIInputImageKey
        )
        clamp.setValue(
            CIVector(x: 0.08, y: 0.08, z: 0.08, w: 0),
            forKey: "inputMinComponents"
        )
        clamp.setValue(
            CIVector(x: 1, y: 1, z: 1, w: 1),
            forKey: "inputMaxComponents"
        )
        guard let denominator = clamp.outputImage?.cropped(to: workExtent) else {
            return source
        }
        divide.setValue(denominator, forKey: kCIInputImageKey)
        divide.setValue(numerator, forKey: "inputBackgroundImage")
        guard let backgroundWork = divide.outputImage?.cropped(to: workExtent) else {
            return source
        }
        let background = backgroundWork.transformed(by: upscale)
            .cropped(to: source.extent)
        return blendForeground(
            source, background: background, mask: featherMask
        ).cropped(to: source.extent)
    }

    /// Lebar feather mask (sigma, px resolusi penuh): mengikuti radius
    /// blur (bukaan besar = transisi lebih lebar, seperti DOF asli),
    /// dibatasi 1–3 px, dan sedikit dilebarkan di tier segmentasi
    /// rendah supaya upscale mask 3–5x tidak terlihat kotak-kotak.
    /// PERBAIKAN 13 Des 2026 (rapikan tepi blur).
    nonisolated static func featherSigma(
        forRadius radius: CGFloat, longSide: Int
    ) -> CGFloat {
        let base = min(max(radius * 0.1, 1.0), 3.0)
        let tierFactor = min(1.5, 960 / CGFloat(max(longSide, 1)))
        return base * tierFactor
    }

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
