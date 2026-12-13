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
    /// Sisi panjang mask ASLI dari Vision (px) — BUKAN sisi input
    /// segmentasi. PERBAIKAN 13 Des 2026 (blur terasa sama): qualityLevel
    /// .fast mengembalikan mask jauh lebih kecil dari input (laporan
    /// umum ±256 px sisi panjang) walau panel menulis "segmentasi 720p",
    /// jadi angka inilah yang menentukan ketajaman tepi sebenarnya.
    /// Nil = belum ada frame tersegmentasi.
    @Published private(set) var maskLongSide: Int?
    /// QualityLevel Vision frame terakhir: "balanced" / "fast" / "-".
    @Published private(set) var segmentationQuality: String = "-"
    /// Jalur komposit frame terakhir: "normalized" (anti-halo),
    /// "fallback" (blur latar cara lama), "tanpa-blur" (f/16).
    /// Fallback tidak boleh diam-diam — nilai ini membuktikannya.
    @Published private(set) var compositePath: String = "-"
    /// Mesin efektif frame terakhir: "ai" / "lite".
    @Published private(set) var activeEngine: String = "-"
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
    /// Cache diagnostik terakhir (gate publish — pola v7 yang sama).
    private var lastPublishedDiagnostics: String?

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
    /// Buffer mask MENTAH frame sebelumnya untuk smoothing temporal
    /// 70/30 di graf CIImage. Hanya disentuh dari antrean pemrosesan.
    /// PERBAIKAN 13 Des 2026 (blur terasa sama): versi v10 me-render
    /// mask hasil smoothing ke pixel buffer baru TIAP frame (render
    /// sinkron + alokasi tanpa pool = stall antrean); sekarang cukup
    /// menahan buffer mentah Vision frame lalu — kedalaman graf tetap
    /// konstan karena daunnya selalu mask mentah, bukan hasil dissolve.
    private var previousRawMaskBuffer: CVPixelBuffer?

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
            previousRawMaskBuffer = nil
            lastPublishedDiagnostics = nil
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
            publishDiagnostics(
                maskLongSide: nil, quality: "-", path: "tanpa-blur",
                engine: engine
            )
            publishError(nil)
            return source
        }

        // 2. Person segmentation (Vision). Gambar sudah terorientasi,
        //    jadi handler memakai orientasi .up.
        // PERBAIKAN 13 Des 2026 (blur terasa sama di v10): versi lama
        // memakai .fast untuk SEMUA frame Lite dan untuk AI begitu tier
        // turun ke 720. Mask .fast jauh lebih kecil dari inputnya
        // (±256 px sisi panjang menurut laporan umum), jadi di frame
        // 1080×1920 satu piksel mask ≈ 7,5 px — feather 1–3,8 px dan
        // anti-halo v10 bekerja DI BAWAH satu piksel mask, tidak
        // mungkin terlihat, walau FPS penuh 30 dan panel menulis
        // "segmentasi 720p". Sekarang .balanced adalah bawaan di tier
        // ≥540 untuk kedua mesin (mask mengikuti ukuran input, jauh
        // lebih rapat); .fast hanya anak tangga terakhir (360) bila
        // adaptasi FPS benar-benar memaksa turun. Biaya .balanced
        // dibayar dari penghematan komposit di bawah (latar seperempat
        // resolusi, tanpa render mask sinkron).
        let useBalanced = currentLongSide >= 540
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = useBalanced ? .balanced : .fast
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
        // dalam compositeBokeh. Mask dirapikan di setengah resolusi,
        // latar blur dihitung di seperempat resolusi supaya iPhone 12
        // tidak kewalahan — latar blur tidak butuh tajam.
        let rawMask = CIImage(cvPixelBuffer: observation.pixelBuffer)
        let mask = temporallySmoothedMask(
            rawMask, retaining: observation.pixelBuffer
        )
        let composite = Self.compositeBokeh(
            source: source,
            mask: mask,
            radius: radius,
            maskScale: 0.5,
            backgroundScale: 0.25
        )
        publishDiagnostics(
            maskLongSide: max(
                CVPixelBufferGetWidth(observation.pixelBuffer),
                CVPixelBufferGetHeight(observation.pixelBuffer)
            ),
            quality: useBalanced ? "balanced" : "fast",
            path: composite.path.rawValue,
            engine: engine
        )
        let blended = composite.image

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
        // PERBAIKAN 13 Des 2026 (rapikan tepi blur + blur terasa sama):
        // komposit yang sama dengan video (normalized convolution +
        // feather mengikuti ukuran mask asli + penyusutan gamma tepi,
        // disiplin crop extent 10 Des 2026 di dalam compositeBokeh).
        // Mask diolah di resolusi penuh (foto sekali jalan), latar blur
        // tetap seperempat resolusi — latar blur tidak butuh tajam dan
        // gaussian sigma besar di 12 MP hanya membuang waktu. Tanpa
        // smoothing temporal: satu gambar, tidak ada frame sebelumnya.
        return Self.compositeBokeh(
            source: image,
            mask: rawMask,
            radius: radius,
            maskScale: 1,
            backgroundScale: 0.25
        ).image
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

    /// Haluskan mask antar-frame: 70% mask mentah frame ini + 30% mask
    /// mentah frame sebelumnya, sebagai simpul dissolve di graf CIImage.
    /// Meredam shimmer/flicker tepi (rambut, bahu) tanpa ghosting
    /// berarti saat subjek bergerak. Beda ukuran mask (ganti
    /// tier/qualityLevel/orientasi) = riwayat dibuang.
    /// PERBAIKAN 13 Des 2026 (blur terasa sama): v10 me-render hasil
    /// smoothing ke pixel buffer baru tiap frame — render sinkron yang
    /// men-stall antrean pemrosesan + alokasi tanpa pool, untuk mask
    /// sekecil ±256 px. Sekarang buffer mentah Vision ditahan apa
    /// adanya (`retaining`); graf tidak menumpuk karena daun dissolve
    /// selalu dua mask mentah, bukan hasil dissolve sebelumnya.
    private func temporallySmoothedMask(
        _ rawMask: CIImage, retaining rawBuffer: CVPixelBuffer
    ) -> CIImage {
        defer { previousRawMaskBuffer = rawBuffer }
        guard let previousRawMaskBuffer else { return rawMask }
        let previous = CIImage(cvPixelBuffer: previousRawMaskBuffer)
        guard previous.extent.size == rawMask.extent.size,
              let dissolve = CIFilter(name: "CIDissolveTransition") else {
            return rawMask
        }
        dissolve.setValue(previous, forKey: kCIInputImageKey)
        dissolve.setValue(rawMask, forKey: "inputTargetImage")
        dissolve.setValue(NSNumber(value: 0.7), forKey: "inputTime")
        guard let output = dissolve.outputImage else { return rawMask }
        return output.cropped(to: rawMask.extent)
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
        // detectFaces jalan berkala — hanya hop ke MainActor bila kotak
        // wajah berubah. PERBAIKAN 13 Des 2026: gate kesamaan persis
        // hampir tak pernah menahan (koordinat Vision bergetar di
        // desimal kecil) — bandingkan terkuantisasi 0,002 (≈0,8 pt).
        let quantized = rects.map {
            CGRect(
                x: ($0.minX / 0.002).rounded(),
                y: ($0.minY / 0.002).rounded(),
                width: ($0.width / 0.002).rounded(),
                height: ($0.height / 0.002).rounded()
            )
        }
        guard quantized != lastPublishedFaceRects else { return }
        lastPublishedFaceRects = quantized
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.faceRects = rects
        }
    }

    // MARK: - Komposit

    /// Jalur komposit yang benar-benar dipakai satu frame — dipublikasi
    /// ke diagnostik supaya fallback tidak diam-diam.
    /// PERBAIKAN 13 Des 2026 (blur terasa sama).
    enum CompositePath: String, Sendable {
        case normalized
        case fallback
    }

    /// Komposit bokeh dengan tepi rapi.
    ///
    /// PERBAIKAN 13 Des 2026 (rapikan tepi blur): latar dihitung dengan
    /// normalized convolution — subjek di-nol-kan dulu sebelum blur
    /// (source × (1−mask)), hasilnya dibagi blur (1−mask) untuk
    /// renormalisasi — jadi warna latar di dekat tepi diekstrapolasi
    /// dari latar asli, bukan bocoran warna subjek (halo cara lama).
    /// CIDivideBlendMode = background ÷ input, jadi
    /// background=numerator, input=denominator.
    ///
    /// PERBAIKAN 13 Des 2026 (blur terasa sama di v10): tiga perubahan
    /// supaya perbaikan tepi benar-benar terlihat di tier yang tercapai:
    /// 1. Feather dihitung dari ukuran mask ASLI (satu piksel mask di
    ///    frame penuh), bukan dari label tier input — mask .fast
    ///    ±256 px membuat feather lama (≤3,8 px) di bawah satu piksel
    ///    mask (±7,5 px), jadi tidak ada bedanya secara visual.
    /// 2. Mask disusutkan dengan gamma 1,7 setelah feather: nilai
    ///    transisi <1 ditekan, pusat transisi bergeser masuk ±separuh
    ///    ramp upscale — fringe piksel tajam berwarna latar di sekeliling
    ///    subjek ikut ter-blur, tepi terlihat bersih seperti potret
    ///    bawaan. Interior subjek (mask=1) dan latar (0) tidak berubah.
    /// 3. Kerja dipisah dua skala: perapian mask di `maskScale`
    ///    (video 0,5 = 540×960), latar normalized-convolution di
    ///    `backgroundScale` (0,25 = 270×480) — dua gaussian sigma besar
    ///    + divide di seperempat piksel dari v10 (yang semuanya di
    ///    0,5), menghemat GPU untuk membayar segmentasi .balanced.
    ///    Latar yang sudah blur sigma ±25 px tidak kehilangan apa pun
    ///    di 270×480 lalu di-upscale.
    ///
    /// Bila filter normalized tidak tersedia / output nil, jatuh ke
    /// blur latar cara lama TETAPI tetap dengan mask yang dirapikan,
    /// dan jalurnya dilaporkan lewat CompositePath — tidak pernah
    /// mengembalikan frame mentah tanpa blur secara diam-diam (versi
    /// lama mengembalikan `source` pada output nil).
    ///
    /// Disiplin extent 10 Des 2026 tetap dijaga: setiap blur di-crop
    /// kembali, hasil akhir di-crop ke extent sumber — tidak ada
    /// extent tak berhingga yang sampai ke preview (layar hitam).
    /// Transform mask/latar memperhitungkan origin extent sumber
    /// (hasil `oriented` bisa berorigin bukan nol), bukan mengasumsi
    /// semua gambar mulai di (0,0).
    nonisolated static func compositeBokeh(
        source: CIImage,
        mask: CIImage,
        radius: CGFloat,
        maskScale: CGFloat,
        backgroundScale: CGFloat
    ) -> (image: CIImage, path: CompositePath) {
        let sourceExtent = source.extent
        let maskExtent = CGRect(
            origin: .zero,
            size: CGSize(
                width: sourceExtent.width * maskScale,
                height: sourceExtent.height * maskScale
            )
        )
        let backgroundExtent = CGRect(
            origin: .zero,
            size: CGSize(
                width: sourceExtent.width * backgroundScale,
                height: sourceExtent.height * backgroundScale
            )
        )

        // 1. Rapikan mask di maskScale: upscale → feather → gamma shrink.
        let feather = featherSigma(
            radius: radius,
            maskLongSide: max(mask.extent.width, mask.extent.height),
            sourceLongSide: max(sourceExtent.width, sourceExtent.height)
        )
        var maskWork = mask
            .transformed(by: Self.transform(from: mask.extent, to: maskExtent))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(feather * maskScale))
            .cropped(to: maskExtent)
        if let gamma = CIFilter(name: "CIGammaAdjust") {
            gamma.setValue(maskWork, forKey: kCIInputImageKey)
            gamma.setValue(NSNumber(value: 1.7), forKey: "inputPower")
            if let shrunk = gamma.outputImage {
                maskWork = shrunk.cropped(to: maskExtent)
            }
        }
        let blendMask = maskWork
            .transformed(by: Self.transform(from: maskExtent, to: sourceExtent))
            .cropped(to: sourceExtent)

        // 2. Latar di backgroundScale.
        let sourceBackground = source
            .transformed(by: Self.transform(
                from: sourceExtent, to: backgroundExtent
            ))
            .cropped(to: backgroundExtent)
        let sigma = Double(radius * backgroundScale)

        func fallbackBackground() -> CIImage {
            sourceBackground.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: backgroundExtent)
                .transformed(by: Self.transform(
                    from: backgroundExtent, to: sourceExtent
                ))
                .cropped(to: sourceExtent)
        }
        func finish(_ background: CIImage, _ path: CompositePath)
            -> (image: CIImage, path: CompositePath) {
            (
                blendForeground(
                    source, background: background, mask: blendMask
                ).cropped(to: sourceExtent),
                path
            )
        }

        guard let invert = CIFilter(name: "CIColorInvert"),
              let multiply = CIFilter(name: "CIMultiplyCompositing"),
              let clamp = CIFilter(name: "CIColorClamp"),
              let divide = CIFilter(name: "CIDivideBlendMode") else {
            return finish(fallbackBackground(), .fallback)
        }

        let maskBackground = maskWork
            .transformed(by: Self.transform(
                from: maskExtent, to: backgroundExtent
            ))
            .cropped(to: backgroundExtent)
        invert.setValue(maskBackground, forKey: kCIInputImageKey)
        guard let invMask = invert.outputImage?
            .cropped(to: backgroundExtent) else {
            return finish(fallbackBackground(), .fallback)
        }
        multiply.setValue(sourceBackground, forKey: kCIInputImageKey)
        multiply.setValue(invMask, forKey: "inputBackgroundImage")
        guard let weighted = multiply.outputImage?
            .cropped(to: backgroundExtent) else {
            return finish(fallbackBackground(), .fallback)
        }
        let numerator = weighted.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: backgroundExtent)
        // Denominator di-clamp dari bawah: jauh di dalam subjek nilainya
        // →0 dan pembagian meledak; area itu tertutup mask=1 di blend
        // akhir, clamp hanya mencegah noise/NaN bocor ke zona transisi.
        clamp.setValue(
            invMask.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: backgroundExtent),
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
        guard let denominator = clamp.outputImage?
            .cropped(to: backgroundExtent) else {
            return finish(fallbackBackground(), .fallback)
        }
        divide.setValue(denominator, forKey: kCIInputImageKey)
        divide.setValue(numerator, forKey: "inputBackgroundImage")
        guard let backgroundWork = divide.outputImage?
            .cropped(to: backgroundExtent) else {
            return finish(fallbackBackground(), .fallback)
        }
        let background = backgroundWork
            .transformed(by: Self.transform(
                from: backgroundExtent, to: sourceExtent
            ))
            .cropped(to: sourceExtent)
        return finish(background, .normalized)
    }

    /// Lebar feather mask (sigma, px resolusi penuh), dihitung dari
    /// ukuran mask ASLI: satu piksel mask membentang
    /// `sourceLongSide / maskLongSide` px di frame penuh (±7,5 px
    /// untuk mask .fast 256 di frame 1920; ±2–2,7 px untuk mask
    /// .balanced 720–960). Feather ±0,32 piksel mask menghaluskan ramp
    /// upscale tanpa melebarkan transisi jauh melampaui ramp itu
    /// sendiri; dibatasi 1,2–3,5 px dan diskala ringan mengikuti
    /// radius blur (bukaan kecil = transisi lebih sempit).
    /// PERBAIKAN 13 Des 2026 (blur terasa sama): versi lama menurunkan
    /// feather dari label tier input, yang tidak ada hubungannya dengan
    /// ukuran mask .fast yang sebenarnya diterima.
    nonisolated static func featherSigma(
        radius: CGFloat,
        maskLongSide: CGFloat,
        sourceLongSide: CGFloat
    ) -> CGFloat {
        let maskPixel = sourceLongSide / max(maskLongSide, 1)
        let base = min(max(maskPixel * 0.32, 1.2), 3.5)
        let radiusFactor = min(max(radius / 28, 0.45), 1)
        return base * (0.6 + 0.4 * radiusFactor)
    }

    /// Transform afin yang memetakan rect `from` tepat ke rect `to`
    /// (skala + translasi origin) — mask/latar hasil olahan selalu
    /// sejajar extent sumber walau origin-nya bukan nol.
    nonisolated static func transform(
        from: CGRect, to: CGRect
    ) -> CGAffineTransform {
        let scaleX = to.width / max(from.width, 1)
        let scaleY = to.height / max(from.height, 1)
        return CGAffineTransform(scaleX: scaleX, y: scaleY)
            .concatenating(CGAffineTransform(
                translationX: to.origin.x - from.origin.x * scaleX,
                y: to.origin.y - from.origin.y * scaleY
            ))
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
            // PERBAIKAN 13 Des 2026 (blur terasa sama): anak tangga
            // 540→360 menyeberangi jurang kualitas .balanced→.fast
            // (mask menyusut dari ±540 ke ±256 px — beda tepi paling
            // besar di seluruh tangga), jadi penurunan itu ditahan
            // lebih lama (4 dtk di bawah target) daripada penurunan
            // biasa (1,5 dtk): kualitas tepi diprioritaskan di atas
            // resolusi input, FPS sesaat di bawah 24 diterima.
            let dwell: TimeInterval = currentLongSide == 540 ? 4.0 : 1.5
            if let since = belowTargetSince,
               now.timeIntervalSince(since) > dwell,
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
        // berarti. PERBAIKAN 13 Des 2026: gate 0,5 → 1,0 (panel
        // menampilkan %.0f, selisih <1 tidak terlihat).
        if let lastPublishedFPS, abs(fps - lastPublishedFPS) < 1.0 { return }
        lastPublishedFPS = fps
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            box.engine?.measuredFPS = fps
        }
    }

    /// Publikasikan diagnostik bokeh (ukuran mask asli, qualityLevel,
    /// jalur komposit, mesin) — hanya hop MainActor bila gabungannya
    /// berubah (gate v7; nilai ini stabil antar-frame).
    /// PERBAIKAN 13 Des 2026 (blur terasa sama).
    private func publishDiagnostics(
        maskLongSide: Int?, quality: String, path: String,
        engine: EngineTier
    ) {
        let engineLabel = engine.rawValue
        let key = "\(maskLongSide ?? -1)|\(quality)|\(path)|\(engineLabel)"
        guard key != lastPublishedDiagnostics else { return }
        lastPublishedDiagnostics = key
        let box = WeakBokeh(engine: self)
        Task { @MainActor in
            guard let engine = box.engine else { return }
            engine.maskLongSide = maskLongSide
            engine.segmentationQuality = quality
            engine.compositePath = path
            engine.activeEngine = engineLabel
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
