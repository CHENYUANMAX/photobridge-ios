import Foundation
import Photos
import UIKit
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

// MARK: - Data Models (matching PhotoBridge v1.0 wire protocol)

struct AlbumDTO: Codable {
    let id: String
    let title: String
    let kind: String      // "smart" | "user"
    let subtype: String   // "all" | "unsorted" | "favorites" | "videos" | "live" | "screenshots" | "album"
    let count: Int
    let editable: Bool
}

struct AssetDTO: Codable {
    let id: String
    let filename: String
    let mediaType: String // "image" | "video"
    let isLivePhoto: Bool
    let isScreenshot: Bool
    let isFavorite: Bool
    let width: Int
    let height: Int
    let duration: Double
    let createdAt: Double
    let modifiedAt: Double
    let fileSize: Int64
    let albumIds: [String]
}

enum PhotoBridgeError: LocalizedError {
    case notAuthorized
    case notFound(String)
    case invalidParameter(String)
    case userCancelled
    case internalError(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized: return "未授予完整照片库访问权限"
        case .notFound(let msg): return msg
        case .invalidParameter(let msg): return msg
        case .userCancelled: return "user_cancelled"
        case .internalError(let msg): return msg
        }
    }
}

// MARK: - PhotoLibraryManager

final class PhotoLibraryManager {
    static let shared = PhotoLibraryManager()

    private let imageManager = PHCachingImageManager()
    private let thumbSemaphore = DispatchSemaphore(value: 6)
    private let tempMediaDir: URL

