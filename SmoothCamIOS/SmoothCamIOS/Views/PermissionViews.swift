// PermissionViews.swift — Layar penjelasan izin + state permission-denied.
//
// Komponen 21 (PermissionDeniedView): layar persisten sampai izin diberikan,
// tombol "Buka Pengaturan", aplikasi tidak pernah crash karena izin kosong.
// Copy ditulis fresh, bukan salinan teks situs/asli.

import SwiftUI

/// Layar penjelasan sebelum meminta izin sistem (kamera/mikrofon/Photos).
struct PermissionExplanationView: View {
    let permissions: PermissionsService
    var onRequest: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: .dsSpace5) {
            Image(systemName: "camera.fill")
                .font(.system(size: 48))
                .foregroundStyle(Color.dsAccent)
                .padding(.top, .dsSpace7)

            Text("Izin kamera & foto")
                .font(.dsTitle1)
                .foregroundStyle(Color.dsText)

            Text("LiquidCam butuh tiga izin ini supaya bisa memotret, merekam dengan suara, dan menyimpan hasilnya ke Foto.")
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMuted)

            VStack(alignment: .leading, spacing: .dsSpace4) {
                permissionRow(
                    icon: "camera.fill",
                    title: "Kamera",
                    detail: "Untuk menampilkan viewfinder dan mengambil foto/video."
                )
                permissionRow(
                    icon: "mic.fill",
                    title: "Mikrofon",
                    detail: "Untuk merekam suara bersama video."
                )
                permissionRow(
                    icon: "photo.fill",
                    title: "Foto",
                    detail: "Untuk menyimpan hasil jepretan ke perpustakaan Foto."
                )
            }

            Spacer()

            Button("Izinkan kamera & mikrofon") {
                onRequest()
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.dsAccent)
            .controlSize(.large)
            .frame(maxWidth: .infinity)

            Button("Nanti saja", role: .cancel) {
                onCancel()
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(Color.dsTextMuted)
        }
        .padding(.dsSpace5)
        .background(Color.dsBackground)
    }

    private func permissionRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: .dsSpace3) {
            Image(systemName: icon)
                .font(.system(size: 20))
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
        }
    }
}

/// Layar persisten saat izin kamera ditolak (komponen 21).
struct PermissionDeniedView: View {
    let permissions: PermissionsService
    var title: String = "Kamera tidak diizinkan"
    var message: String = "LiquidCam tidak bisa menampilkan viewfinder tanpa akses kamera. Nyalakan aksesnya di Pengaturan, lalu kembali ke sini."

    var body: some View {
        VStack(spacing: .dsSpace5) {
            Spacer()
            Image(systemName: "camera.slash.fill")
                .font(.system(size: 64))
                .foregroundStyle(Color.dsTextMuted)
            Text(title)
                .font(.dsTitle1)
                .foregroundStyle(Color.dsText)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.dsBody)
                .foregroundStyle(Color.dsTextMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, .dsSpace5)
            Button("Buka Pengaturan") {
                permissions.openSettings()
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.dsAccent)
            .controlSize(.large)
            Button("Periksa lagi") {
                permissions.refresh()
            }
            .foregroundStyle(Color.dsAccent)
            Spacer()
        }
        .padding(.dsSpace5)
        .background(Color.dsBackgroundDark)
    }
}
