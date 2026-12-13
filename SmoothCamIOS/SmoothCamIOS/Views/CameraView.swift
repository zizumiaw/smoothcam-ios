// CameraView.swift — S02 camera viewfinder (F01–F09).
//
// M2: carousel 8 mode (S03) + panel per mode (Cinematic S04 / Pro S05 /
// Filter S06 / Stabilisasi S07) + slider zoom (S08) + overlay grid/leveler/
// histogram (S09) + Mirror & ganti kamera + Liquid Glass di semua kontrol
// + transisi blur antar mode/kamera (komponen 23).
// M1: preview live + jepret foto + rekam video + switch mode Photo/Video
// (segmented; carousel 8 mode penuh = M2 — selesai di sini).
// Izin: sheet penjelasan saat .notDetermined, layar denied saat ditolak,
// tombol minta izin ulang bila pengguna menunda.

import AVFoundation
import SwiftData
import SwiftUI

/// Referensi lemah Sendable ke PermissionsService — untuk memanggil
/// requestAll() dari Task tanpa mengirim `permissions` (bukan Sendable dan
/// bukan MainActor) melintasi domain isolasi. Pola yang sama seperti
/// WeakBokeh / WeakProcessor yang sudah lolos kompilasi.
private struct WeakPermissions: @unchecked Sendable {
    weak var service: PermissionsService?
}

struct CameraView: View {
    let profile: DeviceProfile
    let permissions: PermissionsService
    let modelContext: ModelContext

    @Query(sort: \AppPreferences.createdAt) private var prefsList: [AppPreferences]
    @StateObject private var engine: CaptureEngine
    // PERBAIKAN 13 Des 2026 (tombol bawah tidak responsif v10): CameraView
    // TIDAK lagi meng-observe stabilization/processor/bokeh langsung —
    // publish gyro/histogram/bokeh sebelumnya mengevaluasi ulang seluruh
    // body termasuk bottomControls (shutter+carousel+slider) 5–60x/dtk.
    // Observasi dipindah ke host kecil di akhir file (LevelerHost,
    // HistogramHost, FocusHost, PreviewHost, CinematicPanelHost) supaya
    // invalidasi hanya mengenai subtree-nya.

    @State private var cinematic = CinematicSettings()
    @State private var stabilizationSettings = StabilizationSettings()
    @State private var proSettings = ProSettings()
    @State private var selectedFilter: FilterID = .natural
    /// PERBAIKAN 10 Des 2026 — satu-satunya state presentasi sheet di
    /// CameraView. Sebelumnya ada EMPAT `.sheet` terpisah di view yang sama
    /// (izin, review, diagnostik, pengaturan) — SwiftUI hanya bisa
    /// menampilkan satu sheet per view, jadi modifier-modifier itu berebut
    /// slot presentasi dan sheet TERAKHIR (Pengaturan) yang tampil walau
    /// pemicunya sheet lain (mis. reviewItem habis jepret) — plus pemicu
    /// aslinya tetap aktif sehingga sheet muncul lagi tiap kali ditutup
    /// ("settingan muncul terus"). Sekarang satu `.sheet(item:)` + enum:
    /// yang tampil selalu sesuai pemicu, dan sekali ditutup tidak muncul
    /// lagi sampai dibuka manual.
    @State private var activeSheet: CameraSheet?
    /// PERBAIKAN 10 Des 2026 — sheet penjelasan izin hanya ditampilkan
    /// otomatis SEKALI per kemunculan CameraView. Sebelumnya
    /// ensurePermissionsAndStart() mengeset showPermissionSheet = true di
    /// setiap jalan `.task(id:)` selama kamera .notDetermined, jadi sheet
    /// bisa muncul lagi setelah pengguna menekan "Nanti saja".
    @State private var didShowPermissionSheet = false
    @State private var showStabilizationPanel = false
    /// PERBAIKAN 13 Des 2026 (instruksi xel): panel mode yang sedang
    /// terbuka bisa disembunyikan lewat ikon chevron di atas panel
    /// supaya tidak menghalangi preview video. State sesi saja;
    /// ganti mode / buka panel stabilisasi menampilkannya lagi.
    @State private var isModePanelHidden = false
    @State private var isTransitioning = false
    @State private var now = Date()
    @State private var blink = false
    /// Detik terakhir timer rekam yang diumumkan VoiceOver (komponen 1:
    /// timer diumumkan tiap 10 detik, bukan tiap detik).
    /// PERBAIKAN 10 Des 2026.
    @State private var lastTimerAnnouncement = -1

    private var preferences: AppPreferences? { prefsList.first }

    private var effectiveEngine: EngineTier {
        preferences?.engineOverride ?? profile.recommendedEngine
    }

    private var isLiteTier: Bool { profile.recommendedEngine == .lite }

    init(profile: DeviceProfile, permissions: PermissionsService, modelContext: ModelContext) {
        self.profile = profile
        self.permissions = permissions
        self.modelContext = modelContext
        let engine = CaptureEngine(
            store: CaptureStore(context: modelContext), profile: profile
        )
        _engine = StateObject(wrappedValue: engine)
    }

    var body: some View {
        contentWithModeHandlers
    }

    private var contentWithStateHandlers: some View {
        contentWithObservers
            .onChange(of: engine.toastMessage) { _, newValue in handleToastMessage(newValue) }
            .onChange(of: preferences?.histogramEnabled) { _, newValue in handleHistogramToggleChange(newValue) }
            .onChange(of: preferences?.perModeTogglesJSON) { _, newValue in handlePerModeTogglesChange(newValue) }
            // onChange isLevel pindah ke LevelerHost (isolasi subtree).
    }

    private var contentWithModeHandlers: some View {
        contentWithStateHandlers
            .onChange(of: engine.mode) { _, newMode in handleModeChange(newMode) }
            // PERBAIKAN 11 Des 2026 (build #96): ReviewItem tidak Equatable
            // (berisi CaptureSession + UIImage) sehingga .onChange(of:)
            // tidak bisa mengamati item-nya langsung — amati id-nya (UUID,
            // Equatable) dan baca item terbaru dari engine di handler.
            // Perilaku sama: id berubah tiap item baru / jadi nil.
            .onChange(of: engine.reviewItem?.id) { _, _ in handleReviewItemChange(engine.reviewItem) }
            .onChange(of: activeSheet) { oldValue, newValue in handleActiveSheetChange(old: oldValue, new: newValue) }
            .onAppear(perform: loadSettingsFromPreferences)
    }

