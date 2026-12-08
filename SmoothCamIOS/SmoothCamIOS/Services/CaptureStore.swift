// CaptureStore.swift — Data layer untuk CaptureSession (metadata hasil).
//
// File foto/video tinggal di Photos (PHAsset); SwiftData hanya menyimpan
// metadata + localIdentifier + thumbnail kecil (≤200 KB, untuk review
// sheet S11). Pruning 100 sesi terakhir (M4): metadata di luar 100
// terakhir dihapus otomatis saat launch + saat app masuk background —
// file di Photos TIDAK ikut dihapus.

import Foundation
import SwiftData

@MainActor
final class CaptureStore {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    @discardableResult
    func saveCapture(
        mode: CameraMode,
        lens: Lens?,
        stabilizationMode: StabilizationMode = .hardware,
        apertureF: Double? = nil,
        engine: EngineTier? = nil,
        durationS: Double? = nil,
        resolution: String,
        fps: Int,
        photoAssetLocalID: String? = nil,
        videoAssetLocalID: String? = nil,
        thumbnailData: Data? = nil
    ) -> CaptureSession {
        // Lensa TIDAK dipasang di init: SwiftData MENJEBAK bila relasi
        // disetel sebelum objeknya dimasukkan ke ModelContext (crash
        // audit 7–8 Des 2026 — lihat DiagnosticsService). Urutan wajib:
        // buat session tanpa lens, insert, baru pasang lens.
        let session = CaptureSession(
            mode: mode,
            stabilizationMode: stabilizationMode,
            apertureF: apertureF,
            engine: engine,
            durationS: durationS,
            resolution: resolution,
            fps: fps,
            photoAssetLocalID: photoAssetLocalID,
            videoAssetLocalID: videoAssetLocalID,
            thumbnailData: thumbnailData
        )
        context.insert(session)
        session.lens = lens
        try? context.save()
        return session
    }

    func deleteCapture(_ session: CaptureSession) {
        context.delete(session)
        try? context.save()
    }

    func recentCaptures(limit: Int = 20) -> [CaptureSession] {
        var descriptor = FetchDescriptor<CaptureSession>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Hapus metadata CaptureSession di luar `keep` sesi terakhir
    /// (arsitektur: maksimal 100 sesi). Mengembalikan jumlah yang dihapus.
    /// File foto/video di Photos TIDAK ikut dihapus — hanya baris metadata
    /// SwiftData (thumbnail kecil ikut terhapus bersama barisnya).
    /// Dipanggil sekali saat launch + saat app masuk background (RootView).
    @discardableResult
    func pruneOldSessions(keep: Int = 100) -> Int {
        let descriptor = FetchDescriptor<CaptureSession>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let all = (try? context.fetch(descriptor)) ?? []
        guard all.count > keep else { return 0 }
        let excess = all.dropFirst(keep)
        for session in excess {
            context.delete(session)
        }
        try? context.save()
        return excess.count
    }
}
