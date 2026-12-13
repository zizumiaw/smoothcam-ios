// ZoomWheel.swift — S08: roda zoom melingkar (komponen 3).
//
// Dial Ø120 dengan tick 0.5x–maxZoom, label faktor di tengah. Drag memutar
// roda → faktor zoom mengikuti kurva kustom (logaritmik, dari ZoomCurve).
// Haptic ringan tiap 0.1x; tap ganda reset ke 1.0x; di ujung optik label
// menguning + haptic (at-limit). VoiceOver: adjustable slider langkah 0.1x.
// Tap chip "0.5x" = ultrawide (bila tersedia dari audit S01).

import SwiftUI

struct ZoomWheel: View {
    /// Faktor zoom aktif (0.5–max).
    @Binding var factor: Double
    /// Rentang zoom perangkat aktif.
    var range: ClosedRange<Double>
    /// True bila ultrawide tersedia (audit S01).
    var hasUltrawide: Bool = true
    /// Kurva zoom dari preferensi.
    var curve = ZoomCurve()
    /// Dipanggil saat faktor berubah (diteruskan ke CaptureEngine).
    var onChange: ((Double) -> Void)?
    /// Dipanggil saat pengguna mengetuk chip 0.5x (pindah lensa).
    var onUltrawideTap: (() -> Void)?
    var clarity: Double = 0.75
    /// Diameter dial; CameraView mengecilkannya saat panel mode terbuka
    /// supaya shutter tidak terdorong keluar layar.
    var diameter: CGFloat = 120

    @State private var isDragging = false
    @State private var lastHapticStep = 0
    @State private var dragStartFactor: Double = 1.0
    private var atOpticalLimit: Bool {
        factor >= range.upperBound - 0.01 || factor <= range.lowerBound + 0.01
    }

    var body: some View {
        ZStack {
            // Cakram kaca + busur progres aksen.
            Circle()
                .fill(Color.dsGlassDark.opacity(0.85))
                .dsGlassCapsule(clarity: clarity)
            Circle()
                .trim(from: 0, to: progressFraction)
                .stroke(Color.dsAccentOnDark, lineWidth: 3)
                .rotationEffect(.degrees(-90))
                .frame(width: diameter - 12, height: diameter - 12)
            // Tick 0.5x / 1x / 2x / maks.
            ForEach(tickValues, id: \.self) { value in
                tickMark(for: value)
            }
            // Label faktor di tengah.
            VStack(spacing: 0) {
                Text(String(format: "%.1fx", factor))
                    .font(.dsMono)
                    .foregroundStyle(atOpticalLimit ? Color.dsWarningOnDark : Color.dsTextOnDark)
                    .scaleEffect(isDragging ? 1.15 : 1.0)
                    .animation(.dsFast, value: isDragging)
                if hasUltrawide {
                    Button("0.5x") {
                        // PERBAIKAN 10 Des 2026: haptic saat pindah ke
                        // lensa ultrawide.
                        DSHaptics.selection()
                        onUltrawideTap?()
                    }
                    .buttonStyle(DSPressButtonStyle())
                    .font(.dsMonoSmall)
                    .foregroundStyle(Color.dsAccentOnDark)
                    // PERBAIKAN 13 Des 2026 (diagnosis v7 "menu bawah
                    // tidak bisa ditekan"): target tap 0.5x sebelumnya
                    // hanya sebesar teks mono kecil (jauh di bawah 44pt)
                    // — tap meleset sedikit mengenai disc yang tidak
                    // punya aksi tap tunggal dan terasa mati. Perbesar
                    // area sentuh ke 44x28 tanpa mengubah tampilan teks.
                    .frame(minWidth: 44, minHeight: 28)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Lensa ultrawide 0,5 kali")
                }
            }
        }
        .frame(width: diameter, height: diameter)
        // Detent haptic ringan tiap 0.1x saat drag (lastHapticStep berubah
        // tiap langkah 0.1x di onChanged di atas). Label faktor di tengah
        // sudah membesar 1.15x selama drag (scaleEffect isDragging).
        .sensoryFeedback(.impact(weight: .light), trigger: lastHapticStep)
        .gesture(
            DragGesture()
                .onChanged { value in
                    if !isDragging {
                        isDragging = true
                        dragStartFactor = factor
                    }
                    // Gerak vertikal drag (naik = zoom in) dipetakan ke
                    // faktor lewat kurva — 240pt drag = seluruh rentang.
                    let delta = -value.translation.height / 240
                    let t = dragT(from: dragStartFactor) + delta
                    let clamped = min(max(t, 0), 1)
                    let newFactor = curve.mapDragToFactor(clamped, range: range)
                    let step = Int(newFactor * 10)
                    if step != lastHapticStep {
                        // PERBAIKAN 10 Des 2026: detent tiap 0.1x lewat
                        // .sensoryFeedback (pola codebase — lihat GlassViews
                        // + ModeCarousel), bukan UIImpactFeedbackGenerator
                        // manual; trigger-nya lastHapticStep pada modifier
                        // di atas.
                        lastHapticStep = step
                    }
                    factor = newFactor
                    onChange?(newFactor)
                }
                .onEnded { _ in
                    isDragging = false
                }
        )
        .gesture(
            TapGesture(count: 2)
                .onEnded {
                    // PERBAIKAN 10 Des 2026: haptic saat reset ke 1.0x.
                    DSHaptics.selection()
                    factor = 1.0
                    onChange?(1.0)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Zoom")
        .accessibilityValue("Zoom \(String(format: "%.1f", factor)) kali")
        .accessibilityAdjustableAction { direction in
            let step = 0.1
            let next = direction == .increment
                ? min(factor + step, range.upperBound)
                : max(factor - step, range.lowerBound)
            factor = next
            onChange?(next)
        }
    }

    private var progressFraction: CGFloat {
        let logMin = log(range.lowerBound)
        let logMax = log(range.upperBound)
        guard logMax > logMin else { return 0 }
        return CGFloat((log(factor) - logMin) / (logMax - logMin))
    }

    private var tickValues: [Double] {
        var values: [Double] = [range.lowerBound, 1.0, 2.0]
        if range.upperBound > 2 { values.append(range.upperBound) }
        return Array(Set(values.filter { $0 >= range.lowerBound && $0 <= range.upperBound }))
            .sorted()
    }

    private func dragT(from factor: Double) -> Double {
        let logMin = log(range.lowerBound)
        let logMax = log(range.upperBound)
        guard logMax > logMin else { return 0 }
        return (log(factor) - logMin) / (logMax - logMin)
    }

    @ViewBuilder
    private func tickMark(for value: Double) -> some View {
        let angle = Angle(degrees: -90 + dragT(from: value) * 360)
        Rectangle()
            .fill(Color.dsTextOnDark.opacity(0.6))
            .frame(width: 2, height: value == 1.0 ? 10 : 6)
            .offset(y: -(diameter / 2 - 8))
            .rotationEffect(angle)
    }
}
