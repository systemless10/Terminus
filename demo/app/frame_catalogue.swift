import AVFoundation
import CommonCrypto
import Foundation
import ImageIO
import UIKit

// MARK: - Frame (XKAPI) Models

struct FrameCategory: Identifiable, Hashable {
    let rawName: String
    let displayName: String
    let path: String
    let isFeatured: Bool

    var id: String { path }
    var url: URL? { FrameCrypto.encodeURL(path) }
}

struct FrameWallpaper: Identifiable, Hashable {
    let id: String
    let name: String
    let author: String?
    let sizeString: String
    let rawSize: String
    let videoURL: URL
    let imageURL: URL

    var fileExtension: String {
        let ext = videoURL.pathExtension.lowercased()
        return (ext == "mov" || ext == "mp4") ? ext : "mp4"
    }
}

// MARK: - Frame Crypto & URL Helpers

enum FrameCrypto {
    static let indexURL = URL(string: "http://api-20200527.xkspbz.com/admin-n.json")!

    private static let aesKey: Data = {
        let secret = Data("9i98X0OxViK1oJhyHnOAUKRMAdHy8jy2Ik8Xv6xJ5A4oRDLD".utf8)
        return sha256(secret)
    }()

    private static let aesIV = Data(repeating: 0, count: 16)

