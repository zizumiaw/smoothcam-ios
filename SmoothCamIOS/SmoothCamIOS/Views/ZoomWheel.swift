// ZoomWheel.swift — S08: slider zoom horizontal (komponen 3).
//
// PERBAIKAN 13 Des 2026 (instruksi xel "menu zoom outnya diganti slide
// aja"): roda zoom melingkar Ø120 diganti slider horizontal di atas
// ModeCarousel. Nama file dipertahankan ZoomWheel.swift supaya push
// per-folder tidak perlu menghapus/menambah file; isinya ZoomSlider.
// Slider jauh lebih pendek dari roda (82 pt vs 92/120 pt) sehingga
// tumpukan kontrol bawah makin longgar — shutter + carousel tetap
// terlihat di semua panel (aturan layout v9).
//
// Perilaku lama roda dipertahankan:
// - Drag/tap di track = zoom presisi mengikuti kurva dari Pengaturan
//   (Linear / Halus / Eksponensial — lihat ZoomCurve).
// - Label detent 0.5x / 1x / 2x / 5x (yang relevan dengan rentang
//   lensa aktif) bisa diketuk untuk lompat tepat ke nilai itu.
// - Tap 0.5x = pindah lensa ultrawide (onUltrawideTap; di kamera depan
//   engine memberi toast, saat merekam di kamera fisik juga toast).
// - Haptic detent saat drag melewati 0.5/1/2/5x + magnet snap ±2%
//   supaya mendarat tepat (penting: tepat 1.0x dari ultrawide fisik
//   memicu kembali ke kamera utama di CaptureEngine).
// - Tap ganda di track = reset ke 1.0x.
// - Di ujung rentang label faktor menguning (at-limit).
// - VoiceOver: adjustable slider langkah 0.1x.
//
// Gate publish (aturan ios_camera_port_checks): drag TIDAK mempublish
// faktor ke engine tiap sampel — hanya bila berubah ≥1% relatif, saat
// mendarat di detent, dan nilai akhir persis saat drag selesai. Thumb
// + label lokal tetap mengikuti jari tiap sampel (state lokal slider,
// bukan publish ke CameraView/engine).
//
// PERBAIKAN 13 Des 2026 (tombol tidak responsif v10): gate ≥1% saja
// TIDAK cukup — sapuan drag cepat berubah >1% di TIAP sampel (~60/dtk),
// jadi engine.setZoomFactor (lockForConfiguration + ramp) + publish
// @Published zoomFactor tetap jalan per sampel dan menginvalidasi
// seluruh body CameraView 60x/dtk selama drag. Lebih buruk: selama
// jari di zona magnet detent, `tickValues.contains(snapped)` benar di
// tiap sampel sehingga nilai yang SAMA dipublish berulang. Sekarang:
// (1) publish nilai yang sudah sama dengan faktor aktif dilewati,
// (2) publish drag dibatasi maks 25x/dtk (jeda 40 ms; mendarat detent
// & nilai akhir drag tetap langsung) — ramp AVCapture menghaluskan
// target di antaranya, thumb/label lokal tetap 60 Hz, rasa drag sama,
// (3) ZoomSlider Equatable supaya invalidasi gyro/histogram/bokeh di
// CameraView tidak mengevaluasi ulang subtree slider.

import SwiftUI

/// Counter laju publish slider zoom untuk layar Diagnostik (usulan
/// instrumentasi 13 Des 2026 — tampilan diintegrasikan koordinator).
/// Static ber-lock (pola statsLock VideoRecordingPipeline): ditulis
/// dari handler gesture slider, dibaca DiagnosticsView, aman Swift 6
/// dari konteks mana pun. Pola yang sama diusulkan untuk counter
/// publish gyro/bokeh di engine masing-masing — lihat laporan
/// diagnosis tombol tidak responsif v10.
enum ZoomPublishStats {
    private static let lock = NSLock()
    // Storage di bawah hanya disentuh sambil memegang lock.
    private nonisolated(unsafe) static var dragSampleCount = 0
    private nonisolated(unsafe) static var publishCount = 0
    private nonisolated(unsafe) static var windowStart = Date()
    private nonisolated(unsafe) static var lastPublishDate: Date?

