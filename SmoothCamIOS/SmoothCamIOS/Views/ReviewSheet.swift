// ReviewSheet.swift — S11 capture review (komponen 18).
//
// Review sheet minimal (keputusan architect): thumbnail hasil, mode,
// pengaturan (lensa/resolusi/fps), tombol Bagikan, Buka di Foto, Hapus
// (dengan konfirmasi), Ambil ulang. TIDAK ada galeri di dalam aplikasi —
// file tinggal di Photos, SwiftData hanya menyimpan metadata.
// "Buka di Foto" memakai photos-redirect:// (skema tak resmi tapi umum);
// bila gagal dibuka, tampilkan pemberitahuan bahwa hasil sudah tersimpan.

import SwiftUI
import UIKit

struct ReviewSheet: View {
    let item: ReviewItem
    let store: CaptureStore
    var onClose: () -> Void

    @State private var showShare = false
    /// PERBAIKAN 10 Des 2026 — tiga `.alert` terpisah di view yang sama
    /// (konfirmasi hapus, fallback buka Foto, error hapus) punya masalah
    /// yang sama seperti sheet ganda di CameraView: hanya satu presentasi
    /// alert yang tampil, jadi alert yang salah bisa muncul atau konfirmasi
    /// hapus tidak pernah tampil. Sekarang satu `.alert(item:)` + enum.
    @State private var activeAlert: ReviewAlert?
    @State private var isDeleting = false

    private var session: CaptureSession { item.session }