    // MARK: - Handler onChange/onReceive (PERBAIKAN 11 Des 2026, build #95)
    //
    // Isi closure onChange/onReceive dipindah ke fungsi bernama supaya tiap
    // closure di body tinggal satu baris — type-checker Swift gagal di
    // build #94/#95 karena closure kompleks di dalam rantai modifier, dan
    // pemecahan body saja (build #94) belum cukup. Logika di bawah ini
    // TIDAK berubah, hanya dipindah dari closure inline.
    private func handleToastMessage(_ message: String?) {
        guard let message else { return }
        Task {
            // PERBAIKAN 10 Des 2026 (komponen 22): toast auto-dismiss
            // 5 detik (sebelumnya 4 detik).
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // M4: hanya hapus bila toast-nya MASIH pesan yang sama —
            // toast baru yang datang dalam 5 detik tidak boleh ikut
            // terhapus oleh timer toast lama.
            if engine.toastMessage == message {
                engine.toastMessage = nil
            }
        }
    }

    private func handleHistogramToggleChange(_ newValue: Bool?) {
        // Toggle histogram GLOBAL berubah — terapkan nilai EFEKTIF
        // untuk mode aktif (M3: override per-mode mengalahkan global).
        // setHistogramEnabled mempertahankan perilaku M2 (rekonfigurasi
        // ringan; ditunda + toast saat merekam).
        if newValue != nil {
            engine.setHistogramEnabled(effectiveHistogram)
        }
    }

    private func handlePerModeTogglesChange(_ newValue: Data?) {
        // Toggle per-mode berubah (dari DiagnosticsView) — terapkan
        // histogram efektif untuk mode aktif (M3).
        if newValue != nil {
            engine.setHistogramEnabled(effectiveHistogram)
        }
    }

