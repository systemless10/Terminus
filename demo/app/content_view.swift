import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Root Tab Shell

struct ContentView: View {
    @StateObject private var library = WallpaperLibraryStore.shared
    @StateObject private var catalogue = FrameCatalogueService.shared
    @StateObject private var downloader = FrameDownloadManager.shared
    @StateObject private var widgets = WidgetStore.shared

    @State private var selectedTab = 0
    @State private var activePreview: PreviewTarget?
    @State private var showingLogSheet = false

    var body: some View {
        TabView(selection: $selectedTab) {
            LibraryTabView(
                library: library,
                onSelect: { activePreview = .local($0) },
                onShowLogs: { showingLogSheet = true }
            )
            .tabItem {
                Label("Library", systemImage: "photo.stack")
            }
            .tag(0)

            CatalogueTabView(
                catalogue: catalogue,
                library: library,
                downloader: downloader,
                onSelect: { item in
                    if let saved = library.savedWallpaper(forRemoteID: item.id) {
                        activePreview = .local(saved)
                    } else {
                        activePreview = .remote(item)
                    }
                }
            )
            .tabItem {
                Label("Catalogue", systemImage: "square.grid.2x2")
            }
            .tag(1)

            WidgetsTabView(
                store: widgets,
                library: library,
                onShowLogs: { showingLogSheet = true }
            )
            .tabItem {
                Label("Widgets", systemImage: "square.on.square")
            }
            .tag(2)
        }
        .tint(.white)
        .fullScreenCover(item: $activePreview) { target in
            WallpaperPreviewSheet(
                target: target,
                library: library,
                downloader: downloader,
                onShowLogs: { showingLogSheet = true }
            )
        }
        .sheet(isPresented: $showingLogSheet) {
            LogViewerSheet()
        }
        .onAppear {
            handleLaunchArguments()
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            Task { @MainActor in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let saved = try? await library.importVideo(from: url) {
                    selectedTab = 0
                    activePreview = .local(saved)
                }
            }
        }
    }

    private func handleLaunchArguments() {
        let args = CommandLine.arguments
        guard args.contains("--auto-run") else { return }
        let requestedName = args
            .first(where: { $0.hasPrefix("--clip=") })
            .map { String($0.dropFirst("--clip=".count)) } ?? "Lagoon"
        if let clip = library.wallpapers.first(where: { $0.name == requestedName }) ?? library.wallpapers.first {
            activePreview = .local(clip)
        }
    }
}

// MARK: - Preview Target

enum PreviewTarget: Identifiable, Hashable {
    case local(LocalWallpaper)
    case remote(FrameWallpaper)

    var id: String {
        switch self {
        case .local(let w): return "local:\(w.id)"
        case .remote(let f): return "remote:\(f.id)"
        }
    }

    var title: String {
        switch self {
        case .local(let w): return w.name
        case .remote(let f): return f.name
        }
    }