    static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { raw in
            _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    static func sha256Hex(_ string: String) -> String {
        sha256(Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func decryptAES256CBC(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let outCapacity = data.count + kCCBlockSizeAES128
        var outData = Data(count: outCapacity)
        var outLength = 0

        let status = outData.withUnsafeMutableBytes { outBytes in
            data.withUnsafeBytes { inBytes in
                aesIV.withUnsafeBytes { ivBytes in
                    aesKey.withUnsafeBytes { keyBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, aesKey.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress, data.count,
                            outBytes.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { return nil }
        outData.removeSubrange(outLength..<outData.count)
        return outData
    }

    static func decryptAndGunzip(_ raw: Data) -> Data? {
        guard let outer = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
              let decrypted = decryptAES256CBC(outer),
              let inner = Data(base64Encoded: decrypted, options: .ignoreUnknownCharacters),
              let json = DriftGunzipData(inner)
        else {
            return nil
        }
        return json
    }

    /// Safely percent-encodes non-ASCII / space characters in Frame API URLs
    /// (e.g. `http://cdn3-888.xkspbz.com/出包王女·梦梦.mp4`) without double-encoding
    /// scheme/host delimiters.
    static func encodeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let schemeRange = trimmed.range(of: "://") {
            let afterScheme = trimmed[schemeRange.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                let prefix = String(trimmed[..<slashIdx])
                let pathAndQuery = String(trimmed[slashIdx...])
                var allowed = CharacterSet.urlPathAllowed
                allowed.insert(charactersIn: "?&=+%")
                if let encoded = pathAndQuery.addingPercentEncoding(withAllowedCharacters: allowed),
                   let url = URL(string: prefix + encoded) {
                    return url
                }
            } else if let url = URL(string: trimmed) {
                return url
            }
        }
        if let fallback = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            return URL(string: fallback)
        }
        return URL(string: trimmed)
    }
}

// MARK: - Raw Wire Types

private struct RawIndexResponse: Decodable {
    struct Entry: Decodable {
        let name: String
        let path: String
    }
    let item: [Entry]
}

private struct RawListingResponse: Decodable {
    struct Entry: Decodable {
        let vpath: String?
        let ipath: String?
        let name: String?
        let size: String?
    }
    let wdata: [Entry]
}

// MARK: - Catalogue Service

@MainActor
final class FrameCatalogueService: ObservableObject {
    static let shared = FrameCatalogueService()

    private static let englishNames: [String: String] = [
        "首页": "Home",
        "最新": "New",
        "推荐": "Hot",
        "随机": "Random",
        "景观": "Landscapes",
        "动漫": "Anime",
        "游戏": "Games",
        "其它": "Abstract",
    ]

    private static let featuredOrder: [String] = [
        "首页", "推荐", "最新", "2K", "景观", "动漫", "游戏", "其它", "MMD", "OLED", "随机"
    ]

    private static let filteredNames: Set<String> = ["小姐姐", "再淘一下", "公告"]

    @Published private(set) var featuredCategories: [FrameCategory] = []
    @Published private(set) var creatorCategories: [FrameCategory] = []
    @Published var selectedCategory: FrameCategory?
    @Published private(set) var items: [FrameWallpaper] = []
    @Published private(set) var isLoadingIndex = false
    @Published private(set) var isLoadingListing = false
    @Published var errorMessage: String?

    private var listingCache: [String: [FrameWallpaper]] = [:]
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func loadIndexIfNeeded() async {
        guard featuredCategories.isEmpty && !isLoadingIndex else { return }
        await loadIndex(force: false)
    }

    func loadIndex(force: Bool = false) async {
        if force {
            listingCache.removeAll()
        }
        isLoadingIndex = true
        errorMessage = nil
        defer { isLoadingIndex = false }

        do {
            let (data, response) = try await session.data(from: FrameCrypto.indexURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            guard let json = FrameCrypto.decryptAndGunzip(data) else {
                throw NSError(domain: "DriftFrame", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to decrypt Frame catalogue index."
                ])
            }
            let decoded = try JSONDecoder().decode(RawIndexResponse.self, from: json)
            let featuredSet = Set(Self.featuredOrder)
            var featuredMap: [String: FrameCategory] = [:]
            var creators: [FrameCategory] = []

            for entry in decoded.item {
                if Self.filteredNames.contains(entry.name) { continue }
                let display = Self.englishNames[entry.name] ?? entry.name
                let isFeatured = featuredSet.contains(entry.name)
                let cat = FrameCategory(
                    rawName: entry.name,
                    displayName: display,
                    path: entry.path,
                    isFeatured: isFeatured
                )
                if isFeatured {
                    featuredMap[entry.name] = cat
                } else {
                    creators.append(cat)
                }
            }

            let orderedFeatured = Self.featuredOrder.compactMap { featuredMap[$0] }
            self.featuredCategories = orderedFeatured
            self.creatorCategories = creators

            if selectedCategory == nil, let first = orderedFeatured.first {
                selectedCategory = first
                await loadListing(for: first, force: force)
            } else if let current = selectedCategory {
                await loadListing(for: current, force: force)
            }
        } catch {
            if !Task.isCancelled {
                errorMessage = "Couldn’t load Frame catalogue: \(error.localizedDescription)"
            }
        }
    }

    func selectCategory(_ category: FrameCategory) async {
        selectedCategory = category
        await loadListing(for: category, force: false)
    }

    func loadListing(for category: FrameCategory, force: Bool = false) async {
        if !force, let cached = listingCache[category.id] {
            items = cached
            errorMessage = nil
            return
        }
        guard let url = category.url else {
            errorMessage = "Invalid category URL."
            return
        }
        isLoadingListing = true
        errorMessage = nil
        defer { isLoadingListing = false }

        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            guard let json = FrameCrypto.decryptAndGunzip(data) else {
                throw NSError(domain: "DriftFrame", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to decrypt category listing."
                ])
            }
            let decoded = try JSONDecoder().decode(RawListingResponse.self, from: json)
            var rawEntries = decoded.wdata
            if rawEntries.first?.size == "32.78MB" {
                rawEntries.removeFirst()
            }

            var seen = Set<String>()
            var parsed: [FrameWallpaper] = []
            parsed.reserveCapacity(rawEntries.count)

            for entry in rawEntries {
                guard let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty,
                      let vStr = entry.vpath, let videoURL = FrameCrypto.encodeURL(vStr),
                      let iStr = entry.ipath, let imageURL = FrameCrypto.encodeURL(iStr)
                else { continue }

                let dedupeKey = videoURL.absoluteString
                if !seen.insert(dedupeKey).inserted { continue }

                let rawSize = entry.size ?? ""
                let (author, sizeDisplay) = Self.parseSizeMetadata(rawSize)
                parsed.append(FrameWallpaper(
                    id: dedupeKey,
                    name: name,
                    author: author,
                    sizeString: sizeDisplay,
                    rawSize: rawSize,
                    videoURL: videoURL,
                    imageURL: imageURL
                ))
            }

            if category.rawName != "随机" {
                listingCache[category.id] = parsed
            }
            if selectedCategory?.id == category.id {
                items = parsed
            }
        } catch {
            if !Task.isCancelled && selectedCategory?.id == category.id {
                errorMessage = "Couldn’t load \(category.displayName): \(error.localizedDescription)"
            }
        }
    }

    func clearMemoryCaches() {
        listingCache.removeAll()
        ThumbnailCache.shared.clearMemory()
    }

    private static func parseSizeMetadata(_ raw: String) -> (author: String?, size: String) {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return (nil, "") }
        let author = lines.first { $0.hasPrefix("@") }
        let size = lines.first {
            let upper = $0.uppercased()
            return upper.contains("MB") || upper.contains("KB") || upper.contains("GB")
        } ?? lines.last ?? ""
        return (author, size)
    }
}

// MARK: - Downsampled WebP & Video Thumbnail Cache

final class ThumbnailCache {
    static let shared = ThumbnailCache()

    private let memory = NSCache<NSString, UIImage>()
    private let diskDir: URL
    private let session: URLSession

    private init() {
        memory.countLimit = 140
        memory.totalCostLimit = 28 * 1024 * 1024

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskDir = caches.appendingPathComponent("DriftThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 15
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func cachedImage(forKey key: String) -> UIImage? {
        memory.object(forKey: key as NSString)
    }

    func clearMemory() {
        memory.removeAllObjects()
    }

    func remoteThumbnail(for url: URL, maxPixelSize: CGFloat = 440) async -> UIImage? {
        let key = url.absoluteString
        if let hit = memory.object(forKey: key as NSString) {
            return hit
        }

        let diskURL = diskDir.appendingPathComponent(FrameCrypto.sha256Hex(key) + ".thumb")
        if let data = try? Data(contentsOf: diskURL),
           let decoded = Self.decodeDownsampled(data: data, maxPixelSize: maxPixelSize) {
            storeInMemory(decoded, forKey: key)
            return decoded
        }

        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard !Task.isCancelled,
                  let decoded = Self.decodeDownsampled(data: data, maxPixelSize: maxPixelSize)
            else { return nil }
            try? data.write(to: diskURL, options: .atomic)
            storeInMemory(decoded, forKey: key)
            return decoded
        } catch {
            return nil
        }
    }

    func localVideoThumbnail(for url: URL, maxPixelSize: CGFloat = 440) async -> UIImage? {
        let key = "local:" + url.path
        if let hit = memory.object(forKey: key as NSString) {
            return hit
        }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize * 1.8)
        do {
            let result = try await generator.image(at: .zero)
            guard !Task.isCancelled else { return nil }
            let image = UIImage(cgImage: result.image)
            storeInMemory(image, forKey: key)
            return image
        } catch {
            return nil
        }
    }

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: key as NSString, cost: max(cost, 1))
    }

