// PhotoLibraryService.swift — Simpan / hapus / ambil hasil di Photos.
//
// File media tinggal di Photos (PHAsset); yang disimpan di SwiftData
// hanyalah localIdentifier-nya. Semua tulis memakai performChanges.
// Hapus butuh akses Photos penuh — dengan add-only saja, penghapusan
// gagal dan error-nya diteruskan ke UI (bukan diem-diem).

import AVFoundation
import Photos
import UIKit

enum PhotoLibraryError: LocalizedError {
    case noPlaceholder
    case assetNotFound

    var errorDescription: String? {
        switch self {
        case .noPlaceholder: return "Photos tidak mengembalikan pengenal aset."
        case .assetNotFound: return "Aset tidak ditemukan di Foto."
        }
    }
}

enum PhotoLibraryService {
    /// Batas thumbnail review sheet (skema: CaptureSession.thumbnailData).
    static let maxThumbnailBytes = 200 * 1024

    // MARK: Save

    /// Simpan foto ke Photos. Mengembalikan localIdentifier PHAsset.
    static func savePhoto(image: UIImage) async throws -> String {
        var localID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
            localID = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let id = localID else { throw PhotoLibraryError.noPlaceholder }
        return id
    }

    /// Simpan video ke Photos. Mengembalikan localIdentifier PHAsset.
    static func saveVideo(fileURL: URL) async throws -> String {
        var localID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            localID = request?.placeholderForCreatedAsset?.localIdentifier
        }
        guard let id = localID else { throw PhotoLibraryError.noPlaceholder }
        return id
    }

    // MARK: Delete

    /// Hapus aset dari Photos. Gagal (mis. akses add-only) -> throw.
    static func deleteAsset(localIdentifier: String) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard assets.count > 0 else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    // MARK: Read

    static func fetchImage(localIdentifier: String, targetSize: CGSize) async -> UIImage? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = assets.firstObject else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            PHImageManager.default().requestImage(
                for: asset, targetSize: targetSize, contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    // MARK: Thumbnails (≤200 KB, untuk CaptureSession.thumbnailData)

    static func makeThumbnail(from image: UIImage, maxDimension: CGFloat = 480) -> Data? {
        jpegUnderLimit(resizedImage(image, maxDimension: maxDimension))
    }

    static func makeThumbnail(fromVideoAt url: URL) -> Data? {
        let asset = AVAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        do {
            let cgImage = try generator.copyCGImage(
                at: CMTime(seconds: 0.5, preferredTimescale: 600), actualTime: nil
            )
            return jpegUnderLimit(UIImage(cgImage: cgImage))
        } catch {
            return nil
        }
    }

    private static func resizedImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    /// Turunkan kualitas JPEG sampai di bawah batas; bila masih kebesaran
    /// di kualitas terendah, kembalikan hasil terbaik (bukan nil).
    private static func jpegUnderLimit(_ image: UIImage) -> Data? {
        var quality: CGFloat = 0.85
        var data = image.jpegData(compressionQuality: quality)
        while let d = data, d.count > maxThumbnailBytes, quality > 0.3 {
            quality -= 0.15
            data = image.jpegData(compressionQuality: quality)
        }
        return data
    }
}