    private func handleLevelChange(_ isLevel: Bool) {
        // Haptic pendek saat leveler mencapai 0° (komponen 9).
        if isLevel {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func handleModeChange(_ newMode: CameraMode) {
        // Panel mode baru selalu tampil dulu (sembunyi hanya untuk
        // panel yang sedang terbuka saat ikon diketuk).
        isModePanelHidden = false
        // Mode baru: muat filter per-mode + sinkronkan engine.
        if let preferences {
            selectedFilter = SettingsStore.filter(for: newMode, in: preferences)
        }
        syncEngineSettings()
    }

    private func handleReviewItemChange(_ item: ReviewItem?) {
        // PERBAIKAN 10 Des 2026 — reviewItem (di-set engine tiap
        // foto/video selesai disimpan) kini masuk antrean sheet tunggal,
        // bukan `.sheet` sendiri yang berebut slot dengan sheet
        // Pengaturan. Bila tidak ada sheet terbuka, tampilkan review;
        // bila ada (mis. Pengaturan sedang dibuka), review menunggu
        // sampai sheet itu ditutup (diambil di onChange activeSheet).
        if let item {
            if activeSheet == nil {
                activeSheet = .review(item)
            }
        } else if case .review = activeSheet {
            // Review ditutup dari dalam ("Ambil ulang" / "Hapus") —
            // tutup sheet-nya; berkas temp dibersihkan di bawah.
            activeSheet = nil
        }
    }

    private func handleActiveSheetChange(old oldValue: CameraSheet?, new newValue: CameraSheet?) {
        // PERBAIKAN 10 Des 2026 — pengganti onDismiss sheet review lama:
        // sheet review yang ditutup (geser ke bawah / tombol) harus
        // membersihkan reviewItem + file temp video, kalau tidak
        // reviewItem yang masih ter-set akan memunculkan sheet lagi.
        guard newValue == nil, let old = oldValue else { return }
        if case .review = old {
            engine.discardReviewTempFile()
        }
        // PERBAIKAN 13 Des 2026 (menu kurva zoom): Pengaturan yang baru
        // ditutup bisa mengubah kurva/kecepatan zoom — sinkronkan ke
        // engine sekarang juga. Slider membaca kurva langsung dari
        // preferensi, tapi ramp ZoomController hanya diperbarui lewat
        // syncEngineSettings().
        if case .settings = old {
            syncEngineSettings()
        }
        // Review yang tertunda saat sheet lain ditutup → tampilkan
        // sekarang (ditunda satu tick supaya tidak presentasi di tengah
        // animasi dismiss sheet sebelumnya).
        if let item = engine.reviewItem {
            Task { @MainActor in
                if activeSheet == nil {
                    activeSheet = .review(item)
                }
            }
        }
    }

    private func handleTimerTick(_ date: Date) {
        // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa ditekan"):
        // `now` (elapsed rekaman, formattedElapsed) dan `blink` (titik
        // merah) hanya dipakai saat merekam — di luar rekaman timer 0,5
        // dtk tidak boleh menginvalidasi seluruh CameraView 2x/dtk.
        guard engine.isRecording else { return }
        now = date
        blink.toggle()
        // PERBAIKAN 10 Des 2026 (komponen 1): umumkan timer rekam
        // tiap 10 detik via VoiceOver.
        if engine.isRecording, let start = engine.recordingStartedAt {
            let elapsed = Int(date.timeIntervalSince(start))
            if elapsed % 10 == 0, elapsed != lastTimerAnnouncement {
                lastTimerAnnouncement = elapsed
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "Merekam, \(elapsed / 60) menit \(elapsed % 60) detik"
                )
            }
        }
    }

    // MARK: - Pemecahan body (PERBAIKAN 11 Des 2026, build #94)
    //
    // Type-checker Swift tidak sanggup memeriksa `body` sebagai satu
    // ekspresi raksasa ("unable to type-check this expression in
    // reasonable time") — body dipecah jadi sub-view supaya tiap ekspresi
    // cukup kecil. Perilaku TIDAK berubah: urutan modifier sama persis
    // dengan body sebelum pemecahan.
    private var cameraContent: some View {
        Group {
            switch permissions.camera {
            case .authorized:
                viewfinder
            case .denied, .restricted:
                PermissionDeniedView(permissions: permissions)
            case .notDetermined:
                permissionPendingView
            @unknown default:
                permissionPendingView
            }
        }
    }

    private var contentWithSheet: some View {
        cameraContent
            // PERBAIKAN 10 Des 2026 — SATU `.sheet(item:)` untuk keempat layar
            // (dulu empat `.sheet` terpisah di view yang sama; slot presentasi
            // direbut sheet terakhir = Pengaturan, sehingga "settingan muncul
            // terus" tiap ada pemicu sheet lain). Isi dipilih dari enum, jadi
            // yang tampil selalu sesuai pemicu.
            .sheet(item: $activeSheet) { sheetContent($0) }
    }

    private var contentWithObservers: some View {
        contentWithSheet
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.willEnterForegroundNotification
                )
            ) { _ in
                permissions.refresh()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: ProcessInfo.thermalStateDidChangeNotification
                )
            ) { _ in
                // Suhu berubah (M4) — engine menurunkan/memulihkan kualitas.
                engine.applyThermalState(ProcessInfo.processInfo.thermalState)
            }
            .task(id: permissions.camera) {
                await ensurePermissionsAndStart()
            }
            .onReceive(
                Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            ) { handleTimerTick($0) }
    }

    /// Isi sheet tunggal CameraView (izin / review / diagnostik / pengaturan).
    @ViewBuilder
    private func sheetContent(_ sheet: CameraSheet) -> some View {
        switch sheet {
        case .permission:
            PermissionExplanationView(
                permissions: permissions,
                onRequest: {
                    activeSheet = nil
                    let box = WeakPermissions(service: permissions)
                    Task { await box.service?.requestAll() }
                },
                onCancel: { activeSheet = nil }
            )
        case .review(let item):
            ReviewSheet(
                item: item,
                store: CaptureStore(context: modelContext),
                onClose: { engine.reviewItem = nil }
            )
        case .diagnostics:
            if let preferences {
                DiagnosticsView(
                    profile: profile,
                    preferences: preferences,
                    modelContext: modelContext,
                    engine: engine
                )
            } else {
                sheetLoadingView("Memuat diagnostik…")
            }
        case .settings:
            if let preferences {
                SettingsView(
                    profile: profile,
                    preferences: preferences,
                    modelContext: modelContext
                )
            } else {
                sheetLoadingView("Memuat pengaturan…")
            }
        }
    }

    // MARK: - Sheet tunggal (PERBAIKAN 10 Des 2026)

    /// Satu-satunya sheet di CameraView — lihat komentar di activeSheet.
    /// Satu modifier `.sheet(item:)` untuk keempat layar (izin, review,
    /// diagnostik, pengaturan) supaya tidak ada lagi yang berebut slot
    /// presentasi dan menampilkan sheet yang salah.
    private enum CameraSheet: Identifiable, Equatable {
        case permission
        case review(ReviewItem)
        case diagnostics
        case settings

        var id: String {
            switch self {
            case .permission: return "permission"
            case .review(let item): return "review-\(item.id.uuidString)"
            case .diagnostics: return "diagnostics"
            case .settings: return "settings"
            }
        }

        static func == (lhs: CameraSheet, rhs: CameraSheet) -> Bool {
            switch (lhs, rhs) {
            case (.permission, .permission),
                 (.diagnostics, .diagnostics),
                 (.settings, .settings):
                return true
            case (.review(let a), .review(let b)):
                return a.id == b.id
            default:
                return false
            }
        }
    }

    /// Satu-satunya jalan membuka sheet (tombol manual + pemicu otomatis).
    /// Membuka sheet izin lewat sini sekaligus menandai sudah ditampilkan,
    /// supaya auto-show di ensurePermissionsAndStart() tidak mengulanginya.
    private func openSheet(_ sheet: CameraSheet) {
        if sheet == .permission {
            didShowPermissionSheet = true
        }
        activeSheet = sheet
    }

    /// Isi darurat bila baris AppPreferences belum ada saat sheet dibuka
    /// (sebelumnya: sheet kosong tanpa penjelasan).
    private func sheetLoadingView(_ text: String) -> some View {
        VStack(spacing: .dsSpace3) {
            ProgressView()
            Text(text)
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.dsBackground)
    }

    // MARK: - Sinkronisasi pengaturan → engine

    /// Toggle alat bantu EFEKTIF untuk mode aktif (M3 — per-mode, jatuh
    /// ke global bila mode belum diatur khusus).
    private var effectiveGrid: Bool {
        guard let preferences else { return false }
        return SettingsStore.toolToggle(.grid, for: engine.mode, in: preferences)
    }

    private var effectiveLeveler: Bool {
        guard let preferences else { return true }
        return SettingsStore.toolToggle(.leveler, for: engine.mode, in: preferences)
    }

    private var effectiveHistogram: Bool {
        guard let preferences else { return false }
        return SettingsStore.toolToggle(.histogram, for: engine.mode, in: preferences)
    }

    private func loadSettingsFromPreferences() {
        guard let preferences else { return }
        cinematic = SettingsStore.cinematicSettings(of: preferences)
        stabilizationSettings = SettingsStore.stabilizationSettings(of: preferences)
        selectedFilter = SettingsStore.filter(for: engine.mode, in: preferences)
        engine.setStabilizationMode(stabilizationSettings.mode)
        engine.setMirrorEnabled(preferences.mirrorEnabled)
        syncEngineSettings()
    }

    private func syncEngineSettings() {
        guard let preferences else { return }
        engine.updateSettings(
            cinematic: cinematic,
            filter: selectedFilter,
            histogramEnabled: effectiveHistogram,
            effectiveEngine: effectiveEngine,
            zoomCurve: SettingsStore.zoomCurve(of: preferences)
        )
    }

    private func saveCinematic() {
        guard let preferences else { return }
        SettingsStore.saveCinematic(cinematic, to: preferences, in: modelContext)
        syncEngineSettings()
    }

    private func saveStabilization() {
        guard let preferences else { return }
        SettingsStore.saveStabilization(
            stabilizationSettings, to: preferences, in: modelContext
        )
        engine.setStabilizationMode(stabilizationSettings.mode)
    }

    private func changeMode(_ newMode: CameraMode) {
        guard newMode != engine.mode, !engine.isRecording else { return }
        isTransitioning = true
        showStabilizationPanel = false
        // PERBAIKAN 13 Des 2026 (tombol bawah tidak responsif): setMode →
        // configureSession sinkron memblokir main thread (estimasi
        // 100–500 ms); beri press feedback/haptic/blur satu frame dulu
        // supaya tap chip terasa langsung merespons.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            engine.setMode(newMode)
            try? await Task.sleep(nanoseconds: 200_000_000)
            isTransitioning = false
        }
    }

    private func switchCameraWithTransition() {
        guard !engine.isRecording else { return }
        isTransitioning = true
        engine.switchCamera()
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            isTransitioning = false
        }
    }

    /// PERBAIKAN 10 Des 2026 (lensa 0.5x): tap chip ultrawide juga
    /// memakai transisi blur 250ms seperti ganti kamera — cermin
    /// switchCameraWithTransition() di atas.
    private func switchToUltrawideWithTransition() {
        // PERBAIKAN 13 Des 2026 (slider zoom): saat merekam, tap detent
        // 0.5x tidak boleh diam — teruskan ke engine supaya toast-nya
        // keluar (kamera fisik tidak bisa ganti lensa di tengah
        // rekaman; jalur virtual ramp mulus tetap jalan). Tanpa
        // transisi blur karena tidak ada rekonfigurasi yang ditutupi.
        if engine.isRecording {
            engine.switchToUltrawide()
            return
        }
        isTransitioning = true
        engine.switchToUltrawide()
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            isTransitioning = false
        }
    }

    // MARK: Permission flow

    private func ensurePermissionsAndStart() async {
        permissions.refresh()
        if permissions.camera == .notDetermined {
            // PERBAIKAN 10 Des 2026 — tampilkan sheet penjelasan HANYA
            // sekali secara otomatis. Sebelumnya tiap jalan `.task(id:)`
            // mengeset showPermissionSheet = true selama kamera
            // .notDetermined, jadi sheet bisa muncul lagi setelah pengguna
            // menekan "Nanti saja". Jalur keluar tetap jelas: tombol
            // "Minta izin kamera" di bawah membuka sheet ini manual.
            if !didShowPermissionSheet {
                openSheet(.permission)
            }
            return
        }
        guard permissions.cameraGranted else { return }
        // Suhu saat ini menentukan batas kualitas awal (M4).
        engine.refreshThermalState()
        if engine.state == .idle {
            engine.configureSession(
                mode: .photo,
                lens: profile.lenses.first(where: { $0.type == .wide })
            )
            loadSettingsFromPreferences()
        }
        engine.startSession()
    }

    private var permissionPendingView: some View {
        VStack(spacing: .dsSpace5) {
            Spacer()
            Image(systemName: "camera.fill")
                .font(.system(size: 64))
                .foregroundStyle(Color.dsTextMutedOnDark)
            Text("Izin kamera diperlukan")
                .font(.dsTitle1)
                .foregroundStyle(Color.dsTextOnDark)
            Text("Tanpa akses kamera, LiquidCam tidak bisa menampilkan viewfinder.")
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMutedOnDark)
                .multilineTextAlignment(.center)
                .padding(.horizontal, .dsSpace5)
            Button("Minta izin kamera") {
                openSheet(.permission)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.dsAccent)
            .controlSize(.large)
            Spacer()
        }
        .padding(.dsSpace5)
        .background(Color.dsBackgroundDark)
    }

    // MARK: Viewfinder

    private var viewfinder: some View {
        ZStack {
            previewLayer
                .ignoresSafeArea()
                .blurTransition(isTransitioning)

            // Overlay diagnostik (S09) — di atas preview, di bawah kontrol.
            // M3: nilai EFEKTIF per-mode (override per-mode, else global).
            if effectiveGrid {
                GridOverlay()
                    .equatable()
                    .ignoresSafeArea()
            }
            FocusHost(
                bokeh: engine.processor.bokeh,
                focusPoint: engine.focusPoint,
                isFocusing: engine.isFocusing,
                showFaces: engine.mode == .cinematic
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                if effectiveLeveler {
                    LevelerHost(
                        stabilization: engine.stabilization,
                        onLevelChange: handleLevelChange
                    )
                    .padding(.top, .dsSpace2)
                }
                if effectiveHistogram {
                    HStack {
                        HistogramHost(processor: engine.processor)
                        Spacer()
                    }
                    .padding(.horizontal, .dsSpace4)
                    .padding(.top, .dsSpace2)
                }
                if let note = engine.fallbackNote {
                    statusChip(text: note, icon: "exclamationmark.triangle.fill", warning: true)
                        .padding(.top, .dsSpace2)
                }
                if let note = engine.thermalNote {
                    // M4: chip suhu — kualitas diturunkan bertahap saat panas.
                    statusChip(text: note, icon: "thermometer.sun.fill", warning: true)
                        .padding(.top, .dsSpace2)
                }
                if let note = engine.modeNote {
                    statusChip(text: note, icon: "info.circle.fill", warning: false)
                        .padding(.top, .dsSpace2)
                }
                if permissions.microphoneDenied {
                    statusChip(
                        text: "Mikrofon ditolak — video direkam tanpa suara",
                        icon: "mic.slash.fill", warning: true
                    )
                    .padding(.top, .dsSpace2)
                }
                if permissions.photosDenied {
                    // M4: Foto ditolak — hasil tidak bisa disimpan; viewfinder
                    // tetap jalan (preview), tapi simpan akan gagal. Banner
                    // + tombol Buka Pengaturan, bukan layar penuh.
                    photosDeniedBanner
                        .padding(.top, .dsSpace2)
                }
                Spacer(minLength: 0)
                if let toast = engine.toastMessage {
                    Text(toast)
                        .font(.dsFootnote)
                        .foregroundStyle(Color.dsTextOnDark)
                        .padding(.horizontal, .dsSpace4)
                        .padding(.vertical, .dsSpace2)
                        .background(Color.dsSurfaceDark, in: .rect(cornerRadius: .dsRadiusLG))
                        .padding(.bottom, .dsSpace3)
                }
                sideButtons
                bottomControls
                    .layoutPriority(1)
            }
            // PERBAIKAN 13 Des 2026 (shutter hilang saat panel Cinematic
            // terbuka): panel lama bersifat kaku sehingga VStack yang
            // luber terpusat vertikal dan membuang shutter ke luar layar.
            // Jangkar bawah membuat luberan ekstrem pergi ke atas; panel
            // sendiri kini satu-satunya elemen yang menyusut/scroll.
            .frame(maxHeight: .infinity, alignment: .bottom)

            // Error konfigurasi (mis. tidak ada kamera — Simulator):
            // tampilkan pesannya, bukan preview hitam tanpa penjelasan.
            if case .error(let message) = engine.state {
                VStack(spacing: .dsSpace3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.dsWarningOnDark)
                    Text(message)
                        .font(.dsBody)
                        .foregroundStyle(Color.dsTextOnDark)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, .dsSpace5)
                    // PERBAIKAN 11 Des 2026 (v6 "semua menu tidak bisa
                    // ditekan"): state .error terminal tanpa retry —
                    // tombol ini mengonfigurasi ulang kamera.
                    Button("Coba lagi") {
                        engine.retryConfiguration()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.dsAccent)
                }
            }
        }
        .background(Color.dsBackgroundDark)
    }

    /// Preview: olahan (MTKView, bokeh/filter/MGC) bila pemrosesan aktif,
    /// else preview standar (AVCaptureVideoPreviewLayer, nol overhead).
    /// PERBAIKAN 13 Des 2026: dibungkus PreviewHost yang meng-observe
    /// stabilization sendiri — publish horizon gyro hanya menginvalidasi
    /// preview, bukan seluruh CameraView/bottomControls.
    private var previewLayer: some View {
        PreviewHost(engine: engine, stabilization: engine.stabilization)
    }

    private var topBar: some View {
        HStack {
            statusChip(
                text: engine.state == .ready
                    ? "\(engine.resolutionLabel) · \(engine.fps) fps"
                    : "Menyiapkan kamera…",
                icon: nil, warning: false
            )
            Spacer()
            if engine.isRecording {
                recordingChip
            }
            statusChip(
                text: effectiveEngine == .ai ? "AI penuh" : "Mode Lite",
                icon: nil, warning: false
            )
            Button {
                openSheet(.diagnostics)
            } label: {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: 16))
            }
            .buttonStyle(GlassCircleButtonStyle(diameter: 36, clarity: glassClarity))
            .accessibilityLabel("Diagnostik dan laporan kemampuan kamera")
            Button {
                openSheet(.settings)
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16))
            }
            .buttonStyle(GlassCircleButtonStyle(diameter: 36, clarity: glassClarity))
            .accessibilityLabel("Pengaturan Liquid Glass dan Mirror")
        }
        .padding(.horizontal, .dsSpace4)
        .padding(.top, .dsSpace2)
    }

    /// Tombol samping kanan: ganti kamera, Mirror (depan saja), stabilisasi.
    private var sideButtons: some View {
        HStack {
            Spacer()
            VStack(spacing: .dsSpace3) {
                Button {
                    switchCameraWithTransition()
                } label: {
                    Image(systemName: "camera.rotate.fill")
                        .font(.system(size: 18))
                }
                .buttonStyle(GlassCircleButtonStyle(diameter: 44, clarity: glassClarity))
                .disabled(engine.isRecording)
                .accessibilityLabel("Ganti kamera depan atau belakang")
                if engine.isFrontCamera {
                    Button {
                        guard let preferences else { return }
                        preferences.mirrorEnabled.toggle()
                        SettingsStore.save(preferences, in: modelContext)
                        engine.setMirrorEnabled(preferences.mirrorEnabled)
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 18))
                    }
                    .buttonStyle(GlassCircleButtonStyle(
                        diameter: 44,
                        isActive: engine.mirrorEnabled,
                        clarity: glassClarity
                    ))
                    .accessibilityLabel(
                        "Cerminkan foto depan, \(engine.mirrorEnabled ? "aktif" : "nonaktif")"
                    )
                }
                Button {
                    isModePanelHidden = false
                    showStabilizationPanel.toggle()
                } label: {
                    Image(systemName: "gyroscope")
                        .font(.system(size: 18))
                }
                .buttonStyle(GlassCircleButtonStyle(
                    diameter: 44,
                    isActive: showStabilizationPanel,
                    clarity: glassClarity
                ))
                .accessibilityLabel("Pengaturan stabilisasi")
            }
            .padding(.trailing, .dsSpace4)
        }
    }

    private var recordingChip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.dsDangerOnDark)
                .frame(width: 8, height: 8)
                .opacity(engine.isRecording && blink ? 0.25 : 1)
            Text(formattedElapsed)
                .font(.dsMono)
                .foregroundStyle(Color.dsTextOnDark)
        }
        .padding(.horizontal, .dsSpace3)
        .frame(height: 28)
        .background(Color.dsGlassDark, in: .capsule)
    }

    /// Banner saat akses Foto ditolak (M4): hasil jepretan/rekaman tidak
    /// bisa disimpan ke Photos sampai izin dinyalakan. Viewfinder tetap
    /// jalan — yang diblokir hanya penyimpanan, bukan preview.
    private var photosDeniedBanner: some View {
        HStack(spacing: .dsSpace2) {
            Image(systemName: "photo.slash.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.dsWarningOnDark)
            Text("Akses Foto ditolak — hasil tidak bisa disimpan")
                .font(.dsCaption)
                .foregroundStyle(Color.dsWarningOnDark)
                .lineLimit(1)
            Button("Buka Pengaturan") {
                permissions.openSettings()
            }
            .font(.dsCaption)
            .fontWeight(.semibold)
            .foregroundStyle(Color.dsTextOnDark)
        }
        .padding(.horizontal, .dsSpace3)
        .frame(height: 28)
        .background(Color.dsGlassDark, in: .capsule)
    }

    private func statusChip(text: String, icon: String?, warning: Bool) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(warning ? Color.dsWarningOnDark : Color.dsTextOnDark)
            }
            Text(text)
                .font(.dsCaption)
                .foregroundStyle(warning ? Color.dsWarningOnDark : Color.dsTextOnDark)
                .lineLimit(1)
        }
        .padding(.horizontal, .dsSpace3)
        .frame(height: 28)
        .background(Color.dsGlassDark, in: .capsule)
    }

    private var glassClarity: Double {
        let userClarity = preferences?.glassClarity ?? 0.75
        // Kaca hemat daya (Mode Lite dari audit S01): kejernihan dibatasi
        // 0,5 — blur lebih ringan, hemat daya (M2 menutup catatan M1).
        if profile.glassQuality == .powerSaving {
            return min(userClarity, 0.5)
        }
        return userClarity
    }

    // MARK: - Kontrol bawah

    /// True bila ada panel konteks yang memakan ruang vertikal. Dipakai
    /// untuk mengecilkan shutter hanya selama panel tampil. (Slider
    /// zoom pengganti roda tingginya tetap 82 pt di semua keadaan —
    /// lebih pendek dari roda 92/120 pt, jadi tidak perlu dikecilkan.)
    private var hasModePanel: Bool {
        showStabilizationPanel || engine.mode == .cinematic
            || engine.mode == .pro || engine.mode == .filter
    }

    /// Panel benar-benar tampil (ada panel + tidak disembunyikan).
    /// Shutter hanya mengecil selama panel tampil; saat disembunyikan
    /// preview lega dan shutter kembali Ø72.
    private var hasVisibleModePanel: Bool {
        hasModePanel && !isModePanelHidden
    }

    private var bottomControls: some View {
        VStack(spacing: .dsSpace3) {
            // PERBAIKAN 13 Des 2026 (instruksi xel): ikon chevron kaca
            // di baris sendiri tepat di atas panel (tidak menimpa
            // kontrol panel mana pun) untuk menyembunyikan/menampilkan
            // panel mode agar tidak menghalangi preview. Ikon tetap
            // ada saat panel disembunyikan; slider zoom, carousel, dan
            // shutter di bawahnya tidak ikut hilang. Baris ini hanya
            // ada bila mode ini punya panel.
            if hasModePanel {
                HStack {
                    Spacer()
                    Button {
                        DSHaptics.light()
                        withAnimation(.dsSpring) {
                            isModePanelHidden.toggle()
                        }
                    } label: {
                        Image(systemName: isModePanelHidden
                            ? "chevron.up" : "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .buttonStyle(GlassCircleButtonStyle(
                        diameter: 36,
                        isActive: isModePanelHidden,
                        clarity: glassClarity
                    ))
                    .accessibilityLabel(isModePanelHidden
                        ? "Tampilkan panel menu" : "Sembunyikan panel menu")
                }
                .padding(.horizontal, .dsSpace4)
            }
            if !isModePanelHidden {
                modePanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            // PERBAIKAN 13 Des 2026 (instruksi xel): roda zoom diganti
            // slider horizontal selebar kontrol bawah. Tingginya 82 pt
            // (roda lama 92 pt saat panel tampil / 120 pt tanpa panel),
            // jadi tumpukan bawah makin pendek dan shutter + carousel
            // tetap selalu terlihat (aturan layout v9).
            ZoomSlider(
                factor: engine.zoomFactor,
                onFactorChange: { engine.setZoomFactor($0) },
                range: engine.zoomRange,
                hasUltrawide: profile.lenses.contains(where: { $0.type == .ultrawide }),
                curve: preferences.map { SettingsStore.zoomCurve(of: $0) } ?? ZoomCurve(),
                onUltrawideTap: { switchToUltrawideWithTransition() },
                clarity: glassClarity
            )
            .equatable()
            .disabled(engine.state != .ready)
            .padding(.horizontal, .dsSpace4)
            ModeCarousel(
                selected: engine.mode,
                onSelect: { changeMode($0) },
                supportedModes: engine.supportedModes(),
                isRecording: engine.isRecording,
                clarity: glassClarity
            )
            .equatable()
            .padding(.horizontal, .dsSpace4)
            shutterButton
                // Safe area bawah sudah memberi jarak dari home
                // indicator; padding lama 32 pt ikut mendorong shutter
                // keluar saat panel tinggi.
                .padding(.bottom, .dsSpace4)
        }
    }

    /// Panel konteks per mode (di atas slider zoom). Panel besar adalah
    /// satu-satunya bagian kontrol bawah yang boleh menyusut: bila ruang
    /// sisa tidak cukup, isinya scroll internal dan shutter/carousel
    /// tetap di layar. FilterPicker dikecualikan karena tingginya tetap
    /// 120 pt dan sudah berupa ScrollView horizontal.
    @ViewBuilder
    private var modePanel: some View {
        if engine.mode == .filter && !showStabilizationPanel {
            modePanelContent
        } else {
            ViewThatFits(in: .vertical) {
                modePanelContent
                ScrollView(.vertical, showsIndicators: true) {
                    modePanelContent
                }
                .frame(minHeight: 150)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    @ViewBuilder
    private var modePanelContent: some View {
        if showStabilizationPanel {
            StabilizationPanel(
                mode: Binding(
                    get: { stabilizationSettings.mode },
                    set: {
                        stabilizationSettings.mode = $0
                        saveStabilization()
                    }
                ),
                hasGyroscope: profile.hasGyroscope,
                hasOIS: profile.hasOIS,
                clarity: glassClarity
            )
            .padding(.horizontal, .dsSpace4)
        } else {
            switch engine.mode {
            case .cinematic:
                // PERBAIKAN 13 Des 2026: host meng-observe bokeh/processor
                // sendiri — publish FPS/faceRects hanya menginvalidasi
                // panel, bukan bottomControls.
                CinematicPanelHost(
                    engine: engine,
                    settings: Binding(
                        get: { cinematic },
                        set: {
                            cinematic = $0
                            saveCinematic()
                        }
                    ),
                    effectiveEngine: effectiveEngine,
                    isLite: isLiteTier,
                    clarity: glassClarity,
                    onEngineChange: { tier in
                        guard let preferences else { return }
                        preferences.engineOverride = tier
                        SettingsStore.save(preferences, in: modelContext)
                        syncEngineSettings()
                    },
                    onCenterFocus: { engine.focusAtCenter() }
                )
                .padding(.horizontal, .dsSpace4)
            case .pro:
                if let limits = engine.proLimits {
                    ProPanel(
                        settings: Binding(
                            get: { proSettings },
                            set: { proSettings = $0 }
                        ),
                        limits: limits,
                        clampedFields: engine.clampedProFields,
                        clarity: glassClarity,
                        onApply: { engine.applyProSettings($0) },
                        onReset: {
                            engine.resetProToAuto()
                            proSettings = ProSettings()
                        }
                    )
                    .padding(.horizontal, .dsSpace4)
                }
            case .filter:
                FilterPicker(
                    selected: Binding(
                        get: { selectedFilter },
                        set: {
                            selectedFilter = $0
                            if let preferences {
                                SettingsStore.saveFilter(
                                    $0, for: .filter,
                                    in: preferences, context: modelContext
                                )
                            }
                            syncEngineSettings()
                        }
                    ),
                    isLite: isLiteTier,
                    frameProvider: { engine.processor.latestImage },
                    onSelect: { _ in }
                )
                .padding(.horizontal, .dsSpace4)
            default:
                EmptyView()
            }
        }
    }

    private var shutterButton: some View {
        Button(action: shutterTapped) {
            ZStack {
                Circle()
                    .stroke(Color.white, lineWidth: 4)
                    .frame(width: shutterDiameter, height: shutterDiameter)
                if engine.mode.isVideoMode {
                    if engine.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.dsDanger)
                            .frame(width: 28, height: 28)
                    } else {
                        Circle()
                            .fill(Color.dsDanger)
                            .frame(width: 56, height: 56)
                    }
                } else {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 56, height: 56)
                }
            }
        }
        // PERBAIKAN 10 Des 2026 (komponen 1): tekan 0.92 — helper
        // DSShutterPressStyle sudah ditambahkan di GlassViews.swift.
        .buttonStyle(DSShutterPressStyle())
        .disabled(engine.state != .ready || engine.captureInProgress)
        .accessibilityLabel(
            engine.mode.isVideoMode
                ? (engine.isRecording ? "Berhenti merekam" : "Mulai merekam")
                : "Ambil foto"
        )
    }

    /// Ø64 saat panel konteks aktif (memberi ruang), else Ø72.
    private var shutterDiameter: CGFloat {
        hasVisibleModePanel ? 64 : 72
    }

    private func shutterTapped() {
        // PERBAIKAN 10 Des 2026 (komponen 1): medium saat jepret,
        // heavy saat mulai/berhenti rekam.
        if engine.mode.isVideoMode {
            if engine.isRecording {
                DSHaptics.heavy()
                engine.stopRecording()
            } else {
                DSHaptics.heavy()
                engine.startRecording()
            }
        } else {
            DSHaptics.medium()
            engine.capturePhoto()
        }
    }

    private var formattedElapsed: String {
        guard let start = engine.recordingStartedAt else { return "00:00" }
        let elapsed = Int(now.timeIntervalSince(start))
        return String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
    }
}

