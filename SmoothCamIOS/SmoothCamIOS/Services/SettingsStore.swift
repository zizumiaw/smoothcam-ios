// SettingsStore.swift — Baca/tulis AppPreferences singleton (1 baris).
//
// M1: hanya memastikan baris preferensi ada (dibuat dengan nilai default
// dari schema.swift, termasuk JSON CinematicSettings + StabilizationSettings
// default). UI pengaturan aksen/kejernihan + toggle per-mode adalah M2/M3.
//
// M2: helper decode/encode untuk CinematicSettings, StabilizationSettings,
// filter per-mode (filterPerModeJSON), dan kurva zoom (zoomCurveJSON) —
// supaya View tidak memegang JSON mentah. Semua tulis lewat save().

import Foundation
import SwiftData

@MainActor
final class SettingsStore {
    /// Mengambil baris AppPreferences tunggal, atau membuat dengan default.
    static func loadOrCreate(in context: ModelContext) -> AppPreferences {
        let descriptor = FetchDescriptor<AppPreferences>(
            sortBy: [SortDescriptor(\.createdAt)]
        )
        if let existing = try? context.fetch(descriptor).first {
            return existing
        }
        let defaults = AppPreferences(
            cinematicJSON: (try? JSONEncoder().encode(CinematicSettings())) ?? Data(),
            stabilizationJSON: (try? JSONEncoder().encode(StabilizationSettings())) ?? Data()
        )
        context.insert(defaults)
        try? context.save()
        return defaults
    }

    static func save(_ preferences: AppPreferences, in context: ModelContext) {
        preferences.updatedAt = Date()
        try? context.save()
    }

    // MARK: - CinematicSettings (S04)

    static func cinematicSettings(of preferences: AppPreferences) -> CinematicSettings {
        (try? JSONDecoder().decode(CinematicSettings.self, from: preferences.cinematicJSON))
            ?? CinematicSettings()
    }

    static func saveCinematic(
        _ settings: CinematicSettings,
        to preferences: AppPreferences,
        in context: ModelContext
    ) {
        preferences.cinematicJSON = (try? JSONEncoder().encode(settings)) ?? Data()
        save(preferences, in: context)
    }

    // MARK: - StabilizationSettings (S07)

    static func stabilizationSettings(of preferences: AppPreferences) -> StabilizationSettings {
        (try? JSONDecoder().decode(StabilizationSettings.self, from: preferences.stabilizationJSON))
            ?? StabilizationSettings()
    }

    static func saveStabilization(
        _ settings: StabilizationSettings,
        to preferences: AppPreferences,
        in context: ModelContext
    ) {
        preferences.stabilizationJSON = (try? JSONEncoder().encode(settings)) ?? Data()
        save(preferences, in: context)
    }

    // MARK: - Filter per-mode (S06)

    /// Filter aktif untuk satu mode (default .natural bila belum disimpan).
    static func filter(for mode: CameraMode, in preferences: AppPreferences) -> FilterID {        let map = (try? JSONDecoder().decode(
            [String: String].self, from: preferences.filterPerModeJSON
        )) ?? [:]
        guard let raw = map[mode.rawValue],
              let filter = FilterID(rawValue: raw) else {
            return .natural
        }
        return filter
    }

    static func saveFilter(
        _ filter: FilterID,
        for mode: CameraMode,
        in preferences: AppPreferences,
        context: ModelContext
    ) {
        var map = (try? JSONDecoder().decode(
            [String: String].self, from: preferences.filterPerModeJSON
        )) ?? [:]
        map[mode.rawValue] = filter.rawValue
        preferences.filterPerModeJSON = (try? JSONEncoder().encode(map)) ?? Data()
        save(preferences, in: context)
    }

    // MARK: - Toggle alat bantu per-mode (S09, M3)

    /// Peta per-mode mentah (decode aman: kosong/corrupt → [:] = ikut global).
    static func perModeToggles(of preferences: AppPreferences) -> [String: ModeToolToggles] {
        PerModeToggles.decode(from: preferences.perModeTogglesJSON)
    }

    /// Nilai EFEKTIF satu toggle untuk satu mode: override per-mode bila
    /// ada, else toggle global lama (gridEnabled / levelerEnabled /
    /// histogramEnabled). Default global dijaga supaya perilaku M1/M2
    /// tidak berubah bila pengguna belum mengatur apa pun per-mode.
    static func toolToggle(
        _ kind: ToolToggleKind, for mode: CameraMode, in preferences: AppPreferences
    ) -> Bool {
        let global: Bool
        switch kind {
        case .grid: global = preferences.gridEnabled
        case .leveler: global = preferences.levelerEnabled
        case .histogram: global = preferences.histogramEnabled
        }
        return PerModeToggles.effective(
            kind, for: mode,
            in: perModeToggles(of: preferences), global: global
        )
    }