    /// Sampel DragGesture.onChanged sejak reset.
    static var dragSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return dragSampleCount
    }

    /// Publish faktor ke engine sejak reset (lolos semua gate).
    static var publishes: Int {
        lock.lock()
        defer { lock.unlock() }
        return publishCount
    }

    /// Waktu publish terakhir — dipakai gate jeda drag 40 ms.
    static var lastPublishAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return lastPublishDate
    }

    static func noteDragSample() {
        lock.lock()
        dragSampleCount += 1
        lock.unlock()
    }

    static func notePublish() {
        lock.lock()
        publishCount += 1
        lastPublishDate = Date()
        lock.unlock()
    }

    /// Laju rata-rata sejak reset (sampel/dtk, publish/dtk).
    static func rates() -> (dragPerSecond: Double, publishPerSecond: Double) {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = max(Date().timeIntervalSince(windowStart), 0.001)
        return (
            Double(dragSampleCount) / elapsed,
            Double(publishCount) / elapsed
        )
    }

    static func reset() {
        lock.lock()
        dragSampleCount = 0
        publishCount = 0
        windowStart = Date()
        lock.unlock()
    }
}

struct ZoomSlider: View, Equatable {
    // PERBAIKAN 13 Des 2026 (tombol tidak responsif v10): isolasi
    // subtree — CameraView meng-observe 4 ObservableObject sekaligus,
    // jadi publish gyro/histogram/bokeh mengevaluasi ulang body-nya;
    // tanpa Equatable, slider ikut dievaluasi tiap kali (closure tidak
    // bisa didiff otomatis SwiftUI). API diubah dari @Binding menjadi
    // nilai + closure: dengan Binding, == tidak bermakna karena instance
    // lama & baru sama-sama membaca nilai live engine, sehingga
    // perubahan faktor dari luar (pindah lensa) bisa terlewat dan label
    // basi. == hanya membandingkan input nilai; closure perilakunya
    // stabil (menangkap engine yang sama). @State lokal (dragT,
    // displayFactor) tetap menginvalidasi slider sendiri seperti biasa.
    // Call site CameraView WAJIB disesuaikan + diberi `.equatable()`
    // (kode persis dilaporkan ke koordinator).
    nonisolated static func == (lhs: ZoomSlider, rhs: ZoomSlider) -> Bool {
        lhs.factor == rhs.factor
            && lhs.range == rhs.range
            && lhs.hasUltrawide == rhs.hasUltrawide
            && lhs.curve == rhs.curve
            && lhs.clarity == rhs.clarity
    }

    /// Faktor zoom aktif (0.5–max) dari CaptureEngine.zoomFactor.
    var factor: Double
    /// Publish faktor baru — diteruskan CameraView ke
    /// CaptureEngine.setZoomFactor.
    var onFactorChange: (Double) -> Void
    /// Rentang zoom lensa aktif (0.5x belakang / 1x depan – maks perangkat).
    var range: ClosedRange<Double>
    /// True bila ultrawide tersedia (audit S01) — label 0.5x tetap
    /// ditampilkan di kamera depan (tap-nya menghasilkan toast engine),
    /// hanya diredupkan karena di luar rentang aktif.
    var hasUltrawide: Bool = true
    /// Kurva zoom dari Pengaturan.
    var curve = ZoomCurve()
    /// Dipanggil saat pengguna mengetuk detent 0.5x (pindah lensa).
    var onUltrawideTap: (() -> Void)?
    var clarity: Double = 0.75

    /// Posisi thumb selama drag (nil = thumb mengikuti `factor`).
    @State private var dragT: Double?
    /// Faktor yang ditampilkan label selama drag (belum tentu sudah
    /// dipublish ke engine karena gate 1%).
    @State private var displayFactor: Double = 1.0
    /// Faktor terakhir yang benar-benar dipublish ke engine (gate drag).
    @State private var lastPublished: Double = 1.0
    /// Faktor sampel drag sebelumnya (deteksi melewati detent).
    @State private var previousDragFactor: Double = 1.0
    /// Deteksi tap ganda manual di track (reset 1.0x).
    @State private var lastTapDate: Date?
    @State private var lastTapT: Double = -1

    private var atOpticalLimit: Bool {
        displayFactor >= range.upperBound - 0.01
            || displayFactor <= range.lowerBound + 0.01
    }

    /// Detent yang ditampilkan sebagai label ketuk: 0.5x bila ultrawide
    /// ada (walau di luar rentang depan), lalu 1/2/5x yang masuk rentang.
    private var detentValues: [Double] {
        var values: [Double] = []
        if hasUltrawide { values.append(0.5) }
        values += [1.0, 2.0, 5.0].filter {
            $0 >= range.lowerBound - 0.001 && $0 <= range.upperBound + 0.001
        }
        return values
    }

    /// Detent di dalam rentang aktif (tick di track + magnet snap +
    /// haptic lewati). 0.5x kamera depan tidak termasuk.
    private var tickValues: [Double] {
        detentValues.filter {
            $0 >= range.lowerBound - 0.001 && $0 <= range.upperBound + 0.001
        }
    }