    /// Uses ImageIO to decode static or animated WebP / JPEG / PNG at thumbnail
    /// dimensions (frame 0 for animated WebP) without full-size bitmap spikes.
    private static func decodeDownsampled(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }
}

// MARK: - Video Downloader with Live Progress

@MainActor
final class FrameDownloadManager: NSObject, ObservableObject {
    static let shared = FrameDownloadManager()

    @Published private(set) var progressByID: [String: Double] = [:]

    private var activeTasks: [String: URLSessionDownloadTask] = [:]
    private var idByTaskID: [Int: String] = [:]
    private var continuationsByTaskID: [Int: CheckedContinuation<URL, Error>] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func isDownloading(_ id: String) -> Bool {
        activeTasks[id] != nil
    }

    func cancel(_ id: String) {
        activeTasks[id]?.cancel()
    }

    func download(item: FrameWallpaper) async throws -> URL {
        if let existingTask = activeTasks[item.id] {
            existingTask.cancel()
        }
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: item.videoURL)
            activeTasks[item.id] = task
            idByTaskID[task.taskIdentifier] = item.id
            continuationsByTaskID[task.taskIdentifier] = continuation
            progressByID[item.id] = 0.01
            task.resume()
        }
    }
}

extension FrameDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0.01), 0.99)
        } else {
            fraction = 0.1
        }
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            if let itemID = self.idByTaskID[taskID],
               self.activeTasks[itemID]?.taskIdentifier == taskID {
                self.progressByID[itemID] = fraction
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let tmpCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-dl-\(UUID().uuidString).mp4")
        var copyError: Error?
        if (200...299).contains(httpStatus) {
            do {
                try FileManager.default.moveItem(at: location, to: tmpCopy)
            } catch {
                copyError = error
            }
        } else {
            copyError = URLError(.badServerResponse)
        }

        Task { @MainActor in
            if let itemID = self.idByTaskID.removeValue(forKey: taskID),
               self.activeTasks[itemID]?.taskIdentifier == taskID {
                self.activeTasks.removeValue(forKey: itemID)
                self.progressByID.removeValue(forKey: itemID)
            }
            if let continuation = self.continuationsByTaskID.removeValue(forKey: taskID) {
                if let copyError {
                    try? FileManager.default.removeItem(at: tmpCopy)
                    continuation.resume(throwing: copyError)
                } else {
                    continuation.resume(returning: tmpCopy)
                }
            } else {
                try? FileManager.default.removeItem(at: tmpCopy)
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        Task { @MainActor in
            if let itemID = self.idByTaskID.removeValue(forKey: taskID),
               self.activeTasks[itemID]?.taskIdentifier == taskID {
                self.activeTasks.removeValue(forKey: itemID)
                self.progressByID.removeValue(forKey: itemID)
            }
            if let continuation = self.continuationsByTaskID.removeValue(forKey: taskID) {
                continuation.resume(throwing: error)
            }
        }
    }
}
