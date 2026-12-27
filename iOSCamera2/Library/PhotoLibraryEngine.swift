import Foundation
import Photos
import UIKit
import CoreImage
import ImageIO
import Combine

public struct VaultItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public var fileName: String
    public let originalFileName: String
    public let rawFileName: String?
    public let livePhotoMovieFileName: String?
    public let isRAW: Bool
    public let isProcessZero: Bool
    public let hasNativeDepth: Bool
    public let isLivePhoto: Bool
    public var styles3Unlocked: Bool
    public var styles3Note: String?
    public var lensLabel: String
    public var modeLabel: String
    public var iso: Double?
    public var shutterSeconds: Double?
    public var fNumber: Double?
    public var photoKitLocalIdentifier: String?
}

@MainActor
public final class PhotoLibraryEngine: ObservableObject {
    @Published public private(set) var items: [VaultItem] = []
    @Published public private(set) var latestThumbnail: UIImage? = nil
    @Published public private(set) var lastNotice: String? = nil

    public let vaultDirectory: URL
    private let indexURL: URL

    public init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Cam2Vault", isDirectory: true)
        self.vaultDirectory = root
        self.indexURL = root.appendingPathComponent("vault_index.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadIndex()
    }

    public func saveCapture(
        renderedData: Data,
        originalData: Data,
        rawData: Data?,
        format: CaptureFormat,
        livePhotoMovieURL: URL?,
        lensLabel: String,
        modeLabel: String,
        isProcessZero: Bool,
        hasNativeDepth: Bool,
        styles3Unlocked: Bool,
        styles3Note: String?,
        metadata: RAWMetadataSummary?,
        saveToSystemPhotos: Bool
    ) async throws -> (item: VaultItem, photosWarning: String?) {
        guard !renderedData.isEmpty, !originalData.isEmpty else {
            throw CaptureError.noImageData
        }
        defer {
            if let livePhotoMovieURL, Self.isInsideTemp(livePhotoMovieURL) {
                try? FileManager.default.removeItem(at: livePhotoMovieURL)
            }
        }

        let id = UUID()
        let ext = format.isRAW ? (renderedData == rawData ? "dng" : "heic") : format.fileExtension
        let fileName = "\(id.uuidString).\(ext)"
        let origExt = (rawData != nil && rawData == originalData) ? "dng" : ext
        let origName = "\(id.uuidString)_orig.\(origExt)"
        let rawName: String? = rawData == nil ? nil : "\(id.uuidString).dng"

        var createdURLs: [URL] = []
        var savedMovieName: String?
        var savedMovieURL: URL?

        do {
            try FileManager.default.createDirectory(at: vaultDirectory, withIntermediateDirectories: true)
            let renderURL = vaultDirectory.appendingPathComponent(fileName)
            try renderedData.write(to: renderURL, options: .atomic)
            createdURLs.append(renderURL)

            if origName != fileName {
                let origURL = vaultDirectory.appendingPathComponent(origName)
                try originalData.write(to: origURL, options: .atomic)
                createdURLs.append(origURL)
            }
            if let rawData, let rawName, rawName != fileName && rawName != origName {
                let rawURL = vaultDirectory.appendingPathComponent(rawName)
                try rawData.write(to: rawURL, options: .atomic)
                createdURLs.append(rawURL)
            }
            if let livePhotoMovieURL, FileManager.default.fileExists(atPath: livePhotoMovieURL.path) {
                let mName = "\(id.uuidString).mov"
                let mDest = vaultDirectory.appendingPathComponent(mName)
                try? FileManager.default.removeItem(at: mDest)
                try FileManager.default.copyItem(at: livePhotoMovieURL, to: mDest)
                createdURLs.append(mDest)
                savedMovieName = mName
                savedMovieURL = mDest
            }
        } catch {
            createdURLs.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }

        var item = VaultItem(
            id: id,
            createdAt: Date(),
            fileName: fileName,
            originalFileName: origName,
            rawFileName: rawName,
            livePhotoMovieFileName: savedMovieName,
            isRAW: rawData != nil || format.isRAW,
            isProcessZero: isProcessZero,
            hasNativeDepth: hasNativeDepth,
            isLivePhoto: savedMovieName != nil,
            styles3Unlocked: styles3Unlocked,
            styles3Note: styles3Note,
            lensLabel: lensLabel,
            modeLabel: modeLabel,
            iso: metadata?.iso,
            shutterSeconds: metadata?.shutterSeconds,
            fNumber: metadata?.fNumber,
            photoKitLocalIdentifier: nil
        )

        var photosWarning: String?
        if saveToSystemPhotos {
            let outcome = await saveToPhotos(
                primaryData: renderedData,
                rawData: rawData,
                livePhotoMovieURL: savedMovieURL
            )
            item.photoKitLocalIdentifier = outcome.identifier
            photosWarning = outcome.warning
        }

        items.insert(item, at: 0)
        try persistIndex()
        latestThumbnail = Self.downsampleThumbnail(from: renderedData, maxPixelSize: 220)
        lastNotice = photosWarning
        return (item, photosWarning)
    }

    /// Saves a photo to Apple Photos with:
    /// - Fixed PhotoKit resource types: RAW DNG = `.photo`, processed HEIF = `.alternatePhoto`.
    /// - Automatic retry without `.pairedVideo` if a Live Photo pair fails to save (no silent loss!).
    private func saveToPhotos(
        primaryData: Data,
        rawData: Data?,
        livePhotoMovieURL: URL?
    ) async -> (identifier: String?, warning: String?) {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return (nil, "Saved in Cam2 vault (grant Photos access to export to Apple Photos).")
        }

