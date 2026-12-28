import AVFoundation
import CoreMedia
import CoreVideo
import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Local Wallpaper Model & Store

struct LocalWallpaper: Identifiable, Hashable {
    enum Source: String, Codable {
        case bundled
        case catalogue
        case imported
    }

    let id: String
    let name: String
    let author: String?
    let sizeString: String
    let url: URL
    let source: Source
    let remoteID: String?
    let remoteThumbURL: URL?

    var isDeletable: Bool { source != .bundled }

    /// Sidecar HEVC/60fps transcode created for oversized or high-frame-rate clips.
    var optimizedURL: URL {
        url.deletingPathExtension().appendingPathExtension("opt2.mp4")
    }

    /// The file Drift previews, transfers, and installs into SpringBoard.
    var playbackURL: URL {
        FileManager.default.fileExists(atPath: optimizedURL.path) ? optimizedURL : url
    }
}

private struct StoredWallpaperRecord: Codable {
    let filename: String
    let name: String
    let author: String?
    let sizeString: String
    let source: LocalWallpaper.Source
    let remoteID: String?
    let remoteThumbURL: String?
    let addedAt: Date
}

@MainActor
final class WallpaperLibraryStore: ObservableObject {
    static let shared = WallpaperLibraryStore()

    @Published private(set) var wallpapers: [LocalWallpaper] = []
    @Published var activeWallpaperID: String = UserDefaults.standard.string(forKey: "drift_active_wallpaper_id") ?? "" {
        didSet {
            UserDefaults.standard.set(activeWallpaperID, forKey: "drift_active_wallpaper_id")
        }
    }

