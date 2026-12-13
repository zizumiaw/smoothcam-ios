// AuditView.swift — S01 first-run spec audit (F01, komponen 14).
//
// Jalan sekali saat first launch. Menampilkan progres per kategori
// (Prosesor, Grafis, RAM, Sensor gerak, Encoder & lensa), lalu hasil +
// mode terpilih (AI penuh / Mode Lite) + tombol "Lanjutkan ke Kamera".
// Profil baru ditulis ke SwiftData saat tombol ditekan — RootView lalu
// beralih ke S02 karena @Query menemukan DeviceProfile.

import SwiftData
import SwiftUI

struct AuditView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var diagnostics = DiagnosticsService()
    @State private var auditStarted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            List {
                ForEach(diagnostics.items) { item in
                    auditRow(item)
                }
                if let profile = diagnostics.result {
                    Section {
                        resultSummary(profile)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.dsBackground)

            if diagnostics.result != nil {
                continueButton
                    .padding(.dsSpace5)
            }
        }
        .background(Color.dsBackground)
        .task {
            guard !auditStarted else { return }
            auditStarted = true
            await diagnostics.runAudit()
        }
    }

    // MARK: Subviews

    private var header: some View {
        VStack(alignment: .leading, spacing: .dsSpace2) {
            Text("Memeriksa perangkat")
                .font(.dsLargeTitle)
                .foregroundStyle(Color.dsText)
            Text("LiquidCam mengukur kemampuan perangkatmu sekali saja, supaya mode dan kualitas yang dipakai sesuai — bukan asal tebak.")
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMuted)
        }
        .padding(.dsSpace5)
    }

    private func auditRow(_ item: AuditItem) -> some View {
        HStack(spacing: .dsSpace3) {
            statusIcon(item.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.step.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.dsText)
                Text(item.detail)
                    .font(.dsFootnote)
                    .foregroundStyle(Color.dsTextMuted)
            }
            Spacer()
        }
        .padding(.vertical, .dsSpace1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.step.title): \(item.detail)")
    }

    private func statusIcon(_ state: AuditItemState) -> some View {
        Group {
            switch state {
            case .checking:
                ProgressView()
                    .frame(width: 22, height: 22)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.dsSuccess)
            case .unsupported:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.dsWarning)
            }
        }
    }

    private func resultSummary(_ profile: DeviceProfile) -> some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            HStack {
                Text(profile.recommendedEngine == .ai ? "AI penuh" : "Mode Lite")
                    .font(.dsTitle1)
                    .foregroundStyle(Color.dsText)
                Spacer()
                Text(profile.glassQuality == .full ? "Kaca penuh" : "Kaca hemat daya")
                    .font(.dsCaption)
                    .padding(.horizontal, .dsSpace2)
                    .padding(.vertical, 4)
                    .background(Color.dsAccentSoft, in: .capsule)
                    .foregroundStyle(Color.dsAccent)
            }
            Text("Resolusi tertinggi \(profile.maxVideoResolution) · \(profile.maxFPS) fps · \(profile.supports4K60 ? "4K/60 kamera utama didukung" : "4K/60 kamera utama tidak didukung")")
                .font(.dsFootnote)
                .foregroundStyle(Color.dsTextMuted)
            if !profile.hasGyroscope {
                Text("Tanpa giroskop: Horizon Lock tidak tersedia.")
                    .font(.dsFootnote)
                    .foregroundStyle(Color.dsWarning)
            }
        }
        .padding(.vertical, .dsSpace1)
    }

    private var continueButton: some View {
        Button("Lanjutkan ke Kamera") {
            diagnostics.saveResult(in: modelContext)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.dsAccent)
        .controlSize(.large)
        .frame(maxWidth: .infinity)
        .accessibilityHint("Menyimpan hasil pemeriksaan dan membuka kamera")
    }
}

#Preview {
    AuditView()
        .modelContainer(for: [DeviceProfile.self, Lens.self, CaptureSession.self, DiagnosticReport.self, AppPreferences.self], inMemory: true)
}
