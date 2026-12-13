// Overlays.swift — Overlay viewfinder S02/S09: grid komposisi (komponen 8),
// leveler/waterpass (komponen 9), histogram (komponen 10), dan target
// fokus / kotak face tracking (komponen 5).
//
// Semua overlay murni visual (hitTest diblokir) kecuali target fokus.
// Leveler membaca derajat dari StabilizationEngine; histogram dari
// VideoFrameProcessor; kotak wajah dari BokehEngine.
//
// PERBAIKAN 13 Des 2026 (tombol tidak responsif v10): semua overlay
// Equatable dengan perbandingan terkuantisasi. CameraView meng-observe
// 4 ObservableObject sekaligus sehingga publish gyro (≥0,1°), histogram
// (10 Hz) & faceRects (4 Hz) mengevaluasi ulang seluruh body-nya;
// overlay yang input visualnya tidak berubah secara terlihat tidak
// perlu dievaluasi ulang. Kuantisasi dipilih di bawah ambang terlihat
// (garis leveler 0,25°, bin histogram 0,004 ≈ 0,18 pt, kotak wajah
// 0,002 ≈ 0,8 pt) — tampilan tidak berubah. Agar SwiftUI melewati body
// overlay, call site di CameraView diberi `.equatable()` (dilaporkan
// ke koordinator).

import SwiftUI

// MARK: - Grid komposisi (rule-of-thirds 3x3)

struct GridOverlay: View, Equatable {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                let width = geometry.size.width
                let height = geometry.size.height
                for i in 1...2 {
                    let x = width * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: height))
                    let y = height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: width, y: y))
                }
            }
            .stroke(Color.dsTextOnDark.opacity(0.4), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Leveler / waterpass

struct LevelerView: View, Equatable {
    /// Derajat miring (roll) dari StabilizationEngine.
    var rollDegrees: Double
    /// Derajat pitch (miring depan-belakang). CATATAN 13 Des 2026:
    /// nilai ini TIDAK dipakai body leveler sama sekali (garis & label
    /// hanya dari roll) — publish pitchDegrees gyro menginvalidasi
    /// CameraView tanpa efek visual; gate-nya dilaporkan ke koordinator
    /// untuk diperketat/dihapus di StabilizationEngine.
    var pitchDegrees: Double
    var isLevel: Bool
    /// Mode Horizon 360°: garis berputar penuh mengikuti attitude.
    var isHorizon360: Bool = false

    // PERBAIKAN 13 Des 2026: pitchDegrees sengaja TIDAK dibandingkan
    // (tidak digambar); roll dibandingkan terkuantisasi 0,25° untuk
    // garis + derajat bulat bertanda untuk label, supaya publish gyro
    // 0,1° yang tidak mengubah tampilan tidak mengevaluasi ulang leveler.
    nonisolated static func == (lhs: LevelerView, rhs: LevelerView) -> Bool {
        lhs.isLevel == rhs.isLevel
            && lhs.isHorizon360 == rhs.isHorizon360
            && Int(lhs.rollDegrees) == Int(rhs.rollDegrees)
            && (lhs.rollDegrees / 0.25).rounded()
                == (rhs.rollDegrees / 0.25).rounded()
    }

    var body: some View {
        VStack(spacing: .dsSpace2) {
            // Garis horizontal tengah — berputar mengikuti roll.
            ZStack {
                Rectangle()
                    .fill(isLevel ? Color.dsLevelOK : Color.dsLevelTilt)
                    .frame(width: 120, height: 2)
                    .rotationEffect(.degrees(isHorizon360 ? -rollDegrees : -clampedRoll))
                // Titik tengah.
                Circle()
                    .fill(isLevel ? Color.dsLevelOK : Color.dsLevelTilt)
                    .frame(width: 6, height: 6)
            }
            .frame(height: 40)
            // Label derajat (chip kaca gelap).
            Text(label)
                .font(.dsMono)
                .foregroundStyle(Color.dsTextOnDark)
                .padding(.horizontal, .dsSpace3)
                .padding(.vertical, 4)
                .background(Color.dsGlassDark, in: .capsule)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isLevel
                ? "Level, tidak miring"
                : "Miring \(Int(abs(rollDegrees))) derajat ke \(rollDegrees > 0 ? "kanan" : "kiri")"
        )
    }

    /// Di mode ±45°, garis dijepit visual ke ±45° (di luar itu Horizon
    /// menahan di batas — garis tidak ikut berputar liar).
    private var clampedRoll: Double {
        min(max(rollDegrees, -45), 45)
    }

    private var label: String {
        if isLevel { return "0°" }
        let sign = rollDegrees > 0 ? "+" : "−"
        return "\(sign)\(Int(abs(rollDegrees)))°"
    }
}

// MARK: - Histogram cahaya live

struct HistogramView: View, Equatable {
    var histogram: HistogramResult?

    // PERBAIKAN 13 Des 2026: histogram dipublish 10 Hz; adegan statis
    // menghasilkan bin yang bergetar kecil tiap publish. Bandingkan
    // terkuantisasi (bin 0,004 ≈ 0,18 pt tinggi batang) + penilaian
    // eksposur + flag clipping, supaya publish yang tidak mengubah
    // tampilan tidak membangun ulang 64 batang.
    nonisolated static func == (lhs: HistogramView, rhs: HistogramView) -> Bool {
        switch (lhs.histogram, rhs.histogram) {
        case (nil, nil):
            return true
        case let (left?, right?):
            guard left.exposure == right.exposure,
                  (left.shadowClip > 0.25) == (right.shadowClip > 0.25),
                  (left.highlightClip > 0.25)
                      == (right.highlightClip > 0.25),
                  left.bins.count == right.bins.count
            else { return false }
            for index in left.bins.indices
            where abs(left.bins[index] - right.bins[index]) >= 0.004 {
                return false
            }
            return true
        default:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let histogram {
                HStack(alignment: .bottom, spacing: 1) {
                    ForEach(0..<HistogramEngine.binCount, id: \.self) { index in
                        Rectangle()
                            .fill(barColor(index: index, histogram: histogram))
                            .frame(width: 1.5, height: max(2, CGFloat(histogram.bins[index]) * 44))
                    }
                }
                .frame(width: 96, height: 48)
                Text(histogram.exposure.rawValue)
                    .font(.dsCaption)
                    .foregroundStyle(
                        histogram.exposure == .balanced
                            ? Color.dsTextOnDark
                            : Color.dsWarningOnDark
                    )
            } else {
                Text("Histogram…")
                    .font(.dsCaption)
                    .foregroundStyle(Color.dsTextMutedOnDark)
                    .frame(width: 96, height: 48)
            }
        }
        .padding(.dsSpace2)
        .background(Color.dsGlassDark, in: .rect(cornerRadius: .dsRadiusSM))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            histogram.map { "Pencahayaan: \($0.exposure.rawValue)" } ?? "Histogram belum tersedia"
        )
    }

    private func barColor(index: Int, histogram: HistogramResult) -> Color {
        // Ujung kiri = clipping bayangan, ujung kanan = clipping highlight.
        if index < 3, histogram.shadowClip > 0.25 {
            return Color.dsWarningOnDark
        }
        if index >= HistogramEngine.binCount - 3, histogram.highlightClip > 0.25 {
            return Color.dsWarningOnDark
        }
        return Color.dsTextOnDark.opacity(0.7)
    }
}

