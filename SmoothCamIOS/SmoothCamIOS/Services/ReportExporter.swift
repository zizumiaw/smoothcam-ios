// ReportExporter.swift — S09: susun laporan kemampuan kamera (teks) dari
// DeviceProfile + DiagnosticReport, untuk dibagikan lewat share sheet
// (UIActivityViewController — termasuk "Simpan ke File") atau disalin.
//
// Teks laporan ditulis fresh (bukan salinan situs). Laporan menandai
// fitur yang tidak tersedia ("Tidak tersedia") — state partial (komponen 15).

import Foundation

enum ReportExporter {
    /// Susun teks laporan. `report` boleh nil (bila audit belum menyimpan
    /// laporan) — saat itu laporan dibangun dari profil + lensa saja.
    static func buildText(
        profile: DeviceProfile,
        lenses: [Lens],
        report: DiagnosticReport?
    ) -> String {
        var lines: [String] = []
        lines.append("Laporan Kemampuan Kamera — LiquidCam")
        lines.append("Dibuat: \(Self.formatDate(report?.generatedAt ?? profile.auditDate))")
        lines.append("")
        lines.append("PERANGKAT")
        lines.append("Prosesor: \(profile.cpuModel)")
        lines.append("Grafis: \(profile.gpuModel)")
        lines.append("RAM: \(profile.ramTotalMB) MB")
        lines.append("Giroskop: \(profile.hasGyroscope ? "Tersedia" : "Tidak tersedia")")
        lines.append("Stabilisasi perangkat (OIS): \(profile.hasOIS ? "Tersedia" : "Tidak tersedia")")
        lines.append("Resolusi video maks: \(profile.maxVideoResolution)")
        lines.append("FPS maks: \(profile.maxFPS)")
        lines.append("4K/60 kamera utama: \(profile.supports4K60 ? "Didukung" : "Tidak didukung")")
        lines.append("Slo-Mo: \(profile.supportsSlowMotion ? "Didukung" : "Tidak didukung")")
        lines.append("Mesin yang disarankan: \(profile.recommendedEngine == .ai ? "AI penuh" : "Mode Lite")")
        lines.append("Kualitas kaca: \(profile.glassQuality == .full ? "Penuh" : "Hemat daya")")
        lines.append("")
        lines.append("LENSA (\(lenses.count))")
        if lenses.isEmpty {
            lines.append("Tidak ada lensa terdeteksi.")
        }
        for lens in lenses {
            lines.append(
                "- \(lens.type.displayName): "
                + "\(String(format: "%.1f", lens.minZoom))x–"
                + "\(String(format: "%.1f", lens.maxZoom))x · "
                + (lens.supports4K ? "4K didukung" : "4K tidak didukung")
                + " · \(lens.deviceTypeRaw)"
            )
        }
        lines.append("")
        if let report {
            lines.append("SENSOR & ENCODER (detail audit)")
            lines.append(Self.jsonSummary(report.sensorsJSON, title: "Sensor"))
            lines.append(Self.jsonSummary(report.encoderCapsJSON, title: "Encoder"))
        }
        return lines.joined(separator: "\n")
    }

    /// Nama file ekspor, mis. "laporan-kamera-2026-12-06.txt".
    static func fileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "laporan-kamera-\(formatter.string(from: date)).txt"
    }

    // MARK: - Private

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "id_ID")
        return formatter.string(from: date)
    }

    private static func jsonSummary(_ data: Data, title: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !object.isEmpty else {
            return "\(title): tidak ada data."
        }
        let pairs = object.keys.sorted().map { key in
            "\(key): \(object[key] ?? "—")"
        }
        return "\(title): " + pairs.joined(separator: ", ")
    }
}

extension LensType {
    var displayName: String {
        switch self {
        case .ultrawide: return "Ultrawide"
        case .wide: return "Wide"
        case .tele: return "Tele"
        case .front: return "Depan"
        }
    }
}