    private var currentT: Double {
        dragT ?? curve.mapFactorToSlider(factor, range: range)
    }

    var body: some View {
        VStack(spacing: 2) {
            track
            detentRow
        }
        .padding(.horizontal, .dsSpace4)
        .padding(.vertical, .dsSpace2)
        // Kapsul kaca yang sama dengan ModeCarousel. Overlay dekoratif
        // DSFallbackGlass di dalamnya sudah allowsHitTesting(false)
        // sejak v8, jadi tap detent + drag track tidak tertelan —
        // termasuk di jalur fallback iOS 17 perangkat tes.
        .dsGlassCapsule(clarity: clarity)
        .onAppear {
            displayFactor = factor
            lastPublished = factor
        }
        .onChange(of: factor) { _, newValue in
            // Perubahan dari luar slider (pindah lensa, ganti kamera):
            // label + gate mengikuti, kecuali sedang drag.
            if dragT == nil {
                displayFactor = newValue
                lastPublished = newValue
            }
        }
    }

    // MARK: - Track

    private var track: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let thumbX = CGFloat(currentT) * width
            // Bentuk-bentuk di ZStack ini murni dekoratif dan TIDAK
            // menelan tap kontrol lain: tidak ada kontrol saudara di
            // dalam track, gesture drag-nya milik container ini, dan
            // tombol detent ada di baris terpisah di bawah.
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(height: 6)
                Capsule()
                    .fill(Color.dsAccentOnDark)
                    .frame(width: max(thumbX, 6), height: 6)
                ForEach(tickValues, id: \.self) { value in
                    Rectangle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: 2, height: 10)
                        .offset(
                            x: CGFloat(curve.mapFactorToSlider(value, range: range))
                                * width - 1
                        )
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: 26, height: 26)
                    .overlay {
                        Circle()
                            .fill(Color.dsAccent)
                            .frame(width: 10, height: 10)
                    }
                    .shadow(color: .black.opacity(0.3), radius: 4, x: 0, y: 2)
                    .scaleEffect(dragT != nil ? 1.15 : 1.0)
                    .animation(.dsFast, value: dragT != nil)
                    .offset(x: thumbX - 13)
            }
            .frame(width: width, height: 36)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        handleDrag(
                            locationX: value.location.x, width: width
                        )
                    }
                    .onEnded { value in
                        handleDragEnd(value: value, width: width)
                    }
            )
        }
        .frame(height: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Zoom")
        .accessibilityValue(
            "Zoom \(String(format: "%.1f", displayFactor)) kali"
        )
        .accessibilityAdjustableAction { direction in
            let step = 0.1
            let next = direction == .increment
                ? min(factor + step, range.upperBound)
                : max(factor - step, range.lowerBound)
            publish(next)
            displayFactor = next
        }
    }

    // MARK: - Baris detent + label faktor

    private var detentRow: some View {
        HStack(spacing: .dsSpace2) {
            Text(String(format: "%.1fx", displayFactor))
                .font(.dsMono)
                .foregroundStyle(
                    atOpticalLimit
                        ? Color.dsWarningOnDark : Color.dsTextOnDark
                )
                .frame(minWidth: 56, alignment: .leading)
                .accessibilityHidden(true)
            Spacer()
            ForEach(detentValues, id: \.self) { value in
                detentButton(value)
            }
        }
        .frame(height: 28)
    }

    private func detentButton(_ value: Double) -> some View {
        let isSelected = abs(log(displayFactor / value)) < 0.02
        let isOutsideRange = value < range.lowerBound - 0.001
        return Button {
            tapDetent(value)
        } label: {
            Text(detentLabel(value))
                .font(.dsMonoSmall)
                .fontWeight(isSelected ? .bold : .medium)
                .foregroundStyle(
                    isSelected
                        ? Color.dsAccentOnDark
                        : Color.dsTextOnDark.opacity(isOutsideRange ? 0.45 : 0.85)
                )
                .padding(.horizontal, .dsSpace2)
                .frame(minWidth: 44, minHeight: 28)
                .background(
                    isSelected
                        ? Color.dsAccentSoft.opacity(0.25) : Color.clear,
                    in: .capsule
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(DSPressButtonStyle())
        .accessibilityLabel(
            value == 0.5
                ? "Lensa ultrawide 0,5 kali"
                : "Zoom \(detentLabel(value))"
        )
    }

    private func detentLabel(_ value: Double) -> String {
        value == 0.5 ? "0.5x" : String(format: "%.0fx", value)
    }

    // MARK: - Drag / tap

    private func handleDrag(locationX: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        ZoomPublishStats.noteDragSample()
        let t = min(max(Double(locationX / width), 0), 1)
        let raw = curve.mapSliderToFactor(t, range: range)
        let snapped = snapToDetent(raw)
        // Haptic detent saat melewati / mendarat di 0.5/1/2/5x.
        for detent in tickValues
        where (previousDragFactor - detent) * (snapped - detent) < 0
            || (snapped == detent && previousDragFactor != detent) {
            DSHaptics.selection()
        }
        previousDragFactor = snapped
        // PERBAIKAN 13 Des 2026: tulis @State hanya bila berubah —
        // penulisan nilai sama tetap menginvalidasi body slider.
        if displayFactor != snapped { displayFactor = snapped }
        // Thumb menempel di detent selama magnet snap aktif, selain itu
        // mengikuti jari persis.
        let newDragT = snapped != raw
            ? curve.mapFactorToSlider(snapped, range: range)
            : t
        if dragT != newDragT { dragT = newDragT }
        // Gate publish (lihat header file): nilai sama tidak pernah
        // dipublish ulang (zona magnet detent dulu mempublish nilai
        // identik tiap sampel); mendarat di detent langsung diteruskan
        // (tepat 1.0x dari ultrawide harus memicu pindah lensa);
        // selain itu perubahan ≥1% relatif DAN jeda ≥40 ms sejak
        // publish terakhir (maks 25 publish/dtk selama sapuan cepat —
        // ramp AVCapture menghaluskan target di antaranya, nilai akhir
        // persis tetap dipublish handleDragEnd).
        guard snapped != lastPublished else { return }
        let isDetentLanding = tickValues.contains(snapped)
        let changedEnough = abs(log(snapped / lastPublished)) >= 0.01
        let intervalElapsed = ZoomPublishStats.lastPublishAt.map {
            Date().timeIntervalSince($0) >= 0.04
        } ?? true
        if isDetentLanding || (changedEnough && intervalElapsed) {
            publish(snapped)
        }
    }

    private func handleDragEnd(value: DragGesture.Value, width: CGFloat) {
        let isTap = abs(value.translation.width) < 8
            && abs(value.translation.height) < 8
        // Nilai akhir persis selalu dipublish (gate drag tidak boleh
        // menelan posisi berhenti jari).
        publish(displayFactor)
        dragT = nil
        // Bila engine menolak (mis. toast pindah lensa saat merekam /
        // faktor dijepit rentang device), label kembali ke faktor
        // aktif sebenarnya, bukan klaim slider.
        displayFactor = factor
        lastPublished = factor
        previousDragFactor = factor
        guard isTap, width > 0 else { return }
        // Tap ganda di track = reset 1.0x (perilaku roda lama).
        let t = min(max(Double(value.location.x / width), 0), 1)
        let now = Date()
        if let lastTapDate,
           now.timeIntervalSince(lastTapDate) < 0.35,
           abs(t - lastTapT) < 0.08 {
            self.lastTapDate = nil
            DSHaptics.selection()
            publish(1.0)
            displayFactor = factor
            lastPublished = factor
        } else {
            lastTapDate = now
            lastTapT = t
        }
    }

    private func tapDetent(_ value: Double) {
        DSHaptics.selection()
        if value == 0.5 {
            // Sudah di ultrawide: tidak ada yang perlu dipindah.
            guard abs(factor - 0.5) >= 0.01 else { return }
            // Pindah lensa (transisi blur / toast depan / toast merekam)
            // ditangani CameraView + CaptureEngine seperti chip roda lama.
            onUltrawideTap?()
            return
        }
        publish(value)
        displayFactor = factor
        lastPublished = factor
        previousDragFactor = factor
    }

    /// Magnet snap ±2% (skala log) ke detent terdekat di dalam rentang.
    private func snapToDetent(_ value: Double) -> Double {
        for detent in tickValues where abs(log(value / detent)) < 0.02 {
            return detent
        }
        return value
    }

    private func publish(_ value: Double) {
        // PERBAIKAN 13 Des 2026: faktor aktif sudah sama = engine sudah
        // di nilai itu; publish ulang hanya membakar lockForConfiguration
        // + ramp + invalidasi body CameraView tanpa perubahan apa pun
        // (@Published menembak walau nilainya identik).
        guard value != factor else {
            lastPublished = value
            return
        }
        ZoomPublishStats.notePublish()
        onFactorChange(value)
        lastPublished = value
    }
}
