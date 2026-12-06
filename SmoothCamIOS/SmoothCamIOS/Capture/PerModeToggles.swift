// PerModeToggles.swift — Toggle grid/leveler/histogram PER-MODE (S09, M3).
//
// M2 mencatat toggle masih global ("Toggle grid/leveler/histogram per-mode:
// masih global — M3"). Di M3, tiap mode boleh menimpa default global:
//   - override nil  = ikut toggle global lama (perilaku M1/M2 tidak berubah)
//   - override true/false = nilai khusus mode itu
// Disimpan di AppPreferences.perModeTogglesJSON sebagai
// [CameraMode.rawValue: ModeToolToggles] — field JSON-nya sudah ada sejak
// skema M1, baru dipakai di M3 (SwiftData lightweight migration tidak
// diperlukan: tidak ada kolom baru).
//
// Struct ini murni (tanpa SwiftData/AVFoundation) supaya logika
// "override vs ikut global" bisa diuji tanpa perangkat.

import Foundation

/// Toggle alat bantu untuk SATU mode. Nil = belum diatur untuk mode ini,
/// jadi berlaku toggle global (gridEnabled / levelerEnabled /
/// histogramEnabled di AppPreferences).
struct ModeToolToggles: Codable, Equatable {
    var grid: Bool?
    var leveler: Bool?
    var histogram: Bool?

    /// True bila mode ini punya minimal satu override eksplisit.
    var hasAnyOverride: Bool {
        grid != nil || leveler != nil || histogram != nil
    }
}

/// Jenis toggle alat bantu (satu per baris di DiagnosticsView).
enum ToolToggleKind: String, CaseIterable {
    case grid, leveler, histogram

    var title: String {
        switch self {
        case .grid: return "Grid komposisi"
        case .leveler: return "Leveler / waterpass"
        case .histogram: return "Histogram cahaya"
        }
    }
}

enum PerModeToggles {
    /// Decode peta per-mode dari JSON (kosong/corrupt → peta kosong =
    /// semua mode ikut global; jangan crash).
    static func decode(from data: Data) -> [String: ModeToolToggles] {
        guard !data.isEmpty else { return [:] }
        return (try? JSONDecoder().decode(
            [String: ModeToolToggles].self, from: data
        )) ?? [:]
    }

    static func encode(_ map: [String: ModeToolToggles]) -> Data {
        (try? JSONEncoder().encode(map)) ?? Data()
    }

    /// Nilai EFEKTIF satu toggle untuk satu mode: override per-mode bila
    /// ada, else toggle global. Ini satu-satunya tempat aturan fallback
    /// tinggal — CameraView dan DiagnosticsView sama-sama memakainya.
    static func effective(
        _ kind: ToolToggleKind,
        for mode: CameraMode,
        in map: [String: ModeToolToggles],
        global: Bool
    ) -> Bool {
        guard let toggles = map[mode.rawValue] else { return global }
        switch kind {
        case .grid: return toggles.grid ?? global
        case .leveler: return toggles.leveler ?? global
        case .histogram: return toggles.histogram ?? global
        }
    }

    /// Override eksplisit (nil = belum diatur, ikut global).
    static func override(
        _ kind: ToolToggleKind,
        for mode: CameraMode,
        in map: [String: ModeToolToggles]
    ) -> Bool? {
        guard let toggles = map[mode.rawValue] else { return nil }
        switch kind {
        case .grid: return toggles.grid
        case .leveler: return toggles.leveler
        case .histogram: return toggles.histogram
        }
    }

    /// Set override eksplisit untuk satu toggle satu mode. `value == nil`
    /// = hapus override (kembali ikut global); bila sesudah itu mode tidak
    /// punya override apa pun, entrinya dihapus dari peta.
    static func set(
        _ kind: ToolToggleKind,
        for mode: CameraMode,
        value: Bool?,
        in map: inout [String: ModeToolToggles]
    ) {
        var toggles = map[mode.rawValue] ?? ModeToolToggles()
        switch kind {
        case .grid: toggles.grid = value
        case .leveler: toggles.leveler = value
        case .histogram: toggles.histogram = value
        }
        if toggles.hasAnyOverride {
            map[mode.rawValue] = toggles
        } else {
            map.removeValue(forKey: mode.rawValue)
        }
    }

    /// Hapus SEMUA override satu mode (kembali ikut global di ketiga toggle).
    static func reset(for mode: CameraMode, in map: inout [String: ModeToolToggles]) {
        map.removeValue(forKey: mode.rawValue)
    }
}