// MARK: - Preview (UIViewRepresentable)

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    /// Apakah sesi sudah berjalan. Mirroring HANYA boleh disentuh setelah
    /// sesi berjalan (lihat updateUIView) — menyetel isVideoMirrored
    /// sebelum startRunning() selesai MELEMPAR NSException walau guard
    /// inputPorts + isVideoMirroringSupported lolos (log v4 9 Des 2026).
    var sessionRunning: Bool = false
    /// True saat engine sedang configureSession — mirroring tidak boleh
    /// disentuh selama konfigurasi terbuka (log crash v4, 9 Des 2026).
    var sessionConfiguring: Bool = false
    var mirrorEnabled: Bool = false
    var isFrontCamera: Bool = false
    /// Rotasi koreksi preview (derajat) untuk Soft EIS / Horizon Lock —
    /// diputar berlawanan arah miring supaya horizon tampak level.
    /// TANDA rotasi harus diverifikasi di perangkat (lihat build-log M2).
    var rotationDegrees: Double = 0
    /// Dipanggil dengan (devicePoint, viewPoint ternormalisasi).
    var onTap: ((CGPoint, CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.onTap = onTap
        // Mirror preview kamera depan (isVideoMirrored pada koneksi layer).
        // PERBAIKAN CRASH 9 Des 2026 (log SmoothCamIOS-2026-12-09-144722.ips,
        // SIGABRT 0,19 dtk setelah launch — v4 MASIH crash di titik yang
        // sama): guard v4 (inputPorts + isVideoMirroringSupported) LOLOS,
        // tapi setter isVideoMirrored tetap MELEMPAR NSException karena
        // sesi BELUM BERJALAN saat SwiftUI pertama kali memanggil
        // updateUIView (startRunning() masih antre di session queue).
        // Aturan baru: JANGAN PERNAH sentuh mirroring sebelum sesi berjalan.
        // Selama sesi belum jalan, preview mengandalkan
        // automaticallyAdjustsVideoMirroring (default true = cermin
        // otomatis kamera depan). Hanya setel bila nilai berubah.
        let wantMirror = mirrorEnabled && isFrontCamera
        if sessionRunning,
           !sessionConfiguring,
           context.coordinator.lastMirrorApplied != wantMirror,
           let connection = uiView.videoPreviewLayer.connection,
           !connection.inputPorts.isEmpty,
           connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = wantMirror
            context.coordinator.lastMirrorApplied = wantMirror
        }
        // Rotasi koreksi Soft EIS / Horizon (di sekitar tengah view).
        // UIKit y-down: sudut positif = searah jarum jam, sesuai definisi
        // koreksi visual StabilizationEngine.
        // PERBAIKAN 13 Des 2026 (zoom horizon tidak pas): skala
        // penutup eksak dari rect konten vs rect tujuan lewat rumus
        // bersama StabilizationEngine.coverScale. Di jalur standar
        // ini konten ter-clip persis ke bounds view dan tujuannya
        // bounds yang sama (layar penuh), jadi skalanya memang lebih
        // besar daripada preview olahan (aspek layar 19,5:9 vs video
        // 16:9) — jalur ini hanya fallback bila preview olahan
        // gagal; Horizon normal selalu lewat preview olahan.
        if rotationDegrees != 0 {
            let radians = CGFloat(rotationDegrees) * .pi / 180
            let cornerScale = StabilizationEngine.coverScale(
                contentSize: uiView.bounds.size,
                destinationSize: uiView.bounds.size,
                rotationDegrees: rotationDegrees
            )
            uiView.transform = CGAffineTransform(rotationAngle: radians)
                .scaledBy(x: cornerScale, y: cornerScale)
        } else {
            uiView.transform = .identity
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap)
    }

    final class Coordinator: NSObject {
        var onTap: ((CGPoint, CGPoint) -> Void)?
        /// Nilai mirror terakhir yang sudah diterapkan ke koneksi preview —
        /// supaya updateUIView tidak menyetel ulang isVideoMirrored di tiap
        /// update (tiap setel berisiko melempar bila koneksi belum siap).
        var lastMirrorApplied: Bool?

        init(onTap: ((CGPoint, CGPoint) -> Void)?) {
            self.onTap = onTap
        }

        @MainActor @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? PreviewView else { return }
            let location = gesture.location(in: view)
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }
            let viewPoint = CGPoint(
                x: location.x / bounds.width,
                y: location.y / bounds.height
            )
            // Konversi tepat via layer (memperhitungkan aspect-fill crop).
            let devicePoint = view.videoPreviewLayer
                .captureDevicePointConverted(fromLayerPoint: location)
            onTap?(devicePoint, viewPoint)
        }
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var videoPreviewLayer: AVCaptureVideoPreviewLayer {
        // swiftlint:disable:next force_cast
        layer as! AVCaptureVideoPreviewLayer
    }
}

