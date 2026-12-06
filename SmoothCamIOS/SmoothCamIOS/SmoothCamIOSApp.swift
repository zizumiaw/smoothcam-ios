import SwiftData
import SwiftUI

/// LiquidCam — clean-room iOS rebuild of the SmoothCam v5.1 "Liquid Glass"
/// camera feature set. Working title only; final brand is decided later
/// (replica-brand). M1: SwiftData ModelContainer + alur nyata S01 → S02.
@main
struct SmoothCamIOSApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(for: [
            DeviceProfile.self,
            Lens.self,
            CaptureSession.self,
            DiagnosticReport.self,
            AppPreferences.self,
        ])
    }
}