// MARK: - Target fokus & kotak face tracking

struct FocusTargetView: View, Equatable {
    /// Titik fokus terakhir (koordinat view 0–1) + state.
    var focusPoint: CGPoint?
    var isFocusing: Bool = false
    /// Kotak wajah dari BokehEngine (koordinat ternormalisasi 0–1,
    /// origin kiri-atas) — digambar di atas preview.
    var faceRects: [CGRect] = []

    // PERBAIKAN 13 Des 2026: faceRects dipublish maks 4x/dtk dan
    // koordinat Vision bergetar di desimal kecil walau wajah diam
    // (gate engine hanya kesamaan persis). Kuantisasi 0,002
    // (≈0,8 pt di layar) melewatkan getaran tak terlihat itu.
    nonisolated static func == (lhs: FocusTargetView, rhs: FocusTargetView) -> Bool {
        guard lhs.focusPoint == rhs.focusPoint,
              lhs.isFocusing == rhs.isFocusing,
              lhs.faceRects.count == rhs.faceRects.count
        else { return false }
        for (left, right) in zip(lhs.faceRects, rhs.faceRects) {
            if abs(left.minX - right.minX) >= 0.002
                || abs(left.minY - right.minY) >= 0.002
                || abs(left.width - right.width) >= 0.002
                || abs(left.height - right.height) >= 0.002 {
                return false
            }
        }
        return true
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ForEach(Array(faceRects.enumerated()), id: \.offset) { index, rect in
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.dsSuccessOnDark, lineWidth: 1.5)
                        .frame(
                            width: rect.width * geometry.size.width,
                            height: rect.height * geometry.size.height
                        )
                        .position(
                            x: (rect.minX + rect.width / 2) * geometry.size.width,
                            y: (rect.minY + rect.height / 2) * geometry.size.height
                        )
                        .overlay(alignment: .topLeading) {
                            Text("Wajah \(index + 1)")
                                .font(.dsCaption)
                                .foregroundStyle(Color.dsTextOnDark)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.dsGlassDark, in: .capsule)
                                .offset(x: 0, y: -22)
                        }
                }
                if let focusPoint {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.dsAccentOnDark, lineWidth: 1.5)
                        .frame(width: 88, height: 88)
                        .position(
                            x: focusPoint.x * geometry.size.width,
                            y: focusPoint.y * geometry.size.height
                        )
                        .scaleEffect(isFocusing ? 0.85 : 1.0)
                        .animation(.easeOut(duration: 0.2), value: isFocusing)
                    if isFocusing {
                        Text("Memfokuskan")
                            .font(.dsCaption)
                            .foregroundStyle(Color.dsTextOnDark)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.dsGlassDark, in: .capsule)
                            .position(
                                x: focusPoint.x * geometry.size.width,
                                y: focusPoint.y * geometry.size.height + 56
                            )
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}