// MARK: - Host isolasi subtree (PERBAIKAN 13 Des 2026, tombol bawah
// tidak responsif v10). CameraView tidak lagi meng-observe
// stabilization/processor/bokeh: publish frekuensi tinggi (gyro,
// histogram, FPS/faceRects bokeh) hanya menginvalidasi host kecil ini,
// bukan seluruh body termasuk bottomControls (shutter+carousel+slider).

private struct LevelerHost: View {
    @ObservedObject var stabilization: StabilizationEngine
    var onLevelChange: (Bool) -> Void

    var body: some View {
        LevelerView(
            rollDegrees: stabilization.rollDegrees,
            pitchDegrees: stabilization.pitchDegrees,
            isLevel: stabilization.isLevel,
            isHorizon360: stabilization.mode == .horizon360
        )
        .equatable()
        .onChange(of: stabilization.isLevel) { _, newValue in
            onLevelChange(newValue)
        }
    }
}

private struct HistogramHost: View {
    @ObservedObject var processor: VideoFrameProcessor

    var body: some View {
        HistogramView(histogram: processor.histogram)
            .equatable()
    }
}

private struct FocusHost: View {
    @ObservedObject var bokeh: BokehEngine
    var focusPoint: CGPoint?
    var isFocusing: Bool
    var showFaces: Bool

