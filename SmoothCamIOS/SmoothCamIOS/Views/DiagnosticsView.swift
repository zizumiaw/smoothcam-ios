// DiagnosticsView.swift — S09: alat bantu & laporan kemampuan kamera
// (komponen 8, 9, 10, 15; flow F08).
//
// - Toggle grid / leveler / histogram (disimpan di AppPreferences)
// - Laporan kemampuan kamera: ringkasan perangkat + tabel lensa + sensor
//   + encoder; state filled / partial (ada "Tidak tersedia")
// - Aksi Lihat (teks laporan) / Bagikan (share sheet sistem — termasuk
//   "Simpan ke File", should-have "Simpan laporan kemampuan ke file").

import SwiftData
import SwiftUI

struct DiagnosticsView: View {
    let profile: DeviceProfile
    let preferences: AppPreferences
    let modelContext: ModelContext
    /// Engine kamera untuk seksi runtime (PERBAIKAN 13 Des 2026):
    /// device + format yang benar-benar aktif, bukan laporan audit.
    @ObservedObject var engine: CaptureEngine

    @State private var reportText: String = ""
    /// PERBAIKAN 10 Des 2026 (pola sama seperti CameraView): dua .sheet
    /// terpisah (share + laporan) berebut satu slot presentasi — tombol
    /// "Bagikan" di dalam sheet laporan bisa gagal memunculkan share
    /// sheet. Satu .sheet(item:) + enum, isi dipilih dari enum.
    private enum DiagnosticsSheet: Identifiable, Equatable {
        case share, report
        var id: Self { self }
    }
    @State private var activeSheet: DiagnosticsSheet?
    /// Mode yang sedang diatur di seksi per-mode (M3).
    @State private var perModeSelection: CameraMode = .photo
    @Environment(\.dismiss) private var dismiss

