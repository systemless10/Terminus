import AVFoundation
import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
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
        url.deletingPathExtension().appendingPathExtension("opt.mp4")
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
                guard (ext == "mp4" || ext == "mov"), !knownFilenames.contains(file.lastPathComponent) else {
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

        // Transcode oversized / >60fps clips once on import so preview and
        // SpringBoard playback stay smooth. Failure keeps the original file.
        _ = try? await VideoOptimizer.shared.optimizedURLIfNeeded(for: destURL)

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


// MARK: - Video Optimizer (HEVC 60 fps, display-friendly, no audio)

actor VideoOptimizer {
    static let shared = VideoOptimizer()

    private var inFlight: [String: Task<URL, Error>] = [:]

    func optimizedURLIfNeeded(for source: URL) async throws -> URL {
        if source.pathExtension.lowercased() == "mp4" &&
            source.deletingPathExtension().lastPathComponent.hasSuffix(".opt") {
            return source
        }
        let destination = source.deletingPathExtension().appendingPathExtension("opt.mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        guard await Self.needsOptimization(source) else { return source }
        if let existing = inFlight[source.path] {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            try await Self.exportOptimized(source: source, destination: destination)
        }
        inFlight[source.path] = task
        defer { inFlight[source.path] = nil }
        return try await task.value
    }

    nonisolated static func needsOptimization(_ source: URL) async -> Bool {
        let destination = source.deletingPathExtension().appendingPathExtension("opt.mp4")
        if FileManager.default.fileExists(atPath: destination.path) { return false }
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return false
        }
        let natural = (try? await track.load(.naturalSize)) ?? .zero
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
        let display = CGRect(origin: .zero, size: natural).applying(transform)
        let width = abs(display.width), height = abs(display.height)
        if max(width, height) > 1920.5 { return true }
        if fps > 60.5 { return true }
        return false
    }

    nonisolated private static func exportOptimized(source: URL, destination: URL) async throws -> URL {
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
        let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let displayRect = CGRect(origin: .zero, size: natural).applying(preferred)
        let displayW = max(1, abs(displayRect.width))
        let displayH = max(1, abs(displayRect.height))
        let maxSide = max(displayW, displayH)
        let downscale: CGFloat = maxSide > 1920 ? 1920 / maxSide : 1
        let targetW = max(2, Int((displayW * downscale).rounded() / 2) * 2)
        let targetH = max(2, Int((displayH * downscale).rounded() / 2) * 2)
        let targetFPS = max(1, min(60, nominalFPS > 0 ? nominalFPS : 60))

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
        videoComposition.frameDuration = CMTime(
            value: 1,
            timescale: CMTimeScale(Int32(targetFPS.rounded()))
        )

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)

        var transform = preferred.concatenating(CGAffineTransform(
            translationX: -displayRect.origin.x,
            y: -displayRect.origin.y
        ))
        let fitScale = min(CGFloat(targetW) / displayW, CGFloat(targetH) / displayH)
        transform = transform.concatenating(CGAffineTransform(scaleX: fitScale, y: fitScale))
        let scaledW = displayW * fitScale
        let scaledH = displayH * fitScale
        transform = transform.concatenating(CGAffineTransform(
            translationX: (CGFloat(targetW) - scaledW) / 2,
            y: (CGFloat(targetH) - scaledH) / 2
        ))
        layerInstruction.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]

        let preset = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHEVC1920x1080) != nil
            ? AVAssetExportPresetHEVC1920x1080
            : AVAssetExportPreset1920x1080
        guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw NSError(domain: "DriftVideoOptimizer", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Video export session unavailable."
            ])
        }
        try? FileManager.default.removeItem(at: destination)
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true
        exporter.timeRange = CMTimeRange(start: .zero, duration: duration)
        try await exporter.export(to: destination, as: .mp4)
        return destination
    }
}