    private init() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoBridgeMediaCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempMediaDir = dir
    }

    // MARK: Authorization

    var authorizationStatusString: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    var isAuthorized: Bool {
        let st = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return st == .authorized || st == .limited
    }

    func requestAuthorization(completion: @escaping (PHAuthorizationStatus) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                completion(status)
            }
        }
    }

    // MARK: Summary Info

    func getDeviceInfo() -> [String: Any] {
        let imageOpts = PHFetchOptions()
        imageOpts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let photoCount = PHAsset.fetchAssets(with: imageOpts).count

        let videoOpts = PHFetchOptions()
        videoOpts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        let videoCount = PHAsset.fetchAssets(with: videoOpts).count

        let freeSpace = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0

        return [
            "ok": true,
            "deviceName": UIDevice.current.name,
            "systemVersion": "iOS \(UIDevice.current.systemVersion)",
            "totalPhotoCount": photoCount,
            "totalVideoCount": videoCount,
            "freeSpaceBytes": freeSpace
        ]
    }

    func totalAssetCount() -> Int {
        guard isAuthorized else { return 0 }
        return PHAsset.fetchAssets(with: nil).count
    }

    // MARK: Album Membership Indexing

    private func buildUserAlbumMembership() -> (userCollections: [PHAssetCollection], assetToAlbums: [String: [String]], sortedIds: Set<String>) {
        var collections: [PHAssetCollection] = []
        var assetToAlbums: [String: [String]] = [:]
        var sortedIds = Set<String>()

        let fetchResult = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        fetchResult.enumerateObjects { col, _, _ in
            collections.append(col)
            let colId = col.localIdentifier
            let assets = PHAsset.fetchAssets(in: col, options: nil)
            assets.enumerateObjects { asset, _, _ in
                let aid = asset.localIdentifier
                sortedIds.insert(aid)
                assetToAlbums[aid, default: []].append(colId)
            }
        }
        return (collections, assetToAlbums, sortedIds)
    }

    // MARK: List Albums

    func listAlbums() throws -> (smartAlbums: [AlbumDTO], userAlbums: [AlbumDTO]) {
        guard isAuthorized else { throw PhotoBridgeError.notAuthorized }

        let (userCollections, _, sortedIds) = buildUserAlbumMembership()

        let allAssets = PHAsset.fetchAssets(with: nil)
        var allCount = 0
        var unsortedCount = 0
        var favCount = 0
        var videoCount = 0
        var liveCount = 0
        var screenshotCount = 0

        allAssets.enumerateObjects { asset, _, _ in
            allCount += 1
            if !sortedIds.contains(asset.localIdentifier) {
                unsortedCount += 1
            }
            if asset.isFavorite {
                favCount += 1
            }
            if asset.mediaType == .video {
                videoCount += 1
            }
            if asset.mediaSubtypes.contains(.photoLive) {
                liveCount += 1
            }
            if asset.mediaSubtypes.contains(.photoScreenshot) {
                screenshotCount += 1
            }
        }

        let smartAlbums: [AlbumDTO] = [
            AlbumDTO(id: "smart:all", title: "全部项目", kind: "smart", subtype: "all", count: allCount, editable: false),
            AlbumDTO(id: "smart:unsorted", title: "未分类", kind: "smart", subtype: "unsorted", count: unsortedCount, editable: false),
            AlbumDTO(id: "smart:favorites", title: "个人收藏", kind: "smart", subtype: "favorites", count: favCount, editable: false),
            AlbumDTO(id: "smart:videos", title: "视频", kind: "smart", subtype: "videos", count: videoCount, editable: false),
            AlbumDTO(id: "smart:live", title: "实况照片", kind: "smart", subtype: "live", count: liveCount, editable: false),
            AlbumDTO(id: "smart:screenshots", title: "截屏", kind: "smart", subtype: "screenshots", count: screenshotCount, editable: false),
        ]

        let userAlbums: [AlbumDTO] = userCollections.map { col in
            let cnt = PHAsset.fetchAssets(in: col, options: nil).count
            return AlbumDTO(
                id: col.localIdentifier,
                title: col.localizedTitle ?? "未命名相册",
                kind: "user",
                subtype: "album",
                count: cnt,
                editable: true
            )
        }

        return (smartAlbums, userAlbums)
    }

    // MARK: List Assets (Paginated)

    func listAssets(
        albumId: String,
        offset: Int,
        limit: Int,
        mediaTypeFilter: String,
        sortOrder: String,
        query: String
    ) throws -> (total: Int, items: [AssetDTO]) {
        guard isAuthorized else { throw PhotoBridgeError.notAuthorized }

        let (_, assetToAlbums, sortedIds) = buildUserAlbumMembership()

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: sortOrder == "asc")]

        let fetchResult: PHFetchResult<PHAsset>
        if albumId.hasPrefix("smart:") {
            fetchResult = PHAsset.fetchAssets(with: options)
        } else {
            let cols = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumId], options: nil)
            guard let col = cols.firstObject else {
                return (0, [])
            }
            fetchResult = PHAsset.fetchAssets(in: col, options: options)
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var matched: [PHAsset] = []
        matched.reserveCapacity(min(fetchResult.count, 500))

        fetchResult.enumerateObjects { asset, _, _ in
            // Smart album filtering
            switch albumId {
            case "smart:unsorted":
                if sortedIds.contains(asset.localIdentifier) { return }
            case "smart:favorites":
                if !asset.isFavorite { return }
            case "smart:videos":
                if asset.mediaType != .video { return }
            case "smart:live":
                if !asset.mediaSubtypes.contains(.photoLive) { return }
            case "smart:screenshots":
                if !asset.mediaSubtypes.contains(.photoScreenshot) { return }
            default:
                break
            }

            // Secondary mediaType filter
            switch mediaTypeFilter {
            case "image":
                if asset.mediaType != .image { return }
            case "video":
                if asset.mediaType != .video { return }
            case "live":
                if !asset.mediaSubtypes.contains(.photoLive) { return }
            case "screenshot":
                if !asset.mediaSubtypes.contains(.photoScreenshot) { return }
            default:
                break
            }

            // Optional filename search
            if !trimmedQuery.isEmpty {
                let fname = self.primaryFilename(for: asset).lowercased()
                if !fname.contains(trimmedQuery) { return }
            }

            matched.append(asset)
        }

        let total = matched.count
        let safeOffset = max(0, min(offset, total))
        let safeLimit = max(1, min(limit, 500))
        let endIdx = min(total, safeOffset + safeLimit)
        let slice = safeOffset < endIdx ? Array(matched[safeOffset..<endIdx]) : []

        let dtos: [AssetDTO] = slice.map { asset in
            let meta = self.primaryResourceMeta(for: asset)
            let created = asset.creationDate?.timeIntervalSince1970 ?? 0
            let modified = asset.modificationDate?.timeIntervalSince1970 ?? created
            return AssetDTO(
                id: asset.localIdentifier,
                filename: meta.filename,
                mediaType: asset.mediaType == .video ? "video" : "image",
                isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
                isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
                isFavorite: asset.isFavorite,
                width: asset.pixelWidth,
                height: asset.pixelHeight,
                duration: asset.duration,
                createdAt: created,
                modifiedAt: modified,
                fileSize: meta.fileSize,
                albumIds: assetToAlbums[asset.localIdentifier] ?? []
            )
        }

        return (total, dtos)
    }

    private func primaryResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        if asset.mediaType == .video {
            return resources.first(where: { $0.type == .fullSizeVideo })
                ?? resources.first(where: { $0.type == .video })
                ?? resources.first
        } else {
            return resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo })
                ?? resources.first
        }
    }

    private func primaryFilename(for asset: PHAsset) -> String {
        if let res = primaryResource(for: asset), !res.originalFilename.isEmpty {
            return res.originalFilename
        }
        return asset.mediaType == .video ? "VIDEO.MOV" : "PHOTO.JPG"
    }

    private func primaryResourceMeta(for asset: PHAsset) -> (filename: String, fileSize: Int64, uti: String) {
        if let res = primaryResource(for: asset) {
            let size = (res.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
            let name = res.originalFilename.isEmpty ? (asset.mediaType == .video ? "VIDEO.MOV" : "PHOTO.JPG") : res.originalFilename
            return (name, size, res.uniformTypeIdentifier)
        }
        return (asset.mediaType == .video ? "VIDEO.MOV" : "PHOTO.JPG", 0, "public.data")
    }

    private func fetchAsset(by id: String) -> PHAsset? {
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func fetchAssets(by ids: [String]) -> [PHAsset] {
        let res = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var arr: [PHAsset] = []
        res.enumerateObjects { a, _, _ in arr.append(a) }
        return arr
    }

    private func fetchUserCollection(by id: String) -> PHAssetCollection? {
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    // MARK: Thumbnails & Previews (Hardware JPEG decode)

    func renderJPEG(assetId: String, maxSize: CGFloat, quality: CGFloat, aspectFill: Bool) -> Data? {
        guard isAuthorized, let asset = fetchAsset(by: assetId) else { return nil }
        thumbSemaphore.wait()
        defer { thumbSemaphore.signal() }

        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = aspectFill ? .fast : .exact
        opts.isNetworkAccessAllowed = true

        var jpegData: Data?
        let targetSize = CGSize(width: maxSize, height: maxSize)
        let mode: PHImageContentMode = aspectFill ? .aspectFill : .aspectFit

        imageManager.requestImage(for: asset, targetSize: targetSize, contentMode: mode, options: opts) { image, _ in
            if let img = image {
                jpegData = img.jpegData(compressionQuality: quality)
            }
        }
        return jpegData
    }

    // MARK: Original Media File Resolution (Zero-Copy Video URL or Cached Resource)

    struct ResolvedMediaFile {
        let fileURL: URL
        let filename: String
        let mimeType: String
        let fileSize: Int64
    }

    func resolveOriginalMediaFile(assetId: String, completion: @escaping (Result<ResolvedMediaFile, Error>) -> Void) {
        guard isAuthorized, let asset = fetchAsset(by: assetId) else {
            completion(.failure(PhotoBridgeError.notFound("照片或视频不存在")))
            return
        }
        let meta = primaryResourceMeta(for: asset)
        let mime = mimeType(forUTI: meta.uti, filename: meta.filename, isVideo: asset.mediaType == .video)

        // Fast zero-copy path for local videos using AVURLAsset
        if asset.mediaType == .video {
            let vOpts = PHVideoRequestOptions()
            vOpts.version = .current
            vOpts.deliveryMode = .highQualityFormat
            vOpts.isNetworkAccessAllowed = true

            imageManager.requestAVAsset(forVideo: asset, options: vOpts) { avAsset, _, _ in
                if let urlAsset = avAsset as? AVURLAsset,
                   FileManager.default.isReadableFile(atPath: urlAsset.url.path),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: urlAsset.url.path),
                   let fsize = attrs[.size] as? Int64, fsize > 0 {
                    completion(.success(ResolvedMediaFile(
                        fileURL: urlAsset.url,
                        filename: meta.filename,
                        mimeType: mime,
                        fileSize: fsize
                    )))
                    return
                }
                // Fallback to PHAssetResourceManager export
                self.exportResourceToTemp(asset: asset, filename: meta.filename, mime: mime, completion: completion)
            }
            return
        }

        // Original photo file (HEIC / JPG / PNG / RAW)
        exportResourceToTemp(asset: asset, filename: meta.filename, mime: mime, completion: completion)
    }

    private func exportResourceToTemp(
        asset: PHAsset,
        filename: String,
        mime: String,
        completion: @escaping (Result<ResolvedMediaFile, Error>) -> Void
    ) {
        guard let resource = primaryResource(for: asset) else {
            completion(.failure(PhotoBridgeError.notFound("无法获取媒体原始资源")))
            return
        }

        let safeKey = asset.localIdentifier.replacingOccurrences(of: "/", with: "_")
        let ext = (filename as NSString).pathExtension
        let destName = ext.isEmpty ? safeKey : "\(safeKey).\(ext)"
        let destURL = tempMediaDir.appendingPathComponent(destName)

        if FileManager.default.fileExists(atPath: destURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path),
           let fsize = attrs[.size] as? Int64, fsize > 0 {
            completion(.success(ResolvedMediaFile(fileURL: destURL, filename: filename, mimeType: mime, fileSize: fsize)))
            return
        }

        pruneTempCacheIfNeeded()

        let tmpPart = tempMediaDir.appendingPathComponent("\(UUID().uuidString).part")
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true

        PHAssetResourceManager.default().writeData(for: resource, toFile: tmpPart, options: opts) { err in
            if let err = err {
                try? FileManager.default.removeItem(at: tmpPart)
                completion(.failure(err))
                return
            }
            try? FileManager.default.removeItem(at: destURL)
            do {
                try FileManager.default.moveItem(at: tmpPart, to: destURL)
                let attrs = try FileManager.default.attributesOfItem(atPath: destURL.path)
                let fsize = (attrs[.size] as? Int64) ?? 0
                completion(.success(ResolvedMediaFile(fileURL: destURL, filename: filename, mimeType: mime, fileSize: fsize)))
            } catch {
                try? FileManager.default.removeItem(at: tmpPart)
                completion(.failure(error))
            }
        }
    }

    private func pruneTempCacheIfNeeded() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: tempMediaDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        var total: Int64 = 0
        var entries: [(URL, Date, Int64)] = []
        for url in files {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            let dt = vals?.contentModificationDate ?? Date.distantPast
            total += sz
            entries.append((url, dt, sz))
        }
        // Keep temp cache under 250 MB on iPhone
        let limit: Int64 = 250 * 1024 * 1024
        if total > limit {
            entries.sort { $0.1 < $1.1 }
            for (url, _, sz) in entries {
                try? FileManager.default.removeItem(at: url)
                total -= sz
                if total <= limit / 2 { break }
            }
        }
    }

    private func mimeType(forUTI uti: String, filename: String, isVideo: Bool) -> String {
        if let utType = UTType(uti), let mime = utType.preferredMIMEType {
            return mime
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "heic", "heif": return "image/heic"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return isVideo ? "video/mp4" : "application/octet-stream"
        }
    }

    // MARK: Album & Asset Mutations (Direct PhotoKit Sync)

    func createAlbum(title: String, completion: @escaping (Result<AlbumDTO, Error>) -> Void) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.failure(PhotoBridgeError.invalidParameter("相册名称不能为空")))
            return
        }
        var placeholderId: String?
        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: trimmed)
            placeholderId = req.placeholderForCreatedAssetCollection.localIdentifier
        }) { success, error in
            if success, let pid = placeholderId {
                let dto = AlbumDTO(id: pid, title: trimmed, kind: "user", subtype: "album", count: 0, editable: true)
                completion(.success(dto))
            } else {
                completion(.failure(error ?? PhotoBridgeError.internalError("创建相册失败")))
            }
        }
    }

    func renameAlbum(albumId: String, title: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let col = fetchUserCollection(by: albumId) else {
            completion(.failure(PhotoBridgeError.notFound("相册不存在或名称为空")))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetCollectionChangeRequest(for: col)?.title = trimmed
        }) { success, error in
            if success { completion(.success(())) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("重命名失败"))) }
        }
    }

    func deleteAlbum(albumId: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let col = fetchUserCollection(by: albumId) else {
            completion(.failure(PhotoBridgeError.notFound("相册不存在")))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetCollectionChangeRequest.deleteAssetCollections([col] as NSArray)
        }) { success, error in
            if success { completion(.success(())) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("删除相册失败"))) }
        }
    }

    func addAssets(assetIds: [String], to targetAlbumId: String, completion: @escaping (Result<Int, Error>) -> Void) {
        guard let targetCol = fetchUserCollection(by: targetAlbumId) else {
            completion(.failure(PhotoBridgeError.notFound("目标相册不存在")))
            return
        }
        let assets = fetchAssets(by: assetIds)
        guard !assets.isEmpty else {
            completion(.success(0))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetCollectionChangeRequest(for: targetCol)?.addAssets(assets as NSArray)
        }) { success, error in
            if success { completion(.success(assets.count)) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("归类失败"))) }
        }
    }

    func moveAssets(assetIds: [String], from sourceAlbumId: String?, to targetAlbumId: String, completion: @escaping (Result<Int, Error>) -> Void) {
        guard let targetCol = fetchUserCollection(by: targetAlbumId) else {
            completion(.failure(PhotoBridgeError.notFound("目标相册不存在")))
            return
        }
        let sourceCol = sourceAlbumId.flatMap { fetchUserCollection(by: $0) }
        let assets = fetchAssets(by: assetIds)
        guard !assets.isEmpty else {
            completion(.success(0))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetCollectionChangeRequest(for: targetCol)?.addAssets(assets as NSArray)
            if let src = sourceCol, src.localIdentifier != targetCol.localIdentifier {
                PHAssetCollectionChangeRequest(for: src)?.removeAssets(assets as NSArray)
            }
        }) { success, error in
            if success { completion(.success(assets.count)) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("移动相册失败"))) }
        }
    }

    func removeAssets(assetIds: [String], from albumId: String, completion: @escaping (Result<Int, Error>) -> Void) {
        guard let col = fetchUserCollection(by: albumId) else {
            completion(.failure(PhotoBridgeError.notFound("相册不存在")))
            return
        }
        let assets = fetchAssets(by: assetIds)
        guard !assets.isEmpty else {
            completion(.success(0))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetCollectionChangeRequest(for: col)?.removeAssets(assets as NSArray)
        }) { success, error in
            if success { completion(.success(assets.count)) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("移出相册失败"))) }
        }
    }

    func setFavorite(assetIds: [String], favorite: Bool, completion: @escaping (Result<Int, Error>) -> Void) {
        let assets = fetchAssets(by: assetIds)
        guard !assets.isEmpty else {
            completion(.success(0))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            for asset in assets {
                PHAssetChangeRequest(for: asset).isFavorite = favorite
            }
        }) { success, error in
            if success { completion(.success(assets.count)) }
            else { completion(.failure(error ?? PhotoBridgeError.internalError("收藏修改失败"))) }
        }
    }

    func deleteAssets(assetIds: [String], completion: @escaping (Result<Int, Error>) -> Void) {
        let assets = fetchAssets(by: assetIds)
        guard !assets.isEmpty else {
            completion(.success(0))
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }) { success, error in
            if success {
                completion(.success(assets.count))
            } else if ((error as? PHPhotosError)?.code == .userCancelled) || ((error as NSError?)?.code == 3072) {
                completion(.failure(PhotoBridgeError.userCancelled))
            } else {
                completion(.failure(error ?? PhotoBridgeError.internalError("删除失败")))
            }
        }
    }

    // MARK: Video Trimming (In-Place Non-Destructive Edit & Lossless Copy)

    private func removeCachedTempFiles(for assetId: String) {
        let safeKey = assetId.replacingOccurrences(of: "/", with: "_")
        guard let files = try? FileManager.default.contentsOfDirectory(at: tempMediaDir, includingPropertiesForKeys: nil) else { return }
        for url in files {
            if url.lastPathComponent == safeKey || url.lastPathComponent.hasPrefix(safeKey + ".") {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func exportTrimmedVideo(
        avAsset: AVAsset,
        startSeconds: Double,
        endSeconds: Double,
        outputURL: URL,
        completion: @escaping (Result<Double, Error>) -> Void
    ) {
        let assetDur = CMTimeGetSeconds(avAsset.duration)
        let total = (assetDur.isFinite && assetDur > 0) ? assetDur : max(endSeconds, 0.2)
        let safeStart = max(0.0, min(startSeconds, max(0.0, total - 0.2)))
        let safeEnd = max(safeStart + 0.2, min(endSeconds, total))
        let trimmedDuration = safeEnd - safeStart

        let range = CMTimeRange(
            start: CMTime(seconds: safeStart, preferredTimescale: 600),
            duration: CMTime(seconds: trimmedDuration, preferredTimescale: 600)
        )

        func runExport(preset: String, allowFallback: Bool) {
            try? FileManager.default.removeItem(at: outputURL)
            guard let exporter = AVAssetExportSession(asset: avAsset, presetName: preset) else {
                if allowFallback {
                    runExport(preset: AVAssetExportPresetHighestQuality, allowFallback: false)
                } else {
                    completion(.failure(PhotoBridgeError.internalError("无法初始化 iOS 视频剪裁导出器")))
                }
                return
            }

            let ext = outputURL.pathExtension.lowercased()
            let targetFileType: AVFileType
            if ext == "mp4" && exporter.supportedFileTypes.contains(.mp4) {
                targetFileType = .mp4
            } else if exporter.supportedFileTypes.contains(.mov) {
                targetFileType = .mov
            } else if exporter.supportedFileTypes.contains(.mp4) {
                targetFileType = .mp4
            } else if let firstType = exporter.supportedFileTypes.first {
                targetFileType = firstType
            } else {
                if allowFallback {
                    runExport(preset: AVAssetExportPresetHighestQuality, allowFallback: false)
                } else {
                    completion(.failure(PhotoBridgeError.internalError("不支持当前视频的剪裁封装格式")))
                }
                return
            }

            exporter.outputURL = outputURL
            exporter.outputFileType = targetFileType
            exporter.timeRange = range
            exporter.shouldOptimizeForNetworkUse = true

            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    completion(.success(trimmedDuration))
                case .cancelled:
                    completion(.failure(PhotoBridgeError.userCancelled))
                default:
                    if allowFallback {
                        runExport(preset: AVAssetExportPresetHighestQuality, allowFallback: false)
                    } else {
                        let msg = exporter.error?.localizedDescription ?? "iOS 视频剪裁导出失败"
                        completion(.failure(PhotoBridgeError.internalError(msg)))
                    }
                }
            }
        }

        // Prefer instant lossless passthrough for normal video files; fallback to high-quality encode for compositions/Slo-Mo
        if avAsset is AVURLAsset {
            runExport(preset: AVAssetExportPresetPassthrough, allowFallback: true)
        } else {
            runExport(preset: AVAssetExportPresetHighestQuality, allowFallback: false)
        }
    }

    func trimVideo(
        assetId: String,
        startSeconds: Double,
        endSeconds: Double,
        mode: String,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) {
        guard isAuthorized else {
            completion(.failure(PhotoBridgeError.notAuthorized))
            return
        }
        guard let asset = fetchAsset(by: assetId) else {
            completion(.failure(PhotoBridgeError.notFound("视频不存在或已被删除")))
            return
        }
        guard asset.mediaType == .video else {
            completion(.failure(PhotoBridgeError.invalidParameter("仅支持剪裁视频素材")))
            return
        }
        guard endSeconds - startSeconds >= 0.2 else {
            completion(.failure(PhotoBridgeError.invalidParameter("剪裁保留时长至少需 0.2 秒")))
            return
        }

        if mode == "copy" {
            let vOpts = PHVideoRequestOptions()
            vOpts.version = .current
            vOpts.deliveryMode = .highQualityFormat
            vOpts.isNetworkAccessAllowed = true

            imageManager.requestAVAsset(forVideo: asset, options: vOpts) { avAsset, _, _ in
                guard let avAsset = avAsset else {
                    completion(.failure(PhotoBridgeError.internalError("无法加载该视频（若在 iCloud 中请稍候重试）")))
                    return
                }
                let tempOutURL = self.tempMediaDir.appendingPathComponent("trim_\(UUID().uuidString).mov")
                self.exportTrimmedVideo(
                    avAsset: avAsset,
                    startSeconds: startSeconds,
                    endSeconds: endSeconds,
                    outputURL: tempOutURL
                ) { exportResult in
                    switch exportResult {
                    case .failure(let err):
                        try? FileManager.default.removeItem(at: tempOutURL)
                        completion(.failure(err))
                    case .success(let trimmedDuration):
                        let (userCollections, assetToAlbums, _) = self.buildUserAlbumMembership()
                        let memberAlbumIds = Set(assetToAlbums[asset.localIdentifier] ?? [])
                        let targetCollections = userCollections.filter { memberAlbumIds.contains($0.localIdentifier) }

                        var newAssetId: String = ""
                        PHPhotoLibrary.shared().performChanges({
                            guard let createReq = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tempOutURL) else {
                                return
                            }
                            createReq.creationDate = asset.creationDate
                            createReq.location = asset.location
                            createReq.isFavorite = asset.isFavorite
                            if let placeholder = createReq.placeholderForCreatedAsset {
                                newAssetId = placeholder.localIdentifier
                                for col in targetCollections {
                                    PHAssetCollectionChangeRequest(for: col)?.addAssets([placeholder] as NSArray)
                                }
                            }
                        }) { success, error in
                            try? FileManager.default.removeItem(at: tempOutURL)
                            if success && !newAssetId.isEmpty {
                                completion(.success([
                                    "ok": true,
                                    "mode": "copy",
                                    "assetId": newAssetId,
                                    "duration": trimmedDuration
                                ]))
                            } else {
                                completion(.failure(error ?? PhotoBridgeError.internalError("另存剪裁视频到相册失败")))
                            }
                        }
                    }
                }
            }
            return
        }

        // Default: "replace" — In-place non-destructive PhotoKit content edit
        guard asset.canPerform(.content) else {
            completion(.failure(PhotoBridgeError.invalidParameter("该视频不支持原位覆盖修改（如共享相册或受保护视频），请改用「另存剪裁版到手机」")))
            return
        }

        let inputOpts = PHContentEditingInputRequestOptions()
        inputOpts.isNetworkAccessAllowed = true
        // Return false so audiovisualAsset represents the currently visible video version (matching PC preview timeline)
        inputOpts.canHandleAdjustmentData = { _ in false }

        asset.requestContentEditingInput(with: inputOpts) { contentEditingInput, info in
            guard let input = contentEditingInput, let avAsset = input.audiovisualAsset else {
                let err = (info[PHContentEditingInputErrorKey] as? Error)?.localizedDescription ?? "无法打开视频编辑通道（若在 iCloud 中请确认已连接网络）"
                completion(.failure(PhotoBridgeError.internalError(err)))
                return
            }

            let output = PHContentEditingOutput(contentEditingInput: input)
            let metaDict: [String: Any] = [
                "start": startSeconds,
                "end": endSeconds,
                "version": "1.1"
            ]
            let adjDataBytes = (try? JSONSerialization.data(withJSONObject: metaDict)) ?? Data("trim".utf8)
            output.adjustmentData = PHAdjustmentData(
                formatIdentifier: "com.photobridge.ios.trim",
                formatVersion: "1.1",
                data: adjDataBytes
            )

            self.exportTrimmedVideo(
                avAsset: avAsset,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                outputURL: output.renderedContentURL
            ) { exportResult in
                switch exportResult {
                case .failure(let err):
                    completion(.failure(err))
                case .success(let trimmedDuration):
                    PHPhotoLibrary.shared().performChanges({
                        let req = PHAssetChangeRequest(for: asset)
                        req.contentEditingOutput = output
                    }) { success, error in
                        if success {
                            self.removeCachedTempFiles(for: asset.localIdentifier)
                            completion(.success([
                                "ok": true,
                                "mode": "replace",
                                "assetId": asset.localIdentifier,
                                "duration": trimmedDuration
                            ]))
                        } else if ((error as? PHPhotosError)?.code == .userCancelled) || ((error as NSError?)?.code == 3072) {
                            completion(.failure(PhotoBridgeError.userCancelled))
                        } else {
                            completion(.failure(error ?? PhotoBridgeError.internalError("保存原位剪裁修改失败")))
                        }
                    }
                }
            }
        }
    }
}