    private var lenses: [Lens] { profile.lenses }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: .dsSpace4) {
                    runtimeSection
                    toolsSection
                    perModeSection
                    reportSection
                }
                .padding(.dsSpace4)
            }
            .background(Color.dsBackground)
            .navigationTitle("Diagnostik")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .share:
                    ShareSheet(activityItems: [reportText]) {
                        markSaved()
                    }
                case .report:
                    NavigationStack {
                        ScrollView {
                            Text(reportText)
                                .font(.system(.body, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.dsSpace4)
                        }
                        .navigationTitle("Laporan kemampuan")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Tutup") { activeSheet = nil }
                            }
                            ToolbarItem(placement: .primaryAction) {
                                Button("Bagikan") {
                                    activeSheet = .share
                                }
                            }
                        }
                    }
                }
            }
        }
        .task {
            reportText = ReportExporter.buildText(
                profile: profile,
                lenses: lenses,
                report: profile.report
            )
        }
    }

    // MARK: - Runtime saat ini (PERBAIKAN 13 Des 2026, chip 4K/60)
    //
    // Nilai SEBENARNYA dari CaptureEngine.runtimeDiagnostics (device +
    // activeFormat sesudah commit, publish di-gate). Ini kunci
    // verifikasi tes perangkat: foto seksi ini menunjukkan apakah
    // Video belakang 1x benar kamera fisik Wide 3840x2160 @ 60 fps,
    // atau dibatasi pipeline (Horizon/filter) / suhu.
    // TEMPAT INTEGRASI koordinator: baris horizon/bokeh agent lain
    // ditambah sebagai reportRow baru di VStack di bawah ini (field
    // baru di RuntimeDiagnostics), bukan seksi terpisah.
    /// "1.0.2 (12)" dari CFBundleShortVersionString + CFBundleVersion
    /// bundle terinstall (MARKETING_VERSION/CURRENT_PROJECT_VERSION
    /// di project, diteruskan Info.plist).
    private static var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }

    private var runtimeSection: some View {
        let runtime = engine.runtimeDiagnostics
        return VStack(alignment: .leading, spacing: .dsSpace2) {
            Text("Runtime saat ini")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            Text("Keadaan kamera yang benar-benar aktif sekarang — bukan hasil audit. Untuk cek 4K/60: buka mode Video belakang 1x, lalu foto seksi ini.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
            VStack(alignment: .leading, spacing: 0) {
                // PERBAIKAN 13 Des 2026 (instruksi xel versi 1.0.2):
                // versi tampil + build dari Info.plist bundle yang
                // benar-benar terinstall, supaya "belum ke-update"
                // bisa dibedakan dari "sudah update tapi sama".
                reportRow(label: "Versi", value: Self.appVersionLabel)
                reportRow(label: "Mode", value: runtime.modeLabel)
                reportRow(label: "Kamera aktif", value: runtime.deviceLabel)
                reportRow(label: "Format diminta", value: runtime.requestedFormatLabel)
                reportRow(label: "Format aktif", value: runtime.activeFormatLabel)
                reportRow(label: "Batas format", value: runtime.capReasonLabel)
                reportRow(label: "Stabilisasi", value: runtime.stabilizationLabel)
                reportRow(label: "Filter", value: runtime.filterLabel)
                reportRow(label: "Suhu", value: runtime.thermalLabel)
                // PERBAIKAN 13 Des 2026 (integrasi koordinator): nilai
                // runtime horizon/bokeh/invalidasi — fakta untuk tes
                // berikutnya, bukan tebakan. Snapshot saat seksi
                // dirender; tutup-buka untuk nilai terbaru.
                reportRow(
                    label: "Horizon θ / koreksi halus",
                    value: String(
                        format: "%.1f° / %.1f°",
                        engine.stabilization.rollDegrees,
                        engine.stabilization.horizonRotationDegrees
                    )
                )
                reportRow(
                    label: "Skala penutup horizon (rekaman)",
                    value: String(
                        format: "%.2fx · extent %.0fx%.0f dari frame %.0fx%.0f · %d frame",
                        engine.processor.horizonDiagnostics.cornerScale,
                        engine.processor.horizonDiagnostics.resultExtentWidth,
                        engine.processor.horizonDiagnostics.resultExtentHeight,
                        engine.processor.horizonDiagnostics.frameWidth,
                        engine.processor.horizonDiagnostics.frameHeight,
                        engine.processor.horizonDiagnostics.appliedCount
                    )
                )
                reportRow(
                    label: "Jalur rekaman terakhir",
                    value: engine.lastRecordingUsedPipeline
                        ? "pipeline · fit \(engine.lastPipelineStats?.lastFitMode ?? "-")"
                            + String(
                                format: " · skala %.2f · extent %.0fx%.0f",
                                engine.lastPipelineStats?.lastFitScale ?? 1,
                                engine.lastPipelineStats?.lastExtentWidth ?? 0,
                                engine.lastPipelineStats?.lastExtentHeight ?? 0
                            )
                        : "MovieFileOutput"
                )
                reportRow(
                    label: "Bokeh FPS / segmentasi",
                    value: "\(engine.processor.bokeh.measuredFPS.map { String(format: "%.0f fps", $0) } ?? "mengukur…")"
                        + " · input \(engine.processor.bokeh.segmentationLongSide)px"
                        + " · mask \(engine.processor.bokeh.maskLongSide.map(String.init) ?? "-")px"
                )
                reportRow(
                    label: "Bokeh kualitas / jalur / mesin",
                    value: "\(engine.processor.bokeh.segmentationQuality)"
                        + " · \(engine.processor.bokeh.compositePath)"
                        + " · \(engine.processor.bokeh.activeEngine)"
                )
                reportRow(
                    label: "Publish slider zoom",
                    value: String(
                        format: "drag %.1f/dtk · publish %.1f/dtk",
                        ZoomPublishStats.rates().dragPerSecond,
                        ZoomPublishStats.rates().publishPerSecond
                    )
                )
            }
            .background(Color.dsSurface, in: .rect(cornerRadius: .dsRadiusLG))
            Button("Reset penghitung publish slider") {
                ZoomPublishStats.reset()
            }
            .font(.dsCaption)
        }
    }

    // MARK: - Alat bantu (default global; per-mode di seksi bawah, M3)

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace2) {
            Text("Alat bantu")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            ToggleRow(
                title: "Grid komposisi",
                subtitle: "Rule-of-thirds di viewfinder",
                isOn: Binding(
                    get: { preferences.gridEnabled },
                    set: {
                        preferences.gridEnabled = $0
                        SettingsStore.save(preferences, in: modelContext)
                    }
                )
            )
            ToggleRow(
                title: "Leveler / waterpass",
                subtitle: "Garis lurus + derajat kemiringan",
                isOn: Binding(
                    get: { preferences.levelerEnabled },
                    set: {
                        preferences.levelerEnabled = $0
                        SettingsStore.save(preferences, in: modelContext)
                    }
                )
            )
            ToggleRow(
                title: "Histogram cahaya",
                subtitle: "Grafik cahaya live dari frame kamera",
                isOn: Binding(
                    get: { preferences.histogramEnabled },
                    set: {
                        preferences.histogramEnabled = $0
                        SettingsStore.save(preferences, in: modelContext)
                    }
                )
            )
        }
    }

    // MARK: - Alat bantu per mode (M3)

    /// Toggle grid/leveler/histogram khusus satu mode. Bila sebuah toggle
    /// belum diatur untuk mode ini, nilainya ikut default global di atas
    /// (subtitle "Ikut global"); menggeser toggle menulis override khusus
    /// mode itu; "Reset ke global" menghapus semua override mode ini.
    private var perModeSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace2) {
            Text("Alat bantu per mode")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            Text("Atur grid, leveler, dan histogram khusus satu mode. Yang belum diatur ikut default global di atas.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
            Picker("Mode", selection: $perModeSelection) {
                ForEach(CameraMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .tint(Color.dsAccent)
            .accessibilityLabel("Pilih mode untuk alat bantu per mode")
            ForEach(ToolToggleKind.allCases, id: \.self) { kind in
                perModeToggleRow(kind)
            }
            if hasPerModeOverride {
                Button("Reset \(perModeSelection.displayName) ke global") {
                    SettingsStore.resetToolToggles(
                        for: perModeSelection, in: preferences, context: modelContext
                    )
                }
                .font(.dsFootnote)
                .buttonStyle(.bordered)
                .tint(Color.dsAccent)
                .accessibilityLabel("Hapus semua override mode \(perModeSelection.displayName)")
            }
        }
    }

    private var hasPerModeOverride: Bool {
        ToolToggleKind.allCases.contains { kind in
            SettingsStore.toolToggleOverride(
                kind, for: perModeSelection, in: preferences
            ) != nil
        }
    }

    private func perModeToggleRow(_ kind: ToolToggleKind) -> some View {
        let effective = SettingsStore.toolToggle(
            kind, for: perModeSelection, in: preferences
        )
        let override = SettingsStore.toolToggleOverride(
            kind, for: perModeSelection, in: preferences
        )
        return ToggleRow(
            title: kind.title,
            subtitle: override == nil
                ? "Ikut global — \(effective ? "aktif" : "mati")"
                : "Khusus mode \(perModeSelection.displayName)",
            isOn: Binding(
                get: { effective },
                set: {
                    SettingsStore.saveToolToggle(
                        kind, for: perModeSelection, value: $0,
                        in: preferences, context: modelContext
                    )
                }
            )
        )
    }

    // MARK: - Laporan kemampuan (komponen 15)

    private var reportSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Laporan kemampuan kamera")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            VStack(alignment: .leading, spacing: 0) {
                reportRow(
                    label: "Prosesor",
                    value: "\(profile.cpuModel)"
                )
                reportRow(label: "Grafis", value: profile.gpuModel)
                reportRow(label: "RAM", value: "\(profile.ramTotalMB) MB")
                reportRow(
                    label: "Giroskop",
                    value: profile.hasGyroscope ? "Tersedia" : "Tidak tersedia",
                    isWarning: !profile.hasGyroscope
                )
                reportRow(
                    label: "Stabilisasi perangkat",
                    value: profile.hasOIS ? "Tersedia" : "Tidak tersedia",
                    isWarning: !profile.hasOIS
                )
                reportRow(label: "Resolusi maks", value: profile.maxVideoResolution)
                reportRow(label: "FPS maks", value: "\(profile.maxFPS)")
                reportRow(
                    label: "4K/60 kamera utama",
                    value: profile.supports4K60 ? "Didukung" : "Tidak didukung",
                    isWarning: !profile.supports4K60
                )
                reportRow(
                    label: "Slo-Mo",
                    value: profile.supportsSlowMotion ? "Didukung" : "Tidak didukung",
                    isWarning: !profile.supportsSlowMotion
                )
                reportRow(
                    label: "Mesin disarankan",
                    value: profile.recommendedEngine == .ai ? "AI penuh" : "Mode Lite"
                )
                ForEach(lenses, id: \.id) { lens in
                    reportRow(
                        label: "Lensa \(lens.type.displayName)",
                        value: "\(String(format: "%.1f", lens.minZoom))x–"
                            + "\(String(format: "%.1f", lens.maxZoom))x · "
                            + (lens.supports4K ? "4K" : "tanpa 4K")
                    )
                }
            }
            .background(Color.dsSurface, in: .rect(cornerRadius: .dsRadiusLG))
            HStack(spacing: .dsSpace3) {
                Button("Lihat laporan") {
                    activeSheet = .report
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.dsAccent)
                Button("Bagikan / simpan") {
                    activeSheet = .share
                }
                .buttonStyle(.bordered)
                .tint(Color.dsAccent)
            }
            if profile.report?.isSaved == true {
                Label("Sudah dibagikan/disimpan", systemImage: "checkmark.circle.fill")
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsSuccess)
            }
        }
    }

    private func reportRow(label: String, value: String, isWarning: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.dsBody)
                .foregroundStyle(Color.dsText)
            Spacer()
            Text(value)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(isWarning ? Color.dsWarning : Color.dsTextMuted)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, .dsSpace4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label), \(value)")
    }

    private func markSaved() {
        guard let report = profile.report else { return }
        report.isSaved = true
        try? modelContext.save()
    }
}

// MARK: - ToggleRow (komponen 20)

struct ToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.dsBody)
                    .foregroundStyle(Color.dsText)
                Text(subtitle)
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsTextMuted)
            }
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(Color.dsAccent)
        }
        .padding(.dsSpace3)
        .background(Color.dsSurface, in: .rect(cornerRadius: .dsRadiusMD))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(subtitle)")
    }
}