    var body: some View {
        FocusTargetView(
            focusPoint: focusPoint,
            isFocusing: isFocusing,
            faceRects: showFaces ? bokeh.faceRects : []
        )
        .equatable()
    }
}

private struct PreviewHost: View {
    let engine: CaptureEngine
    @ObservedObject var stabilization: StabilizationEngine

    /// Koreksi visual Horizon/Soft EIS: derajat positif = putar konten
    /// searah jarum jam. Kamera depan yang dicerminkan membalik arah
    /// visual. Hardware mode: 0 (stabilisasi AVFoundation yang bekerja).
    private var previewRotationDegrees: Double {
        // Sudut tampil terhaluskan yang sama dengan jalur rekaman;
        // target Hardware 0 sehingga koreksi meluruh halus saat
        // ganti mode, bukan snap ke 0.
        let mirrorFlip = engine.isFrontCamera && engine.mirrorEnabled ? -1.0 : 1.0
        return stabilization.horizonRotationDegrees * mirrorFlip
    }

    var body: some View {
        if engine.useProcessedPreview {
            ProcessedPreviewView(
                processor: engine.processor,
                rotationDegrees: previewRotationDegrees,
                onTap: { point in engine.focusAt(viewPoint: point) }
            )
        } else {
            CameraPreviewView(
                session: engine.session,
                sessionRunning: engine.sessionIsRunning,
                sessionConfiguring: engine.sessionConfiguring,
                mirrorEnabled: engine.mirrorEnabled,
                isFrontCamera: engine.isFrontCamera,
                rotationDegrees: previewRotationDegrees,
                onTap: { devicePoint, viewPoint in
                    engine.focusAtDevicePoint(devicePoint, viewPoint: viewPoint)
                }
            )
        }
    }
}

