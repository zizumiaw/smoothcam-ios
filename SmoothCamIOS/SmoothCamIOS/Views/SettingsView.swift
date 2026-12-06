// SettingsView.swift — S10: personalisasi Liquid Glass & Mirror (F09,
// komponen 12, 13, 6).
//
// - Pemilih warna aksen: 5 swatch preset + ColorPicker kustom
// - Slider kejernihan kaca 0,25–1 (di bawah 0,25 panel jatuh ke solid —
//   penegakan kontras; lihat SettingsStore.clampedClarity)
// - Preset aksen/kejernihan tersimpan (M4): 3 bawaan (Terang/Tenang/
//   Kontras) + simpan tampilan saat ini + terapkan + hapus preset pengguna
// - Toggle Mirror (hanya berlaku kamera depan — di viewfinder tombolnya
//   disembunyikan saat kamera belakang aktif)
// - Override mesin AI/Lite (Auto / AI penuh / Lite)
// - Tautan komunitas Telegram (M4): link keluar saja, bukan clone komunitas
// - Info tier perangkat dari audit S01.

import SwiftData
import SwiftUI
import UIKit

struct SettingsView: View {
    let profile: DeviceProfile
    let preferences: AppPreferences
    let modelContext: ModelContext

    @Environment(\.dismiss) private var dismiss

    /// Swatch preset aksen (placeholder netral — replica-brand mengganti
    /// sebelum rilis; nilai hex disimpan sebagai string di AppPreferences).
    static let accentPresets: [(name: String, hex: String)] = [
        ("Biru", "#0A4FD6"),
        ("Hijau", "#1F7A4D"),
        ("Ungu", "#6C4FD8"),
        ("Oranye", "#D96C0A"),
        ("Merah muda", "#D84A7A"),
    ]