    var body: some View {
        VStack(alignment: .leading, spacing: .dsSpace4) {
            thumbnail
            metadata
            Spacer()
            actions
        }
        .padding(.dsSpace5)
        .background(Color.dsBackground)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showShare) {
            ActivityView(activityItems: shareItems)
        }
        // PERBAIKAN 10 Des 2026 — satu alert untuk ketiga kondisi (lihat
        // komentar di activeAlert); isi dipilih dari enum supaya alert yang
        // tampil selalu yang diminta tombolnya.
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .deleteConfirm:
                Alert(
                    title: Text("Hapus hasil ini?"),
                    message: Text("Hasil ini juga dihapus dari Foto. Tindakan ini tidak bisa dibatalkan."),
                    primaryButton: .destructive(Text("Hapus")) { deleteResult() },
                    secondaryButton: .cancel(Text("Batal"))
                )
            case .openPhotosFallback:
                Alert(
                    title: Text("Sudah tersimpan di Foto"),
                    message: Text("Aplikasi Foto tidak bisa dibuka dari sini, tapi hasilmu sudah tersimpan di perpustakaan Foto."),
                    dismissButton: .cancel(Text("OK"))
                )
            case .deleteError(let message):
                Alert(
                    title: Text("Gagal menghapus"),
                    message: Text(message),
                    dismissButton: .cancel(Text("OK"))
                )
            }
        }
    }

    /// PERBAIKAN 10 Des 2026 — semua alert ReviewSheet lewat satu enum
    /// (lihat komentar di activeAlert).
    private enum ReviewAlert: Identifiable, Equatable {
        case deleteConfirm
        case openPhotosFallback
        case deleteError(String)

        var id: String {
            switch self {
            case .deleteConfirm: return "deleteConfirm"
            case .openPhotosFallback: return "openPhotosFallback"
            case .deleteError(let message): return "deleteError-\(message)"
            }
        }
    }

    // MARK: Thumbnail + metadata

    private var thumbnail: some View {
        Group {
            // M3: hasil Slo-Mo diputar lambat di dalam app (rate 30/fps
            // rekaman, audio pratinjau dimatikan — file asli tetap beraudio).
            if session.mode == .slowMotion, let videoURL = item.videoURL {
                VStack(spacing: .dsSpace2) {
                    SlowMotionReviewPlayer(
                        url: videoURL, recordedFPS: Double(session.fps)
                    )
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .frame(maxHeight: 400)
                    .clipShape(.rect(cornerRadius: .dsRadiusLG))
                    Text("Putar lambat \(slowMotionRateText) · audio pratinjau dimatikan (file asli tetap beraudio)")
                        .font(.dsCaption)
                        .foregroundStyle(Color.dsTextMuted)
                        .multilineTextAlignment(.center)
                }
            } else if let image = thumbnailImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                ZStack {
                    Color.dsSurfaceDark
                    Image(systemName: session.mode == .video ? "video.fill" : "photo.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.dsTextMutedOnDark)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(thumbnailAspectRatio, contentMode: .fit)
        .clipShape(.rect(cornerRadius: .dsRadiusLG))
        .accessibilityLabel("Hasil \(modeName)")
    }

    /// Rasio boks thumbnail: 16:9 untuk foto/video biasa; nil untuk
    /// Slo-Mo (player 9:16 mengatur rasionya sendiri, M3).
    private var thumbnailAspectRatio: CGFloat? {
        if session.mode == .slowMotion, item.videoURL != nil { return nil }
        return 16 / 9
    }

    private var thumbnailImage: UIImage? {
        if let image = item.image { return image }
        if let data = session.thumbnailData { return UIImage(data: data) }
        return nil
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: .dsSpace2) {
            Text(modeName)
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            metadataRow(label: "Lensa", value: lensName)
            metadataRow(label: "Resolusi", value: "\(session.resolution) · \(session.fps) fps")
            if let duration = session.durationS {
                metadataRow(label: "Durasi", value: String(format: "%.1f dtk", duration))
            }
            if session.mode == .slowMotion {
                metadataRow(label: "Putar lambat", value: slowMotionRateText)
            }
            // M3: video pipeline AVAssetWriter (efek dibakar) vs standar.
            if item.pipelineUsed {
                metadataRow(label: "Efek video", value: "Dibakar ke video")
            }
            if let note = item.pipelineNote {
                Text(note)
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsTextMuted)
            }
            if let engine = session.engine {
                metadataRow(label: "Mesin", value: engine == .ai ? "AI penuh" : "Lite")
            }
        }
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.dsFootnote)
                .foregroundStyle(Color.dsTextMuted)
            Spacer()
            Text(value)
                .font(.dsFootnote)
                .foregroundStyle(Color.dsText)
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: .dsSpace3) {
            Button("Bagikan") { showShare = true }
                .buttonStyle(.borderedProminent)
                .tint(Color.dsAccent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)

            Button("Buka di Foto") { openInPhotos() }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(maxWidth: .infinity)

            HStack(spacing: .dsSpace3) {
                Button(role: .destructive) { activeAlert = .deleteConfirm } label: {
                    Label("Hapus", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isDeleting)

                Button { onClose() } label: {
                    Label("Ambil ulang", systemImage: "camera.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private var shareItems: [Any] {
        if let image = item.image { return [image] }
        if let url = item.videoURL { return [url] }
        return []
    }

    private func openInPhotos() {
        guard let url = URL(string: "photos-redirect://") else {
            activeAlert = .openPhotosFallback
            return
        }
        UIApplication.shared.open(url) { opened in
            if !opened { activeAlert = .openPhotosFallback }
        }
    }

    private func deleteResult() {
        isDeleting = true
        Task {
            do {
                if let localID = session.photoAssetLocalID ?? session.videoAssetLocalID {
                    try await PhotoLibraryService.deleteAsset(localIdentifier: localID)
                }
                store.deleteCapture(session)
                onClose()
            } catch {
                // Hapus dari Photos butuh akses penuh; dengan add-only
                // saja penghapusan gagal — sampaikan, jangan diam-diam.
                activeAlert = .deleteError(error.localizedDescription)
            }
            isDeleting = false
        }
    }

    // MARK: Labels

    /// Laju putar lambat Slo-Mo: 30 / fps rekaman (240 fps → 0,13×).
    private var slowMotionRateText: String {
        String(format: "%.2f×", 30.0 / Double(max(session.fps, 30)))
    }

    private var modeName: String {
        switch session.mode {
        case .timeLapse: return "Time-Lapse"
        case .slowMotion: return "Slo-Mo"
        case .cinematic: return "Cinematic"
        case .video: return "Video"
        case .photo: return "Foto"
        case .portrait: return "Portrait"
        case .pro: return "Pro"
        case .filter: return "Filter"
        }
    }

    private var lensName: String {
        switch session.lens?.type {
        case .ultrawide: return "Ultrawide · 0.5x"
        case .wide: return "Wide · 1.0x"
        case .tele: return "Tele"
        case .front: return "Depan"
        case .none: return "Tidak diketahui"
        }
    }
}

// MARK: - Share sheet (UIActivityViewController)

struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController, context: Context
    ) {}
}