private struct CinematicPanelHost: View {
    let engine: CaptureEngine
    @ObservedObject private var bokeh: BokehEngine
    @ObservedObject private var processor: VideoFrameProcessor
    @Binding var settings: CinematicSettings
    var effectiveEngine: EngineTier
    var isLite: Bool
    var clarity: Double
    var onEngineChange: ((EngineTier?) -> Void)?
    var onCenterFocus: (() -> Void)?

    init(
        engine: CaptureEngine,
        settings: Binding<CinematicSettings>,
        effectiveEngine: EngineTier,
        isLite: Bool,
        clarity: Double,
        onEngineChange: ((EngineTier?) -> Void)?,
        onCenterFocus: (() -> Void)?
    ) {
        self.engine = engine
        _bokeh = ObservedObject(wrappedValue: engine.processor.bokeh)
        _processor = ObservedObject(wrappedValue: engine.processor)
        _settings = settings
        self.effectiveEngine = effectiveEngine
        self.isLite = isLite
        self.clarity = clarity
        self.onEngineChange = onEngineChange
        self.onCenterFocus = onCenterFocus
    }

    var body: some View {
        CinematicPanel(
            settings: $settings,
            effectiveEngine: effectiveEngine,
            isLite: isLite,
            measuredFPS: bokeh.measuredFPS,
            segmentationLongSide: bokeh.segmentationLongSide,
            bokehError: bokeh.lastError,
            processingError: engine.processedPreviewFailureReason
                ?? processor.processingError,
            clarity: clarity,
            onEngineChange: onEngineChange,
            onCenterFocus: onCenterFocus
        )
    }
}
