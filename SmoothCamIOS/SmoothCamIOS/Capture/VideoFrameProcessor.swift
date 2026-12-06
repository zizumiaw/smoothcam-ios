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

final class VideoFrameProcessor: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    // MARK: - Pengaturan aktif (diatur CaptureEngine saat mode berubah)

    /// Mode yang sedang aktif (menentukan bokeh / filter / MGC).
    var mode: CameraMode = .photo
    /// Filter aktif (tersimpan per-mode; .natural = tanpa filter).
    var activeFilter: FilterID = .natural
    /// True bila perangkat tier Lite (filter berat disederhanakan).
    var isLite: Bool = false
    var histogramEnabled: Bool = false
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

    /// Rotasi koreksi stabilisasi (derajat) yang dibakar ke frame REKAMAN
    /// pipeline saja (M3 — menutup catatan M2 "koreksi digital ke frame
    /// rekaman belum"). Preview TIDAK memakai nilai ini (preview diputar
    /// di level UIView oleh CameraView) — supaya tidak dobel rotasi.
    /// Diatur CaptureEngine dari StabilizationEngine (0 di mode Hardware).
    var recordingRotationDegrees: Double = 0

    /// Denoise untuk frame rekaman (M3): true = pakai
    /// cinematic.denoise; false = dilewati — disetel false oleh
    /// CaptureEngine saat pipeline degradasi ke level noDenoise.
    var recordingDenoiseEnabled: Bool = true

    // MARK: - Output (dibaca UI)

    /// Histogram terbaru (untuk HistogramView).
    @Published private(set) var histogram: HistogramResult?
    /// True bila ada frame yang sudah diproses (preview olahan siap).
    @Published private(set) var hasProcessedFrame = false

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

    /// Apakah pemrosesan perlu jalan sama sekali (bila tidak, preview
    /// standar dipakai dan output ini tidak ditambahkan ke sesi).
    var needsProcessing: Bool {
        histogramEnabled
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
        var image = CIImage(cvPixelBuffer: pixelBuffer)
            .oriented(visionOrientation)

        // 3. Bokeh (mode Cinematic). BokehEngine mengembalikan gambar yang
        //    sudah diorientasikan (potret) — pakai langsung.
        if mode == .cinematic {
            if let bokehed = bokeh.process(
                pixelBuffer: pixelBuffer,
                orientation: visionOrientation,
                apertureF: cinematic.apertureF,
                engine: cinematic.engine,
                faceTrackingEnabled: cinematic.faceTracking
            ) {
                image = bokehed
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
        // Saat merekam via pipeline, flag recordingDenoiseEnabled boleh
        // mematikan langkah ini (degradasi level 1 pipeline); di luar
        // rekaman, flag itu tidak berpengaruh.
        let denoiseActive = cinematic.denoise.enabled
            && (recordingFrameHandler == nil || recordingDenoiseEnabled)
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

        latestImage = image
        if !didPublishFirstFrame {
            didPublishFirstFrame = true
            let box = WeakProcessor(processor: self)
            Task { @MainActor in
                box.processor?.hasProcessedFrame = true
            }
        }
        onNewFrame?()

        // 7. Sink rekaman pipeline (M3): kirim frame olahan ke
        // VideoRecordingPipeline. Rotasi stabilisasi hanya berlaku untuk
        // salinan rekaman ini, bukan preview (preview diputar di level
        // UIView oleh CameraView — supaya tidak dobel rotasi).
        if let recordingFrameHandler {
            var recordingImage = image
            if recordingRotationDegrees != 0 {
                recordingImage = Self.applyRecordingRotation(
                    to: recordingImage, degrees: recordingRotationDegrees
                )
            }
            recordingFrameHandler(
                recordingImage, CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            )
        }
    }

    /// Rotasi koreksi stabilisasi untuk frame rekaman: putar di sekitar
    /// tengah frame + skala sedikit untuk menutup sudut kosong (rumus yang
    /// sama dengan rotasi preview di CameraView: 1 + 0,15 × |rot|/45).
    private static func applyRecordingRotation(
        to image: CIImage, degrees: Double
    ) -> CIImage {
        let extent = image.extent
        let radians = CGFloat(degrees) * .pi / 180
        let cornerScale = 1 + 0.15 * min(abs(degrees) / 45, 1)
        let transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
            .concatenating(CGAffineTransform(rotationAngle: radians))
            .concatenating(CGAffineTransform(scaleX: cornerScale, y: cornerScale))
            .concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY))
        return image.transformed(by: transform)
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