    /// Override eksplisit satu toggle satu mode (nil = belum diatur,
    /// ikut global).
    static func toolToggleOverride(
        _ kind: ToolToggleKind, for mode: CameraMode, in preferences: AppPreferences
    ) -> Bool? {
        PerModeToggles.override(
            kind, for: mode, in: perModeToggles(of: preferences)
        )
    }

    /// Simpan override eksplisit (`nil` = hapus override, kembali ikut global).
    static func saveToolToggle(
        _ kind: ToolToggleKind,
        for mode: CameraMode,
        value: Bool?,
        in preferences: AppPreferences,
        context: ModelContext
    ) {
        var map = perModeToggles(of: preferences)
        PerModeToggles.set(kind, for: mode, value: value, in: &map)
        preferences.perModeTogglesJSON = PerModeToggles.encode(map)
        save(preferences, in: context)
    }

    /// Hapus semua override satu mode (ketiga toggle kembali ikut global).
    static func resetToolToggles(
        for mode: CameraMode, in preferences: AppPreferences, context: ModelContext
    ) {
        var map = perModeToggles(of: preferences)
        PerModeToggles.reset(for: mode, in: &map)
        preferences.perModeTogglesJSON = PerModeToggles.encode(map)
        save(preferences, in: context)
    }

    // MARK: - Kurva zoom (S08)

    static func zoomCurve(of preferences: AppPreferences) -> ZoomCurve {
        (try? JSONDecoder().decode(ZoomCurve.self, from: preferences.zoomCurveJSON))
            ?? ZoomCurve()
    }

    static func saveZoomCurve(
        _ curve: ZoomCurve,
        to preferences: AppPreferences,
        in context: ModelContext
    ) {
        preferences.zoomCurveJSON = (try? JSONEncoder().encode(curve)) ?? Data()
        save(preferences, in: context)
    }

    // MARK: - Aksen & kejernihan (S10)

    /// Kejernihan kaca dijaga 0,25–1: di bawah itu panel jatuh ke surface
    /// solid (penegakan kontras — komponen 11/13). Nilai di bawah 0,25
    /// tidak pernah disimpan.
    static func clampedClarity(_ value: Double) -> Double {
        min(max(value, 0.25), 1.0)
    }

    // MARK: - Preset aksen/kejernihan (S10, M4)

    /// Semua preset untuk UI: 3 bawaan (Terang/Tenang/Kontras) + preset
    /// pengguna dari accentPresetsJSON.
    static func accentPresets(of preferences: AppPreferences) -> [AccentPreset] {
        AccentPresets.all(from: preferences.accentPresetsJSON)
    }

    /// Simpan tampilan saat ini sebagai preset baru (nama dibersihkan;
    /// bila sudah 12 preset pengguna, yang terlama dibuang).
    static func saveAccentPreset(
        name: String,
        accentColorHex: String,
        glassClarity: Double,
        in preferences: AppPreferences,
        context: ModelContext
    ) {
        var user = AccentPresets.decodeUserPresets(from: preferences.accentPresetsJSON)
        let preset = AccentPreset(
            name: AccentPresets.cleanName(name, existingCount: user.count),
            accentColorHex: accentColorHex,
            glassClarity: clampedClarity(glassClarity)
        )
        user.append(preset)
        if user.count > AccentPresets.maxUserPresets {
            user.removeFirst(user.count - AccentPresets.maxUserPresets)
        }
        preferences.accentPresetsJSON = AccentPresets.encodeUserPresets(user)
        save(preferences, in: context)
    }

    /// Hapus preset pengguna (preset bawaan tidak bisa dihapus — abaikan).
    static func deleteAccentPreset(
        _ preset: AccentPreset,
        in preferences: AppPreferences,
        context: ModelContext
    ) {
        guard !preset.isBuiltIn else { return }
        var user = AccentPresets.decodeUserPresets(from: preferences.accentPresetsJSON)
        user.removeAll { $0.id == preset.id }
        preferences.accentPresetsJSON = AccentPresets.encodeUserPresets(user)
        save(preferences, in: context)
    }

    /// Terapkan preset: aksen + kejernihan aktif diganti sekaligus.
    static func applyAccentPreset(
        _ preset: AccentPreset,
        to preferences: AppPreferences,
        in context: ModelContext
    ) {
        preferences.accentColorHex = preset.accentColorHex
        preferences.glassClarity = clampedClarity(preset.glassClarity)
        save(preferences, in: context)
    }
}
