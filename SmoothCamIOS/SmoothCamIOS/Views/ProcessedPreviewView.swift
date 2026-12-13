// ProcessedPreviewView.swift — Preview olahan (bokeh/filter/MGC) via MTKView.
//
// Dipakai CameraView BILA pemrosesan aktif (mode Cinematic/Filter, filter
// aktif, atau histogram) — menggantikan AVCaptureVideoPreviewLayer.
// Bila tidak ada pemrosesan, preview standar dipakai (nol overhead).
//
// Render: CIImage terbaru dari VideoFrameProcessor digambar ke drawable
// MTKView (aspect-FILL, supaya pemetaan titik tap & kotak wajah linear
// terhadap bounds view). isPaused = true + setNeedsDisplay per frame baru
// (bukan draw 60 fps buta — hemat baterai saat frame tidak berubah).

import CoreImage
import MetalKit
import SwiftUI

struct ProcessedPreviewView: UIViewRepresentable {
    let processor: VideoFrameProcessor
    /// Koreksi visual Soft EIS / Horizon Lock (derajat positif = putar
    /// konten searah jarum jam). CIImage y-up memakai tanda berlawanan
    /// saat menggambar. 0 = tanpa rotasi.
    var rotationDegrees: Double = 0
    /// Dipanggil dengan titik tap DALAM koordinat view (0–1, origin kiri-atas).
    var onTap: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): bila Metal
        // tidak tersedia di perangkat ini, MTKView tidak akan pernah
        // menggambar apa pun — laporkan segera supaya UI jatuh ke
        // preview standar + toast, bukan membiarkan layar hitam diam.
        guard let device = MTLCreateSystemDefaultDevice() else {
            processor.reportExternalFailure(
                "Metal tidak tersedia di perangkat ini — memakai preview standar."
            )
            return view
        }
        view.device = device
        view.delegate = context.coordinator
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.contentMode = .scaleAspectFill
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        view.addGestureRecognizer(tap)
        context.coordinator.view = view
        // Frame baru → gambar ulang sekali.
        processor.onNewFrame = { [weak view] in
            Task { @MainActor in
                view?.setNeedsDisplay()
            }
        }
        // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): mulai
        // watchdog — bila tidak ada frame olahan masuk dalam beberapa
        // detik (mis. videoDataOutput tidak pernah mengirim frame),
        // processor melaporkan kegagalan supaya UI jatuh ke preview
        // standar + toast, bukan layar hitam.
        processor.noteProcessedPreviewStarted()
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.onTap = onTap
        if context.coordinator.rotationDegrees != rotationDegrees {
            context.coordinator.rotationDegrees = rotationDegrees
            uiView.setNeedsDisplay()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(processor: processor, rotationDegrees: rotationDegrees, onTap: onTap)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let processor: VideoFrameProcessor
        var onTap: ((CGPoint) -> Void)?
        var rotationDegrees: Double
        weak var view: MTKView?

        private var ciContext: CIContext?
        private var commandQueue: MTLCommandQueue?

        init(
            processor: VideoFrameProcessor,
            rotationDegrees: Double,
            onTap: ((CGPoint) -> Void)?
        ) {
            self.processor = processor
            self.rotationDegrees = rotationDegrees
            self.onTap = onTap
        }

        @MainActor @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view else { return }
            let point = gesture.location(in: view)
            let normalized = CGPoint(
                x: point.x / max(view.bounds.width, 1),
                y: point.y / max(view.bounds.height, 1)
            )
            onTap?(normalized)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let image = processor.latestImage,
                  let drawable = view.currentDrawable,
                  let device = view.device else { return }
            // PERBAIKAN 10 Des 2026 (layar hitam mode Cinematic): jangan
            // menggambar gambar yang extent-nya tak berhingga/kosong —
            // skala dari extent begitu jadi 0/NaN dan hasil rendernya
            // hitam. Processor sudah memvalidasi sebelum menerbitkan,
            // ini pengaman lapis kedua di sisi gambar. Lewati frame
            // ini saja (drawable lama tetap tampil) daripada
            // mem-presentasikan drawable hitam.
            let imageSize = image.extent.size
            guard imageSize.width.isFinite, imageSize.height.isFinite,
                  imageSize.width > 0, imageSize.height > 0 else { return }
            if ciContext == nil {
                ciContext = CIContext(mtlDevice: device)
                commandQueue = device.makeCommandQueue()
            }
            guard let ciContext, let commandQueue,
                  let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            // Aspect-FILL: skala ke sisi terbesar, crop tengah.
            // Urutan transform: skala dulu, lalu translasi (concatenating
            // menerapkan kiri dulu) — jangan dibalik.
            // PERBAIKAN 13 Des 2026 (sudut hitam Horizon Lock): extent
            // frame bisa berorigin bukan nol (hasil `oriented`/bokeh);
            // transform di bawah mengasumsikan origin nol, jadi origin
            // dinormalisasi dulu supaya konten tidak bergeser/mengecil
            // di drawable. Rotasi koreksi + skala penutup sudut di
            // bawah tidak berubah.
            let drawableSize = view.drawableSize
            guard drawableSize.width > 0, drawableSize.height > 0 else { return }
            let scale = max(
                drawableSize.width / imageSize.width,
                drawableSize.height / imageSize.height
            )
            guard scale.isFinite, scale > 0 else { return }
            let scaledWidth = imageSize.width * scale
            let scaledHeight = imageSize.height * scale
            let translate = CGAffineTransform(
                translationX: (drawableSize.width - scaledWidth) / 2,
                y: (drawableSize.height - scaledHeight) / 2
            )
            var total = CGAffineTransform(
                translationX: -image.extent.origin.x,
                y: -image.extent.origin.y
            )
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(translate)

            // Rotasi koreksi (Soft EIS / Horizon) mengelilingi tengah
            // drawable. CIImage y-up: tanda dibalik dari koreksi visual
            // searah jarum jam.
            // PERBAIKAN 13 Des 2026 (zoom horizon tidak pas): skala
            // penutup lama dihitung dari aspek drawable saja
            // (cos + max(r,1/r)·sin) — rumus itu hanya eksak bila
            // konten dan tujuan se-aspek. Di sini konten aspect-fill
            // (1425×2532) lebih lebar dari drawable layar
            // (1170×2532), jadi rumus lama over-zoom ±22% (2,24× vs
            // kebutuhan eksak 1,84× pada 45°). Sekarang skala eksak
            // dari rect konten sebenarnya vs rect drawable, dan
            // sudutnya sudut tampil terhaluskan yang sama dengan
            // rekaman — zoom tidak berubah saat HP diam miring.
            if rotationDegrees != 0 {
                let radians = -CGFloat(rotationDegrees) * .pi / 180
                let cornerScale = StabilizationEngine.coverScale(
                    contentSize: CGSize(
                        width: scaledWidth, height: scaledHeight
                    ),
                    destinationSize: drawableSize,
                    rotationDegrees: rotationDegrees
                )
                let cx = drawableSize.width / 2
                let cy = drawableSize.height / 2
                let aboutCenter = CGAffineTransform(translationX: -cx, y: -cy)
                    .concatenating(CGAffineTransform(scaleX: cornerScale, y: cornerScale))
                    .concatenating(CGAffineTransform(rotationAngle: radians))
                    .concatenating(CGAffineTransform(translationX: cx, y: cy))
                total = total.concatenating(aboutCenter)
            }

            let transformed = image.transformed(by: total)
            ciContext.render(
                transformed,
                to: drawable.texture,
                commandBuffer: commandBuffer,
                bounds: CGRect(origin: .zero, size: drawableSize),
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