    private let videosDir: URL
    private let manifestURL: URL
    private var records: [StoredWallpaperRecord] = []

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        videosDir = docs.appendingPathComponent("Videos", isDirectory: true)
        manifestURL = videosDir.appendingPathComponent("manifest.json")
        try? FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)
        reload()
    }

    func savedWallpaper(forRemoteID remoteID: String) -> LocalWallpaper? {
        wallpapers.first { $0.remoteID == remoteID }
    }

    func reload() {
        loadManifest()
        var result: [LocalWallpaper] = []

        // 1. Saved / imported / downloaded videos (newest first)
        var knownFilenames = Set<String>()
        var validRecords: [StoredWallpaperRecord] = []
        for record in records.sorted(by: { $0.addedAt > $1.addedAt }) {
            let fileURL = videosDir.appendingPathComponent(record.filename)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            knownFilenames.insert(record.filename)
            validRecords.append(record)
            result.append(LocalWallpaper(
                id: "local:\(record.filename)",
                name: record.name,
                author: record.author,
                sizeString: record.sizeString,
                url: fileURL,
                source: record.source,
                remoteID: record.remoteID,
                remoteThumbURL: record.remoteThumbURL.flatMap { URL(string: $0) }
            ))
        }
        if validRecords.count != records.count {
            records = validRecords
            saveManifest()
        }

        // 2. Any manually placed .mp4/.mov files in Documents/Videos
        if let files = try? FileManager.default.contentsOfDirectory(
            at: videosDir,
            includingPropertiesForKeys: [.fileSizeKey]
        ) {
            for file in files {
                let ext = file.pathExtension.lowercased()
                let stem = file.deletingPathExtension().lastPathComponent
                guard (ext == "mp4" || ext == "mov"),
                      !stem.hasSuffix(".opt"),
                      !stem.hasSuffix(".opt2"),
                      !knownFilenames.contains(file.lastPathComponent) else {
                    continue
                }
                let sizeBytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
                result.append(LocalWallpaper(
                    id: "local:\(file.lastPathComponent)",
                    name: file.deletingPathExtension().lastPathComponent,
                    author: nil,
                    sizeString: sizeStr,
                    url: file,
                    source: .imported,
                    remoteID: nil,
                    remoteThumbURL: nil
                ))
            }
        }

        // 3. Built-in sample loops
        for name in ["Lagoon", "Ember", "Iris"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "mp4") else { continue }
            let sizeBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
            result.append(LocalWallpaper(
                id: "bundled:\(name)",
                name: name,
                author: "Built-in",
                sizeString: sizeStr,
                url: url,
                source: .bundled,
                remoteID: nil,
                remoteThumbURL: nil
            ))
        }

        wallpapers = result
    }

    func saveFromCatalogue(_ item: FrameWallpaper, downloadedTempURL: URL) async throws -> LocalWallpaper {
        if let existing = savedWallpaper(forRemoteID: item.id) {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            return existing
        }
        return try await ingestFile(
            from: downloadedTempURL,
            move: true,
            preferredExt: item.fileExtension,
            name: item.name,
            author: item.author,
            sizeHint: item.sizeString,
            source: .catalogue,
            remoteID: item.id,
            remoteThumbURL: item.imageURL
        )
    }

    func importVideo(from sourceURL: URL, name: String? = nil) async throws -> LocalWallpaper {
        let ext = sourceURL.pathExtension.lowercased()
        let displayName = (name?.isEmpty == false ? name! : sourceURL.deletingPathExtension().lastPathComponent)
        return try await ingestFile(
            from: sourceURL,
            move: false,
            preferredExt: (ext == "mov" || ext == "mp4") ? ext : "mp4",
            name: displayName,
            author: nil,
            sizeHint: nil,
            source: .imported,
            remoteID: nil,
            remoteThumbURL: nil
        )
    }

    func delete(_ wallpaper: LocalWallpaper) {
        guard wallpaper.isDeletable else { return }
        try? FileManager.default.removeItem(at: wallpaper.url)
        try? FileManager.default.removeItem(at: wallpaper.optimizedURL)
        records.removeAll { $0.filename == wallpaper.url.lastPathComponent }
        saveManifest()
        if activeWallpaperID == wallpaper.id {
            activeWallpaperID = ""
        }
        reload()
    }

    private func ingestFile(
        from sourceURL: URL,
        move: Bool,
        preferredExt: String,
        name: String,
        author: String?,
        sizeHint: String?,
        source: LocalWallpaper.Source,
        remoteID: String?,
        remoteThumbURL: URL?
    ) async throws -> LocalWallpaper {
        try FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)
        let ext = (preferredExt == "mov" || preferredExt == "mp4") ? preferredExt : "mp4"
        let filename = "\(UUID().uuidString.prefix(12)).\(ext)"
        let destURL = videosDir.appendingPathComponent(filename)

        if move {
            try FileManager.default.moveItem(at: sourceURL, to: destURL)
        } else {
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
        }

        // Verify the file is actually a playable video before keeping it.
        do {
            let asset = AVURLAsset(url: destURL)
            let playable = try await asset.load(.isPlayable)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard playable, !tracks.isEmpty else {
                throw NSError(domain: "DriftLibrary", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "The selected file is not a playable MP4 or MOV video."
                ])
            }
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            throw error
        }

        let sizeBytes = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let computedSize = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
        let record = StoredWallpaperRecord(
            filename: filename,
            name: name.isEmpty ? "Untitled Video" : String(name.prefix(80)),
            author: author,
            sizeString: (sizeHint?.isEmpty == false) ? sizeHint! : computedSize,
            source: source,
            remoteID: remoteID,
            remoteThumbURL: remoteThumbURL?.absoluteString,
            addedAt: Date()
        )
        records.append(record)
        saveManifest()
        reload()

        guard let created = wallpapers.first(where: { $0.url.lastPathComponent == filename }) else {
            throw URLError(.cannotOpenFile)
        }
        return created
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([StoredWallpaperRecord].self, from: data)
        else {
            records = []
            return
        }
        records = decoded
    }

    private func saveManifest() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }
}

// MARK: - PhotosPicker Transferable Wrapper