    @State private var customAccent = Color(hex: 0x0A4FD6)
    @State private var newPresetName = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: .dsSpace5) {
                    accentSection
                    presetSection
                    claritySection
                    mirrorSection
                    engineSection
                    communitySection
                    deviceSection
                }
                .padding(.dsSpace4)
            }
            .background(Color.dsBackground)
            .navigationTitle("Pengaturan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
        }
        .onAppear {
            customAccent = Color(hex: hexValue(preferences.accentColorHex))
        }
    }

    // MARK: - Aksen (komponen 13)

    private var accentSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Warna aksen")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            HStack(spacing: 12) {
                ForEach(Self.accentPresets, id: \.hex) { preset in
                    Button {
                        setAccent(preset.hex)
                    } label: {
                        Circle()
                            .fill(Color(hex: hexValue(preset.hex)))
                            .frame(width: 32, height: 32)
                            .overlay {
                                if preferences.accentColorHex == preset.hex {
                                    Circle()
                                        .stroke(Color.dsAccent, lineWidth: 2)
                                        .frame(width: 38, height: 38)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(Color.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Aksen \(preset.name)")
                }
                ColorPicker(
                    "Warna aksen kustom",
                    selection: Binding(
                        get: { customAccent },
                        set: { newValue in
                            customAccent = newValue
                            setAccent(newValue.hexString)
                        }
                    )
                )
                .labelsHidden()
            }
            Text("Aksen dipakai di seluruh kontrol kaca dan tombol.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
        }
    }

    // MARK: - Preset aksen/kejernihan tersimpan (M4)

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Preset aksen")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            ForEach(SettingsStore.accentPresets(of: preferences)) { preset in
                HStack(spacing: .dsSpace3) {
                    Button {
                        SettingsStore.applyAccentPreset(
                            preset, to: preferences, in: modelContext
                        )
                        customAccent = Color(hex: hexValue(preset.accentColorHex))
                    } label: {
                        HStack(spacing: .dsSpace3) {
                            Circle()
                                .fill(Color(hex: hexValue(preset.accentColorHex)))
                                .frame(width: 24, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.dsBody)
                                    .foregroundStyle(Color.dsText)
                                Text("Kejernihan \(Int(SettingsStore.clampedClarity(preset.glassClarity) * 100))%")
                                    .font(.dsFootnote)
                                    .foregroundStyle(Color.dsTextMuted)
                            }
                            Spacer()
                            if isPresetActive(preset) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(Color.dsAccent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Terapkan preset \(preset.name)")
                    if !preset.isBuiltIn {
                        Button {
                            SettingsStore.deleteAccentPreset(
                                preset, in: preferences, context: modelContext
                            )
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 14))
                                .foregroundStyle(Color.dsDanger)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Hapus preset \(preset.name)")
                    }
                }
            }
            HStack(spacing: .dsSpace2) {
                TextField("Nama preset baru", text: $newPresetName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Nama preset baru")
                Button("Simpan saat ini") {
                    SettingsStore.saveAccentPreset(
                        name: newPresetName,
                        accentColorHex: preferences.accentColorHex,
                        glassClarity: preferences.glassClarity,
                        in: preferences,
                        context: modelContext
                    )
                    newPresetName = ""
                }
                .buttonStyle(.bordered)
                .tint(Color.dsAccent)
                .font(.dsFootnote)
            }
            Text("Menyimpan warna aksen + kejernihan kaca yang sedang aktif. Preset bawaan tidak bisa dihapus.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
        }
    }

    /// True bila preset sama persis dengan tampilan aktif (aksen + kejernihan).
    private func isPresetActive(_ preset: AccentPreset) -> Bool {
        preset.accentColorHex.caseInsensitiveCompare(preferences.accentColorHex) == .orderedSame
            && abs(SettingsStore.clampedClarity(preset.glassClarity) - preferences.glassClarity) < 0.005
    }

    // MARK: - Kejernihan kaca (komponen 13)

    private var claritySection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            HStack {
                Text("Kejernihan kaca")
                    .font(.dsTitle3)
                    .foregroundStyle(Color.dsText)
                Spacer()
                Text("\(Int(preferences.glassClarity * 100))%")
                    .font(.dsMono)
                    .foregroundStyle(Color.dsText)
            }
            Slider(
                value: Binding(
                    get: { preferences.glassClarity },
                    set: {
                        preferences.glassClarity = SettingsStore.clampedClarity($0)
                        SettingsStore.save(preferences, in: modelContext)
                    }
                ),
                in: 0.25...1.0
            )
            .tint(Color.dsAccent)
            .accessibilityLabel("Kejernihan kaca \(Int(preferences.glassClarity * 100)) persen")
            Text("Di kejernihan minimum, panel kaca jatuh ke permukaan solid supaya teks tetap terbaca.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
            if profile.glassQuality == .powerSaving {
                Label(
                    "Perangkat ini memakai kaca hemat daya (Mode Lite dari hasil audit).",
                    systemImage: "leaf.fill"
                )
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
            }
        }
    }

    // MARK: - Mirror (komponen 12)

    private var mirrorSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Mirror")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            ToggleRow(
                title: "Cerminkan foto depan",
                subtitle: "Hasil kamera depan dicerminkan seperti melihat cermin",
                isOn: Binding(
                    get: { preferences.mirrorEnabled },
                    set: {
                        preferences.mirrorEnabled = $0
                        SettingsStore.save(preferences, in: modelContext)
                    }
                )
            )
        }
    }

    // MARK: - Mesin (komponen 6)

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Mesin bokeh")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            Picker("Mesin bokeh", selection: Binding(
                get: { preferences.engineOverride ?? profile.recommendedEngine },
                set: {
                    preferences.engineOverride = $0
                    SettingsStore.save(preferences, in: modelContext)
                }
            )) {
                Text("AI penuh").tag(EngineTier.ai)
                Text("Lite").tag(EngineTier.lite)
            }
            .pickerStyle(.segmented)
            Text(
                preferences.engineOverride == nil
                    ? "Otomatis dari hasil audit: \(profile.recommendedEngine == .ai ? "AI penuh" : "Mode Lite")."
                    : "Override manual — audit menyarankan \(profile.recommendedEngine == .ai ? "AI penuh" : "Mode Lite")."
            )
            .font(.dsCaption)
            .foregroundStyle(Color.dsTextMuted)
            Button("Kembalikan ke otomatis") {
                preferences.engineOverride = nil
                SettingsStore.save(preferences, in: modelContext)
            }
            .font(.dsFootnote)
            .buttonStyle(.bordered)
            .tint(Color.dsAccent)
        }
    }

    // MARK: - Komunitas (M4 — link keluar saja, bukan clone)

    /// Tautan Telegram dari situs resmi (hanya dicatat dari FAQ situs;
    /// komunitasnya sendiri tidak di-clone — lihat recon.md).
    private var communitySection: some View {
        VStack(alignment: .leading, spacing: .dsSpace3) {
            Text("Komunitas")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            communityRow(
                icon: "person.3.fill",
                title: "Grup Telegram",
                detail: "t.me/smoothcam1",
                urlString: "https://t.me/smoothcam1"
            )
            communityRow(
                icon: "megaphone.fill",
                title: "Channel Telegram",
                detail: "t.me/smoothcam",
                urlString: "https://t.me/smoothcam"
            )
            Text("Tautan keluar — grup dan channel dikelola pihak lain, bukan bagian aplikasi ini.")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
        }
    }

    private func communityRow(icon: String, title: String, detail: String, urlString: String) -> some View {
        Button {
            if let url = URL(string: urlString) {
                UIApplication.shared.open(url)
            }
        } label: {
            HStack(spacing: .dsSpace3) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundStyle(Color.dsAccent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.dsBody)
                        .foregroundStyle(Color.dsText)
                    Text(detail)
                        .font(.dsFootnote)
                        .foregroundStyle(Color.dsTextMuted)
                }
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.dsTextMuted)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(detail), tautan keluar")
    }

    // MARK: - Perangkat

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: .dsSpace2) {
            Text("Perangkat")
                .font(.dsTitle3)
                .foregroundStyle(Color.dsText)
            Text("\(profile.cpuModel) · \(profile.gpuModel) · \(profile.ramTotalMB) MB RAM")
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMuted)
            Text("Audit: \(formattedDate(profile.auditDate))")
                .font(.dsCaption)
                .foregroundStyle(Color.dsTextMuted)
        }
    }

    // MARK: - Helpers

    private func setAccent(_ hex: String) {
        preferences.accentColorHex = hex
        SettingsStore.save(preferences, in: modelContext)
    }

    private func hexValue(_ hex: String) -> UInt32 {
        UInt32(hex.dropFirst(), radix: 16) ?? 0x0A4FD6
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "id_ID")
        return formatter.string(from: date)
    }
}

extension Color {
    /// Hex string "#RRGGBB" dari Color (untuk menyimpan aksen kustom).
    var hexString: String {
        let uiColor = UIColor(self)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(
            format: "#%02X%02X%02X",
            Int(red * 255), Int(green * 255), Int(blue * 255)
        )
    }
}
