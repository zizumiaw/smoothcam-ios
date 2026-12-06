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
    /// Rotasi koreksi preview (derajat) untuk Soft EIS / Horizon Lock —
    /// memutar gambar olahan berlawanan arah miring supaya horizon tampak
    /// level (WYSIWYG dengan videoRotationAngle di rekaman). 0 = tanpa rotasi.
    /// TANDA rotasi harus diverifikasi di perangkat (lihat build-log M2).
    var rotationDegrees: Double = 0
    /// Dipanggil dengan titik tap DALAM koordinat view (0–1, origin kiri-atas).
    var onTap: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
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
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.rotationDegrees = rotationDegrees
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
            if ciContext == nil {
                ciContext = CIContext(mtlDevice: device)
                commandQueue = device.makeCommandQueue()
            }
            guard let ciContext, let commandQueue,
                  let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            // Aspect-FILL: skala ke sisi terbesar, crop tengah.
            // Urutan transform: skala dulu, lalu translasi (concatenating
            // menerapkan kiri dulu) — jangan dibalik.
            let drawableSize = view.drawableSize
            let imageSize = image.extent.size
            let scale = max(
                drawableSize.width / imageSize.width,
                drawableSize.height / imageSize.height
            )
            let scaledWidth = imageSize.width * scale
            let scaledHeight = imageSize.height * scale
            let translate = CGAffineTransform(
                translationX: (drawableSize.width - scaledWidth) / 2,
                y: (drawableSize.height - scaledHeight) / 2
            )
            var total = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(translate)

            // Rotasi koreksi (Soft EIS / Horizon) mengelilingi tengah
            // drawable + sedikit zoom untuk menutup sudut kosong.
            if rotationDegrees != 0 {
                let radians = CGFloat(rotationDegrees) * .pi / 180
                let cornerScale = 1 + 0.15 * min(abs(rotationDegrees) / 45, 1)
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