struct PickedMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.lowercased()
            let cleanExt = (ext == "mov" || ext == "mp4") ? ext : "mp4"
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("drift-photo-\(UUID().uuidString).\(cleanExt)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

// MARK: - Looping AVPlayerLayer View

final class LoopingPlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var currentURL: URL?

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.player = player
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(url: URL, isPlaying: Bool) {
        if currentURL != url {
            currentURL = url
            player.pause()
            looper?.disableLooping()
            looper = nil
            player.removeAllItems()
            let item = AVPlayerItem(url: url)
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        if isPlaying {
            player.play()
        } else {
            player.pause()
        }
    }

    func teardown() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        playerLayer.player = nil
        currentURL = nil
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool

    func makeUIView(context: Context) -> LoopingPlayerUIView {
        LoopingPlayerUIView()
    }

    func updateUIView(_ uiView: LoopingPlayerUIView, context: Context) {
        uiView.configure(url: url, isPlaying: isPlaying)
    }

    static func dismantleUIView(_ uiView: LoopingPlayerUIView, coordinator: ()) {
        uiView.teardown()
    }
}


// MARK: - Video Optimizer (optional HEVC high-quality, user-selected FPS)

struct VideoSourceInfo: Sendable {
    let frameRate: Double
    let width: CGFloat
    let height: CGFloat
    let isH264: Bool
    let avcLevel: Int

    var maxDimension: CGFloat { max(width, height) }
    var pixelCount: CGFloat { width * height }

    /// True when the clip exceeds iOS hardware H.264 decode limits (Level > 5.2
    /// or 4K H.264 > 60 fps) or is 4K+ oversized so native-resolution HEVC is
    /// needed for smooth preview and Home Screen compositing even at source FPS.
    var requiresHEVCOptimization: Bool {
        if isH264 && (avcLevel > 52 || (maxDimension >= 2160 && frameRate > 65)) {
            return true
        }
        return maxDimension >= 3000 || pixelCount > 4_500_000
    }

    /// Frame rates the user can choose for this source.
    var availableFrameRates: [Int] {
        var rates: [Int] = []
        let source = max(1, min(120, Int(frameRate.rounded())))
        if frameRate >= 90 { rates = [30, 60, 120] }
        else if frameRate >= 45 { rates = [30, 60] }
        if !rates.contains(source) && !rates.isEmpty { rates.append(source); rates.sort() }
        return rates
    }

    /// Default keeps the source frame rate so nothing is auto-degraded.
    var defaultFrameRate: Int {
        max(1, min(120, Int(frameRate.rounded())))
    }
}

actor VideoOptimizer {
    static let shared = VideoOptimizer()

    private var inFlight: [String: Task<URL, Error>] = [:]

    nonisolated static func sourceInfo(for source: URL) async -> VideoSourceInfo? {
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return nil
        }
        let natural = (try? await track.load(.naturalSize)) ?? .zero
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        var rawFPS = Double((try? await track.load(.nominalFrameRate)) ?? 0)
        if rawFPS <= 0,
           let minDur = try? await track.load(.minFrameDuration),
           minDur.isValid, minDur.seconds > 0 {
            rawFPS = 1.0 / minDur.seconds
        }
        let descriptions = (try? await track.load(.formatDescriptions)) ?? []
        var isH264 = false
        var avcLevel = 0
        if let desc = descriptions.first {
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            if subType == kCMVideoCodecType_H264 {
                isH264 = true
                if let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any],
                   let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
                   let avcC = atoms["avcC"] as? Data,
                   avcC.count >= 4 {
                    avcLevel = Int(avcC[3])
                }
            }
        }
        let display = CGRect(origin: .zero, size: natural).applying(transform)
        let width = abs(display.width), height = abs(display.height)
        guard width > 0, height > 0 else { return nil }
        return VideoSourceInfo(
            frameRate: rawFPS > 0 ? rawFPS : 30,
            width: width,
            height: height,
            isH264: isH264,
            avcLevel: avcLevel
        )
    }

    /// Transcode when the user picked a lower frame rate, or when the source
    /// exceeds iOS hardware H.264 decode limits / is 4K+ oversized (preserving
    /// the chosen frame rate, including 120 fps, in native-resolution HEVC).
    nonisolated static func needsTranscode(_ info: VideoSourceInfo, targetFPS: Int) -> Bool {
        if info.requiresHEVCOptimization { return true }
        return Double(targetFPS) < info.frameRate - 0.5
    }

    /// Returns an optimized sidecar URL when the user chose a lower FPS, or
    /// the original URL when the source frame rate is kept.
    func optimizedURLIfNeeded(for source: URL, fps: Int? = nil,
                             forceReencode: Bool = false) async throws -> URL {
        if source.pathExtension.lowercased() == "mp4" &&
            source.deletingPathExtension().lastPathComponent.hasSuffix(".opt2") {
            return source
        }
        let destination = source.deletingPathExtension().appendingPathExtension("opt2.mp4")
        if forceReencode {
            try? FileManager.default.removeItem(at: destination)
        } else if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        guard let info = await Self.sourceInfo(for: source) else { return source }
        let targetFPS = fps ?? info.defaultFrameRate
        guard Self.needsTranscode(info, targetFPS: targetFPS) else {
            try? FileManager.default.removeItem(at: destination)
            return source
        }
        let key = source.path + "#" + String(targetFPS)
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            try await Self.exportOptimized(source: source, destination: destination,
                                           targetFPS: targetFPS)
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }

    nonisolated private static func exportOptimized(source: URL, destination: URL,
                                                    targetFPS: Int) async throws -> URL {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw NSError(domain: "DriftVideoOptimizer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No video track found."
            ])
        }
        let duration = try await asset.load(.duration)
        guard duration.isValid, duration.seconds > 0 else {
            throw NSError(domain: "DriftVideoOptimizer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Video has no duration."
            ])
        }
        let natural = try await videoTrack.load(.naturalSize)
        let preferred = try await videoTrack.load(.preferredTransform)

        // Encode at the device's native portrait screen resolution with
        // aspect-fill cropping (matching AVPlayerLayer.resizeAspectFill), so
        // the result stays pixel-sharp while using far fewer pixels than 4K.
        let screenSize = await MainActor.run { () -> CGSize in
            let bounds = UIScreen.main.nativeBounds.size
            if bounds.width > 0 && bounds.height > 0 { return bounds }
            return CGSize(width: 1206, height: 2622)
        }
        var targetW = Int(screenSize.width.rounded())
        var targetH = Int(screenSize.height.rounded())
        if targetW < targetH {
            // nativeBounds is portrait on iPhone; keep it that way.
        } else {
            swap(&targetW, &targetH)
        }
        if targetW % 2 != 0 { targetW += 1 }
        if targetH % 2 != 0 { targetH += 1 }
        let clampedFPS = max(1, min(120, targetFPS))

        let displayRect = CGRect(origin: .zero, size: natural).applying(preferred)
        let displayW = max(1, abs(displayRect.width))
        let displayH = max(1, abs(displayRect.height))
        let fillScale = max(CGFloat(targetW) / displayW, CGFloat(targetH) / displayH)
        var transform = preferred.concatenating(CGAffineTransform(
            translationX: -displayRect.origin.x,
            y: -displayRect.origin.y
        ))
        transform = transform.concatenating(CGAffineTransform(scaleX: fillScale, y: fillScale))
        let scaledW = displayW * fillScale
        let scaledH = displayH * fillScale
        transform = transform.concatenating(CGAffineTransform(
            translationX: (CGFloat(targetW) - scaledW) / 2,
            y: (CGFloat(targetH) - scaledH) / 2
        ))

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw NSError(domain: "DriftVideoOptimizer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Could not create video composition track."
            ])
        }
        try compVideo.insertTimeRange(
            CMTimeRange(start: .zero, duration: duration),
            of: videoTrack,
            at: .zero
        )
        compVideo.preferredTransform = .identity

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: targetW, height: targetH)
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
        layerInstruction.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]

        let reader = try AVAssetReader(asset: composition)
        let readerOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [compVideo],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        )
        readerOutput.videoComposition = videoComposition
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw NSError(domain: "DriftVideoOptimizer", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Could not add video reader output."
            ])
        }
        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        // High-quality HEVC bitrate (~0.15 bits per pixel per second; ~28 Mbps
        // at 1206x2622@60) instead of Apple's low-bitrate export preset.
        let pixelRate = Double(targetW) * Double(targetH) * Double(clampedFPS)
        let bitrate = max(8_000_000, min(35_000_000, Int(pixelRate * 0.15)))
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: clampedFPS,
            AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
            AVVideoAllowFrameReorderingKey: true,
        ]
        let outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: targetW,
            AVVideoHeightKey: targetH,
            AVVideoCompressionPropertiesKey: compression,
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        writerInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: targetW,
                kCVPixelBufferHeightKey as String: targetH,
            ]
        )
        guard writer.canAdd(writerInput) else {
            throw NSError(domain: "DriftVideoOptimizer", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Could not add video writer input."
            ])
        }
        writer.add(writerInput)
        writer.shouldOptimizeForNetworkUse = true
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "DriftVideoOptimizer", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Could not start video writer."
            ])
        }
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "DriftVideoOptimizer", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Could not start video reader."
            ])
        }
        writer.startSession(atSourceTime: .zero)
        while reader.status == .reading {
            if !writerInput.isReadyForMoreMediaData {
                usleep(2000)
                continue
            }
            let keepGoing: Bool = try autoreleasepool {
                guard let sample = readerOutput.copyNextSampleBuffer() else { return false }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return true }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                    throw writer.error ?? NSError(domain: "DriftVideoOptimizer", code: 8, userInfo: [
                        NSLocalizedDescriptionKey: "Could not append encoded frame."
                    ])
                }
                return true
            }
            if !keepGoing { break }
        }
        if reader.status == .failed {
            throw reader.error ?? NSError(domain: "DriftVideoOptimizer", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "Video reader failed."
            ])
        }
        writerInput.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "DriftVideoOptimizer", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Video writer did not complete."
            ])
        }
        return destination
    }
}
