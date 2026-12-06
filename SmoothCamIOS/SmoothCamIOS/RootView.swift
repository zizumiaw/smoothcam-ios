import SwiftData
import SwiftUI

/// Root M1: alur nyata S01 → S02.
/// - Belum ada DeviceProfile (first launch) → AuditView (S01).
/// - Sudah ada → CameraView (S02) dengan profil hasil audit.
/// Baris AppPreferences singleton dibuat di sini supaya ada untuk M2+.
/// Pruning 100 sesi (M4): sekali saat launch + tiap app masuk background.
struct RootView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \DeviceProfile.auditDate, order: .reverse)
    private var profiles: [DeviceProfile]
    @State private var permissions = PermissionsService()

    var body: some View {
        Group {
            if let profile = profiles.first {
                CameraView(
                    profile: profile,
                    permissions: permissions,
                    modelContext: modelContext
                )
            } else {
                AuditView()
            }
        }
        .task {
            // Pastikan baris preferensi tunggal ada (default dari schema).
            _ = SettingsStore.loadOrCreate(in: modelContext)
            // Pruning sekali saat launch (M4).
            CaptureStore(context: modelContext).pruneOldSessions()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Pruning tiap app masuk background (M4) — file di Photos aman.
            if newPhase == .background {
                CaptureStore(context: modelContext).pruneOldSessions()
            }
        }
    }
}

#Preview {
    RootView()
        .modelContainer(for: [DeviceProfile.self, Lens.self, CaptureSession.self, DiagnosticReport.self, AppPreferences.self], inMemory: true)
}