    var subtitle: String {
        switch self {
        case .local(let w):
            return [w.author, w.sizeString].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        case .remote(let f):
            return [f.author, f.sizeString].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    var streamURL: URL {
        switch self {
        case .local(let w): return w.playbackURL
        case .remote(let f): return f.videoURL
        }
    }
}

// MARK: - Library Tab

private struct LibraryTabView: View {
    @ObservedObject var library: WallpaperLibraryStore
    let onSelect: (LocalWallpaper) -> Void
    let onShowLogs: () -> Void

    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var errorMessage: String?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private var savedItems: [LocalWallpaper] {
        library.wallpapers.filter { $0.source != .bundled }
    }

    private var bundledItems: [LocalWallpaper] {
        library.wallpapers.filter { $0.source == .bundled }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !savedItems.isEmpty {
                        sectionHeader("Saved", count: savedItems.count)
                        grid(for: savedItems)
                    }

                    sectionHeader(savedItems.isEmpty ? "Wallpapers" : "Built-in", count: bundledItems.count)
                    grid(for: bundledItems)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Drift")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: onShowLogs) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Logs")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            showingPhotoPicker = true
                        } label: {
                            Label("Import from Photos", systemImage: "photo.on.rectangle")
                        }
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Import from Files", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                    }
                    .disabled(isImporting)
                }
            }
            .overlay {
                if isImporting {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Importing video…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $pickedPhotoItem,
                matching: .videos,
                preferredItemEncoding: .current
            )
            .onChange(of: pickedPhotoItem) { newItem in
                guard let newItem else { return }
                pickedPhotoItem = nil
                importFromPhotos(newItem)
            }
            .sheet(isPresented: $showingFileImporter) {
                VideoDocumentPicker(
                    onPick: { url in
                        showingFileImporter = false
                        importFromFileURL(url)
                    },
                    onCancel: {
                        showingFileImporter = false
                    }
                )
                .ignoresSafeArea()
            }
            .alert("Import Failed", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                library.reload()
            }
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    private func grid(for items: [LocalWallpaper]) -> some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(items) { item in
                Button {
                    onSelect(item)
                } label: {
                    LocalWallpaperCard(
                        wallpaper: item,
                        isActive: library.activeWallpaperID == item.id
                    )
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        onSelect(item)
                    } label: {
                        Label("Preview & Set", systemImage: "play.fill")
                    }
                    ShareLink(item: item.url) {
                        Label("Export Video", systemImage: "square.and.arrow.up")
                    }
                    if item.isDeletable {
                        Button(role: .destructive) {
                            library.delete(item)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func importFromPhotos(_ item: PhotosPickerItem) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                guard let movie = try await item.loadTransferable(type: PickedMovieFile.self) else {
                    throw NSError(domain: "DriftLibrary", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Couldn’t read the selected video from Photos."
                    ])
                }
                defer { try? FileManager.default.removeItem(at: movie.url) }
                let saved = try await library.importVideo(from: movie.url, name: "Photo Video")
                onSelect(saved)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func importFromFileURL(_ url: URL) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    let tmpPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
                    if url.standardizedFileURL.path.hasPrefix(tmpPath) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
                let saved = try await library.importVideo(from: url)
                try? await Task.sleep(nanoseconds: 250_000_000)
                onSelect(saved)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct VideoDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [
            .movie, .video, .mpeg4Movie, .quickTimeMovie, .audiovisualContent, .data, .item
        ]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            } else {
                onCancel()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

private struct LocalWallpaperCard: View {
    let wallpaper: LocalWallpaper
    let isActive: Bool

    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color(uiColor: .secondarySystemBackground)

            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                colors: [.clear, .black.opacity(0.72)],
                startPoint: .center,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(wallpaper.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !wallpaper.sizeString.isEmpty {
                    Text(wallpaper.sizeString)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(11)
        }
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
        .clipped()
        .overlay(alignment: .topTrailing) {
            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .padding(9)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isActive ? Color.white.opacity(0.55) : Color.white.opacity(0.08), lineWidth: isActive ? 1.5 : 0.5)
        )
        .task(id: wallpaper.playbackURL) {
            if let remoteThumb = wallpaper.remoteThumbURL,
               let cached = await ThumbnailCache.shared.remoteThumbnail(for: remoteThumb) {
                thumbnail = cached
                return
            }
            thumbnail = await ThumbnailCache.shared.localVideoThumbnail(for: wallpaper.playbackURL)
        }
    }
}

// MARK: - Frame Catalogue Tab

private struct CatalogueTabView: View {
    @ObservedObject var catalogue: FrameCatalogueService
    @ObservedObject var library: WallpaperLibraryStore
    @ObservedObject var downloader: FrameDownloadManager
    let onSelect: (FrameWallpaper) -> Void

    @State private var searchText = ""
    @State private var visibleLimit = 60
    @State private var showingCreatorsSheet = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private var filteredItems: [FrameWallpaper] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return catalogue.items }
        return catalogue.items.filter { item in
            item.name.localizedCaseInsensitiveContains(query) ||
            (item.author?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var displayedItems: ArraySlice<FrameWallpaper> {
        filteredItems.prefix(visibleLimit)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryBar

                Group {
                    if (catalogue.isLoadingIndex || catalogue.isLoadingListing) && catalogue.items.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("Loading Frame catalogue…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let error = catalogue.errorMessage, catalogue.items.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                            Button("Try Again") {
                                Task {
                                    if let cat = catalogue.selectedCategory {
                                        await catalogue.loadListing(for: cat, force: true)
                                    } else {
                                        await catalogue.loadIndex(force: true)
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if filteredItems.isEmpty {
                        VStack(spacing: 8) {
                            Text("No matching wallpapers")
                                .font(.subheadline.weight(.medium))
                            Text("Try a different search or category.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            HStack {
                                Text(catalogue.selectedCategory?.displayName ?? "Catalogue")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(filteredItems.count) videos")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                            .padding(.bottom, 6)

                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(displayedItems) { item in
                                    Button {
                                        onSelect(item)
                                    } label: {
                                        CatalogueWallpaperCard(
                                            item: item,
                                            isSaved: library.savedWallpaper(forRemoteID: item.id) != nil,
                                            downloadProgress: downloader.progressByID[item.id]
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        if item.id == displayedItems.last?.id,
                                           visibleLimit < filteredItems.count {
                                            visibleLimit += 60
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 28)
                        }
                        .refreshable {
                            if let cat = catalogue.selectedCategory {
                                await catalogue.loadListing(for: cat, force: true)
                            } else {
                                await catalogue.loadIndex(force: true)
                            }
                        }
                    }
                }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Catalogue")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, prompt: "Search Frame wallpapers")
            .toolbar {
                if !catalogue.creatorCategories.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            showingCreatorsSheet = true
                        } label: {
                            Label("Creators", systemImage: "person.2")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline)
                        }
                    }
                }
            }
            .sheet(isPresented: $showingCreatorsSheet) {
                CreatorPickerSheet(
                    creators: catalogue.creatorCategories,
                    selected: catalogue.selectedCategory
                ) { chosen in
                    showingCreatorsSheet = false
                    visibleLimit = 60
                    Task { await catalogue.selectCategory(chosen) }
                }
            }
            .onChange(of: searchText) { _ in
                visibleLimit = 60
            }
            .task {
                await catalogue.loadIndexIfNeeded()
            }
        }
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let current = catalogue.selectedCategory, !current.isFeatured {
                    categoryPill(current, isSelected: true)
                }
                ForEach(catalogue.featuredCategories) { category in
                    categoryPill(category, isSelected: catalogue.selectedCategory?.id == category.id)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .bottom) {
            Divider().opacity(0.35)
        }
    }

    private func categoryPill(_ category: FrameCategory, isSelected: Bool) -> some View {
        Button {
            visibleLimit = 60
            Task { await catalogue.selectCategory(category) }
        } label: {
            Text(category.displayName)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .black : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    isSelected ? Color.white : Color(uiColor: .secondarySystemFill),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}

private struct CatalogueWallpaperCard: View {
    let item: FrameWallpaper
    let isSaved: Bool
    let downloadProgress: Double?

    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color(uiColor: .secondarySystemBackground)

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                ProgressView()
                    .scaleEffect(0.75)
                    .tint(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                colors: [.clear, .black.opacity(0.76)],
                startPoint: .center,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if !item.sizeString.isEmpty {
                        Text(item.sizeString)
                    }
                    if let author = item.author {
                        Text("·")
                        Text(author)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
            }
            .padding(11)
        }
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
        .clipped()
        .overlay(alignment: .topTrailing) {
            if let downloadProgress {
                ZStack {
                    Circle().fill(.black.opacity(0.6))
                    Circle()
                        .stroke(.white.opacity(0.25), lineWidth: 2)
                        .padding(5)
                    Circle()
                        .trim(from: 0, to: CGFloat(downloadProgress))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(5)
                }
                .frame(width: 26, height: 26)
                .padding(8)
            } else if isSaved {
                Image(systemName: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .padding(9)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .task(id: item.imageURL) {
            if let cached = ThumbnailCache.shared.cachedImage(forKey: item.imageURL.absoluteString) {
                image = cached
                return
            }
            image = await ThumbnailCache.shared.remoteThumbnail(for: item.imageURL)
        }
    }
}

private struct CreatorPickerSheet: View {
    let creators: [FrameCategory]
    let selected: FrameCategory?
    let onSelect: (FrameCategory) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [FrameCategory] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return creators }
        return creators.filter { $0.displayName.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List(filtered) { creator in
                Button {
                    onSelect(creator)
                } label: {
                    HStack {
                        Text(creator.displayName)
                            .foregroundStyle(.primary)
                        Spacer()
                        if selected?.id == creator.id {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Creators")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Filter creators")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Apply Haptics

private enum ApplyHaptics {
    static func start() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()
    }

    static func step() {
        let generator = UIImpactFeedbackGenerator(style: .soft)
        generator.prepare()
        generator.impactOccurred(intensity: 0.8)
    }

    static func success() {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(.success)
    }

    static func error() {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(.error)
    }
}

// MARK: - Full-Screen Preview & Apply Sheet

private struct WallpaperPreviewSheet: View {
    private enum ApplyPhase: Int {
        case idle = 0
        case kaslr = 1
        case exploit = 2
        case find = 3
        case remote = 4
        case done = 5
        case failed = 6
        case remote2 = 7
        case remote3 = 8
        case findBridge = 9
        case findAttach = 10
        case findVerify = 11
        case findSession = 12

        var isRunning: Bool {
            switch self {
            case .kaslr, .exploit, .find, .findBridge, .findAttach,
                 .findVerify, .findSession, .remote, .remote2, .remote3:
                return true
            case .idle, .done, .failed: return false
            }
        }

        var statusText: String {
            switch self {
            case .idle: return ""
            case .kaslr: return "Defeating kASLR…"
            case .exploit: return "Running kernel exploit…"
            case .find: return "Locating SpringBoard…"
            case .findBridge: return "Preparing kernel bridge…"
            case .findAttach: return "Attaching to SpringBoard…"
            case .findVerify: return "Verifying SpringBoard access…"
            case .findSession: return "Opening fast transfer session…"
            case .remote: return "Transferring video (1/3)…"
            case .remote2: return "Saving in SpringBoard (2/3)…"
            case .remote3: return "Installing wallpaper (3/3)…"
            case .done: return "Wallpaper installed"
            case .failed: return "Failed — reboot and try again"
            }
        }
    }

    let target: PreviewTarget
    @ObservedObject var library: WallpaperLibraryStore
    @ObservedObject var downloader: FrameDownloadManager
    let onShowLogs: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var showClockOverlay = false
    @State private var applyPhase: ApplyPhase = .idle
    @State private var savedLocal: LocalWallpaper?
    @State private var errorMessage: String?
    @State private var applyStartedAt: Date?
    @State private var isOptimizing = false
    @State private var availableFrameRates: [Int] = []
    @State private var selectedFrameRate = 0
    @State private var sourceFrameRate: Double = 0
    @State private var sourceRequiresHEVC = false
    @AppStorage("drift_hide_dock_pill") private var hideDockPill = true
    @AppStorage("drift_widgets_above_icons") private var widgetsAboveIcons = false
    @AppStorage("drift_mini_dock_2x2") private var miniDock2x2 = true

    private var effectiveLocal: LocalWallpaper? {
        if let savedLocal { return savedLocal }
        switch target {
        case .local(let w): return w
        case .remote(let f): return library.savedWallpaper(forRemoteID: f.id)
        }
    }

    private var activeDownloadProgress: Double? {
        guard case .remote(let f) = target else { return nil }
        return downloader.progressByID[f.id]
    }

    private var previewVideoURL: URL {
        effectiveLocal?.playbackURL ?? target.streamURL
    }

    private var shouldPlayPreview: Bool {
        scenePhase == .active && !applyPhase.isRunning && !isOptimizing
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !applyPhase.isRunning {
                if isOptimizing {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("Optimizing video for iPhone…")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                        Text("HEVC · \(selectedFrameRate > 0 ? "\(selectedFrameRate) fps" : "optimized") · audio removed")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                } else {
                    LoopingVideoView(
                        url: previewVideoURL,
                        isPlaying: shouldPlayPreview
                    )
                    .ignoresSafeArea()
                }
            }

            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.55), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 120)

                Spacer()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.82)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 240)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            if showClockOverlay && !applyPhase.isRunning {
                VStack(spacing: 4) {
                    Text(Date(), format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                    Text(Date(), style: .time)
                        .font(.system(size: 76, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                    Spacer()
                }
                .padding(.top, 76)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                .allowsHitTesting(false)
            }

            VStack {
                topBar
                Spacer()
                bottomControls
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .statusBarHidden(showClockOverlay)
        .interactiveDismissDisabled(applyPhase.isRunning || activeDownloadProgress != nil)
        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            prepareVideoOptions()
            if CommandLine.arguments.contains("--auto-run"), let local = effectiveLocal {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    applyLocalWallpaper(local)
                }
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                if case .remote(let f) = target {
                    downloader.cancel(f.id)
                }
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .disabled(applyPhase.isRunning)

            Spacer()

            if !applyPhase.isRunning {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showClockOverlay.toggle()
                    }
                } label: {
                    Image(systemName: showClockOverlay ? "clock.fill" : "clock")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Toggle Lock Screen Preview")
            }
        }
    }

    @ViewBuilder
    private var bottomControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(target.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if !target.subtitle.isEmpty {
                    Text(target.subtitle)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }

            if applyPhase == .idle && !isOptimizing && !availableFrameRates.isEmpty &&
                effectiveLocal != nil {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Playback frame rate")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Spacer()
                        if sourceFrameRate > 0 {
                            Text(sourceRequiresHEVC
                                ? "Source \(Int(sourceFrameRate.rounded())) fps · HEVC"
                                : "Source \(Int(sourceFrameRate.rounded())) fps")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    Picker("Playback frame rate", selection: Binding(
                        get: { selectedFrameRate },
                        set: { changeFrameRate($0) }
                    )) {
                        ForEach(availableFrameRates, id: \.self) { fps in
                            Text("\(fps) fps").tag(fps)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            }

            if applyPhase == .idle && !isOptimizing && effectiveLocal != nil {
                Toggle(isOn: $hideDockPill) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Hide Dock Pill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                        Text("Hides the dock glass backdrop on Home Screen")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .tint(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            }

            if applyPhase.isRunning {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(applyPhase.statusText)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        if let start = applyStartedAt {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text("Working… \(max(0, Int(context.date.timeIntervalSince(start))))s")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if applyPhase == .failed {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(applyPhase.statusText)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Spacer()
                    }
                    HStack(spacing: 10) {
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                onShowLogs()
                            }
                        } label: {
                            Text("View Log")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        Button {
                            dismiss()
                        } label: {
                            Text("Close")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.white, in: Capsule())
                                .foregroundStyle(.black)
                        }
                    }
                }
            } else if applyPhase == .done {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Wallpaper applied")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if isOptimizing {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Optimizing video for iPhone…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Text("HEVC \(selectedFrameRate > 0 ? "\(selectedFrameRate) fps" : "optimized") · smaller transfer · smoother playback")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let progress = activeDownloadProgress {
                VStack(spacing: 10) {
                    ProgressView(value: progress)
                        .tint(.white)
                    HStack {
                        Text("Downloading… \(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                        Spacer()
                        Button("Cancel") {
                            if case .remote(let f) = target {
                                downloader.cancel(f.id)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let local = effectiveLocal {
                HStack(spacing: 10) {
                    Button {
                        applyLocalWallpaper(local)
                    } label: {
                        Text("Set Wallpaper")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(Color.white, in: Capsule())
                            .foregroundStyle(.black)
                    }

                    if local.isDeletable {
                        Button {
                            library.delete(local)
                            dismiss()
                        } label: {
                            Image(systemName: "trash")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 50, height: 50)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .accessibilityLabel("Delete Video")
                    }
                }
            } else if case .remote(let remoteItem) = target {
                HStack(spacing: 10) {
                    Button {
                        downloadAndApply(remoteItem, autoApply: true)
                    } label: {
                        Text("Download & Set")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(Color.white, in: Capsule())
                            .foregroundStyle(.black)
                    }

                    Button {
                        downloadAndApply(remoteItem, autoApply: false)
                    } label: {
                        Image(systemName: "arrow.down.to.line")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 50, height: 50)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Save to Library")
                }
            }
        }
    }

    private func downloadAndApply(_ item: FrameWallpaper, autoApply: Bool) {
        Task {
            do {
                let tmpURL = try await downloader.download(item: item)
                let saved = try await library.saveFromCatalogue(item, downloadedTempURL: tmpURL)
                savedLocal = saved
                if autoApply {
                    applyLocalWallpaper(saved)
                } else {
                    prepareVideoOptions()
                }
            } catch let urlError as URLError where urlError.code == .cancelled {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func frameRateKey(for local: LocalWallpaper) -> String {
        "drift_fps_v2_\(local.url.lastPathComponent)"
    }

    private func prepareVideoOptions() {
        guard applyPhase == .idle, let local = effectiveLocal else { return }
        Task { @MainActor in
            guard let info = await VideoOptimizer.sourceInfo(for: local.url) else { return }
            let options = info.availableFrameRates
            availableFrameRates = options
            sourceFrameRate = info.frameRate
            sourceRequiresHEVC = info.requiresHEVCOptimization
            let key = frameRateKey(for: local)
            let stored = UserDefaults.standard.integer(forKey: key)
            let hasCachedOpt = FileManager.default.fileExists(atPath: local.optimizedURL.path)
            let target: Int
            if stored > 0 && (options.isEmpty || options.contains(stored)),
               (stored < info.defaultFrameRate || info.requiresHEVCOptimization),
               hasCachedOpt {
                target = stored
            } else {
                target = info.defaultFrameRate
                if !info.requiresHEVCOptimization {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            selectedFrameRate = target
            let needsOpt = VideoOptimizer.needsTranscode(info, targetFPS: target)
            let cachedMatches = hasCachedOpt && stored == target
            if needsOpt && !cachedMatches {
                UserDefaults.standard.set(target, forKey: key)
                await runOptimization(local: local, fps: target, forceReencode: hasCachedOpt)
            }
        }
    }

    private func changeFrameRate(_ fps: Int) {
        guard fps != selectedFrameRate, !isOptimizing, applyPhase == .idle,
              let local = effectiveLocal else { return }
        selectedFrameRate = fps
        let key = frameRateKey(for: local)
        let keepSource = !sourceRequiresHEVC && Double(fps) >= sourceFrameRate - 0.5
        if keepSource {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: local.optimizedURL)
            library.reload()
            if let refreshed = library.wallpapers.first(where: { $0.id == local.id }) {
                savedLocal = refreshed
            }
            return
        }
        UserDefaults.standard.set(fps, forKey: key)
        Task { @MainActor in
            await runOptimization(local: local, fps: fps, forceReencode: true)
        }
    }

    @MainActor
    private func runOptimization(local: LocalWallpaper, fps: Int, forceReencode: Bool) async {
        isOptimizing = true
        defer { isOptimizing = false }
        do {
            _ = try await VideoOptimizer.shared.optimizedURLIfNeeded(
                for: local.url,
                fps: fps,
                forceReencode: forceReencode
            )
            library.reload()
            if let refreshed = library.wallpapers.first(where: { $0.id == local.id }) {
                savedLocal = refreshed
            }
        } catch {
            // Keep the original video if optimization fails.
            try? FileManager.default.removeItem(at: local.optimizedURL)
            errorMessage = "Video optimization failed; using original: \(error.localizedDescription)"
        }
    }

    private func applyLocalWallpaper(_ wallpaper: LocalWallpaper) {
        guard !applyPhase.isRunning else { return }

        // Release cached thumbnails and catalogue memory before the KASLR memory squeeze.
        FrameCatalogueService.shared.clearMemoryCaches()

        applyStartedAt = Date()
        ApplyHaptics.start()
        applyPhase = .kaslr
        UIApplication.shared.isIdleTimerDisabled = true

        BackdropApplier.apply(
            wallpaper: wallpaper,
            includeWidgets: !WidgetStore.shared.enabledWidgets.isEmpty,
            hideDockPill: hideDockPill,
            widgetsAboveIcons: widgetsAboveIcons,
            miniDock2x2: miniDock2x2
        ) { newPhase in
            DispatchQueue.main.async {
                guard let mapped = ApplyPhase(rawValue: Int(newPhase.rawValue)) else { return }
                if mapped != applyPhase {
                    if mapped.isRunning { ApplyHaptics.step() }
                    applyPhase = mapped
                }
                if mapped == .failed {
                    ApplyHaptics.error()
                    UIApplication.shared.isIdleTimerDisabled = false
                } else if mapped == .done {
                    ApplyHaptics.success()
                    library.activeWallpaperID = wallpaper.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        UIApplication.shared.perform(NSSelectorFromString("suspend"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            exit(0)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Diagnostic Log Sheet

private struct LogViewerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var logText = ""

    private var logFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Demo.log")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(logText.isEmpty ? "No Demo.log entries yet." : logText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(14)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Demo.log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !logText.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        ShareLink(item: logFileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .onAppear {
                if let text = try? String(contentsOf: logFileURL, encoding: .utf8) {
                    logText = text.split(separator: "\n").suffix(120).joined(separator: "\n")
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
