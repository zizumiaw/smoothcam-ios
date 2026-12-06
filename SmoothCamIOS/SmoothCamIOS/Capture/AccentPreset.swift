// AccentPreset.swift — Preset aksen/kejernihan tersimpan (S10, M4).
//
// Satu preset = pasangan (warna aksen, kejernihan kaca) yang bisa disimpan
// dari tampilan saat ini, diterapkan lagi, dan dihapus. Disimpan sebagai
// JSON di AppPreferences.accentPresetsJSON (field sudah ada sejak skema M1
// — tidak ada kolom baru, tidak perlu migrasi SwiftData).
//
// 3 preset bawaan (nama generik, dibuat fresh di sini — bukan nama asli):
// Terang / Tenang / Kontras. Preset bawaan SELALU ada (tidak disimpan di
// JSON, tidak bisa dihapus); preset pengguna tersimpan di JSON, maksimal 12.

import Foundation

/// Satu preset aksen + kejernihan. `isBuiltIn` hanya true untuk 3 preset
/// bawaan (tidak pernah ditulis ke JSON — dibuat ulang dari kode).
struct AccentPreset: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var accentColorHex: String     // mis. "#0A84FF"
    var glassClarity: Double       // 0,25–1 (dijaga SettingsStore.clampedClarity)
    var isBuiltIn: Bool

    init(
        id: UUID = UUID(), name: String,
        accentColorHex: String, glassClarity: Double,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.accentColorHex = accentColorHex
        self.glassClarity = glassClarity
        self.isBuiltIn = isBuiltIn
    }
}

enum AccentPresets {
    /// Jumlah maksimum preset PENGGUNA (bawaan tidak dihitung).
    static let maxUserPresets = 12

    /// 3 preset bawaan (generik, nilai dipilih di sini):
    /// - Terang: aksen biru terang + kaca jernih penuh.
    /// - Tenang: aksen hijau lembut + kaca agak redup.
    /// - Kontras: aksen merah kuat + kaca setengah solid (teks kontras tinggi).
    static let builtIns: [AccentPreset] = [
        AccentPreset(
            name: "Terang", accentColorHex: "#0A84FF",
            glassClarity: 1.0, isBuiltIn: true
        ),
        AccentPreset(
            name: "Tenang", accentColorHex: "#1F7A4D",
            glassClarity: 0.75, isBuiltIn: true
        ),
        AccentPreset(
            name: "Kontras", accentColorHex: "#B3261E",
            glassClarity: 0.5, isBuiltIn: true
        ),
    ]

    /// Preset pengguna mentah dari JSON (decode aman: kosong/corrupt → []).
    static func decodeUserPresets(from data: Data) -> [AccentPreset] {
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(
                [AccentPreset].self, from: data
              )
        else { return [] }
        // JSON lama / rusak tidak boleh membawa preset bawaan palsu.
        return decoded.filter { !$0.isBuiltIn }
    }

    static func encodeUserPresets(_ presets: [AccentPreset]) -> Data {
        (try? JSONEncoder().encode(presets)) ?? Data()
    }

    /// Semua preset untuk UI: bawaan dulu, lalu preset pengguna.
    static func all(from data: Data) -> [AccentPreset] {
        builtIns + decodeUserPresets(from: data)
    }

    /// Nama preset baru yang bersih: dipangkas, kosong → "Preset N".
    static func cleanName(_ raw: String, existingCount: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Preset \(existingCount + 1)" }
        return String(trimmed.prefix(30))
    }
}
