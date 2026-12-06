// SlowMotionReviewPlayer.swift — Putar lambat di review sheet (S11, M3).
//
// M2: Slo-Mo direkam 120/240 fps, tapi putar lambat dilakukan di Foto
// (Photos) — BUKAN di dalam app. M3: review sheet memutar hasil Slo-Mo
// dengan kecepatan lambat di dalam app.
//
// Kecepatan = 30 / fps rekaman (240 fps → 0,125×, 120 fps → 0,25×),
// supaya gerakan terlihat 8× / 4× lebih lambat — sama seperti file yang
// diputar di Foto. Audio pratinjau DIMATIKAN (isMuted): pada 0,125×,
// audio asli terdengar melambat 8× (nada jatuh); file di Foto TIDAK
// diubah — audio aslinya tetap tersimpan. Label di bawah player
// menjelaskan ini supaya tidak dikira file-nya bisu.
//
// Time-Lapse TIDAK diubah di sini: file 2 fps sudah diputar 15× secara
// alami di 30 fps, tanpa audio (keputusan M2).

import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Pemutar Slo-Mo di review sheet: AVPlayerViewController dengan rate
/// lambat sesuai fps rekaman.
struct SlowMotionReviewPlayer: UIViewControllerRepresentable {
    let url: URL
    /// FPS saat merekam (120 atau 240 — dari CaptureSession.fps).
    let recordedFPS: Double

    /// Laju putar: 30 fps putar / fps rekaman.
    var playbackRate: Double {
        30.0 / max(recordedFPS, 30)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        player.isMuted = true  // pratinjau saja; file asli tetap beraudio
        player.actionAtItemEnd = .pause
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        player.play()
        player.rate = Float(playbackRate)
        return controller
    }

    func updateUIViewController(
        _ uiViewController: AVPlayerViewController, context: Context
    ) {
        // Jaga rate tetap lambat bila sistem me-reset-nya (mis. setelah
        // pause/play lewat kontrol).
        if let player = uiViewController.player,
           player.timeControlStatus == .playing,
           abs(Double(player.rate) - playbackRate) > 0.01 {
            player.rate = Float(playbackRate)
        }
    }
}