        let firstTry = await performPhotosCreation(primaryData: primaryData, rawData: rawData, movieURL: livePhotoMovieURL)
        if let id = firstTry.identifier {
            return (id, nil)
        }

        if livePhotoMovieURL != nil {
            CamLogger.library.warning("Live Photo save failed (\(firstTry.error ?? "unknown")); retrying as still HEIC.")
            let retry = await performPhotosCreation(primaryData: primaryData, rawData: rawData, movieURL: nil)
            if let id = retry.identifier {
                return (id, "Live Photo video couldn't pair; saved still photo to Photos.")
            }
            return (nil, "Saved in Cam2 vault; Photos export failed: \(retry.error ?? "unknown error").")
        }

        return (nil, "Saved in Cam2 vault; Photos export failed: \(firstTry.error ?? "unknown error").")
    }

    private func performPhotosCreation(primaryData: Data, rawData: Data?, movieURL: URL?) async -> (identifier: String?, error: String?) {
        var placeholderID: String?
        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                if let rawData, rawData != primaryData {
                    let rawOpts = PHAssetResourceCreationOptions()
                    rawOpts.shouldMoveFile = false
                    // Apple docs contract: DNG is .photo, processed HEIF is .alternatePhoto.
                    req.addResource(with: .photo, data: rawData, options: rawOpts)
                    req.addResource(with: .alternatePhoto, data: primaryData, options: nil)
                } else {
                    req.addResource(with: .photo, data: primaryData, options: nil)
                }
                if let movieURL {
                    let opts = PHAssetResourceCreationOptions()
                    opts.shouldMoveFile = false
                    req.addResource(with: .pairedVideo, fileURL: movieURL, options: opts)
                }
                placeholderID = req.placeholderForCreatedAsset?.localIdentifier
            }) { ok, err in
                if ok {
                    cont.resume(returning: (placeholderID, nil))
                } else {
                    cont.resume(returning: (nil, err?.localizedDescription))
                }
            }
        }
    }

    /// One-tap Gallery action to unlock iOS 27 Styles 3 (Soft Skin / Glow / Film / Grain) on a vault photo
    /// and save the patched copy to Apple Photos (never touches the original file!).
    public func unlockStyles3(
        for item: VaultItem,
        bridge: Styles3Bridge,
        renderer: MetalRenderer
    ) async throws -> String {
        guard !item.isLivePhoto else {
            return "Live Photos skip still-only Styles 3 patching to prevent Photos editor crashes."
        }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            throw CaptureError.noImageData
        }
        let sourceURL = urlForOriginal(item)
        let renderedURL = urlForRendered(item)
        let inputURL = FileManager.default.fileExists(atPath: renderedURL.path) ? renderedURL : sourceURL
        let data = try Data(contentsOf: inputURL)

        let patched: Styles3BridgeResult = try await Task.detached(priority: .userInitiated) {
            let elig = bridge.eligibility(of: data, allowSDR: true)
            if elig == .canPort || elig == .canAddTexture || elig == .alreadyHasStyles3 {
                return try bridge.unlockStyles3(heicData: data, analyzePhoto: true, detectPeople: true, allowSDR: true)
            }
            guard let ci = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
                throw CaptureError.noImageData
            }
            return try bridge.unlockStyles3FromImage(ci, renderer: renderer, metadata: [:], detectPeople: true)
        }.value

        let newName = "\(item.id.uuidString)_s3_\(UUID().uuidString.prefix(6)).heic"
        let newURL = vaultDirectory.appendingPathComponent(newName)
        try patched.data.write(to: newURL, options: .atomic)

        items[index].fileName = newName
        items[index].styles3Unlocked = true
        items[index].styles3Note = patched.textureSummary
        try persistIndex()

        let saveOutcome = await saveToPhotos(primaryData: patched.data, rawData: nil, livePhotoMovieURL: nil)
        if let warn = saveOutcome.warning {
            return "Styles 3 ready (\(patched.modeLabel)). \(warn)"
        }
        return "Styles 3 unlocked & saved to Photos (\(patched.modeLabel))!"
    }

    public func delete(item: VaultItem) throws {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items.remove(at: idx)
        try persistIndex()
        let names = [item.fileName, item.originalFileName, item.rawFileName, item.livePhotoMovieFileName].compactMap { $0 }
        for n in Set(names) {
            try? FileManager.default.removeItem(at: vaultDirectory.appendingPathComponent(n))
        }
        if let first = items.first {
            latestThumbnail = loadImage(for: first, maxPixelSize: 220)
        } else {
            latestThumbnail = nil
        }
    }

    public func urlForRendered(_ item: VaultItem) -> URL {
        vaultDirectory.appendingPathComponent(item.fileName)
    }

    public func urlForOriginal(_ item: VaultItem) -> URL {
        vaultDirectory.appendingPathComponent(item.originalFileName)
    }

    public func loadImage(for item: VaultItem, maxPixelSize: Int = 1200, useOriginal: Bool = false) -> UIImage? {
        let url = useOriginal ? urlForOriginal(item) : urlForRendered(item)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    public static func downsampleThumbnail(from data: Data, maxPixelSize: Int = 220) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([VaultItem].self, from: data) else {
            items = []
            return
        }
        items = decoded.sorted { $0.createdAt > $1.createdAt }
        if let first = items.first {
            latestThumbnail = loadImage(for: first, maxPixelSize: 220)
        }
    }

    private func persistIndex() throws {
        let data = try JSONEncoder().encode(items)
        try data.write(to: indexURL, options: .atomic)
    }

    private static func isInsideTemp(_ url: URL) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        return url.standardizedFileURL.path.hasPrefix(tmp)
    }
}
