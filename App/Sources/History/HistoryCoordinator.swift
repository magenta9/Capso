// App/Sources/History/HistoryCoordinator.swift
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Observation
import PDFKit
import CaptureKit
import EditorKit
import ExportKit
import HistoryKit
import struct RecordingKit.AgentRecordingSource
import ShareKit
import SharedKit

/// A history entry is assembled across thumbnail and duration awaits. Validate the
/// directory and each completed file before publishing, and roll back only our files.
struct RecordingHistoryFiles {
    private let directory: URL
    private let device: dev_t
    private let inode: ino_t
    private var files: [DeliveryFileSnapshot] = []

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw RecordingDeliveryError.missing
        }
        self.directory = directory
        device = info.st_dev
        inode = info.st_ino
    }

    private var ownsDirectory: Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_dev == device && info.st_ino == inode
    }

    func validate() throws {
        guard ownsDirectory, files.allSatisfy({ $0.currentURL != nil }) else { throw RecordingDeliveryError.missing }
    }

    @discardableResult
    mutating func copy(_ file: DeliveryFileSnapshot, named name: String) throws -> DeliveryFileSnapshot {
        try validate()
        let saved = try file.copy(to: directory.appendingPathComponent(name))
        files.append(saved)
        return saved
    }

    mutating func write(_ name: String, using body: (URL) throws -> Void) throws {
        try validate()
        let url = directory.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        try body(url)
        guard let file = DeliveryFileSnapshot(url) else { throw RecordingDeliveryError.missing }
        files.append(file)
    }

    func discard() {
        guard ownsDirectory else { return }
        for file in files { file.removeIfCurrent() }
        rmdir(directory.path)
    }
}

@MainActor
@Observable
final class HistoryCoordinator {
    struct PDFImportProgress: Equatable {
        let fileName: String
        let completedPages: Int
        let totalPages: Int

        var fraction: Double {
            guard totalPages > 0 else { return 0 }
            return Double(completedPages) / Double(totalPages)
        }
    }

    private enum HistorySaveError: Error {
        case pngEncodingFailed
    }

    let settings: AppSettings
    private var store: HistoryStore?
    private let openStore: () throws -> HistoryStore
    @ObservationIgnored private var timeline: [HistoryEntry] = []
    private(set) var allEntries: [HistoryEntry] = []
    private(set) var filtered = HistoryFiltering.Result()
    var entries: [HistoryEntry] { filtered.entries }
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    private(set) var searchText = ""
    var filterState = HistoryFilterState() {
        didSet {
            guard oldValue != filterState else { return }
            if oldValue.search != filterState.search {
                searchTask?.cancel()
                searchText = filterState.search
            }
            applyFilters()
        }
    }
    private let now: () -> Date
    private let currentCalendar: () -> Calendar
    private var agentAccessEnabled: Bool
    private(set) var referenceDate: Date
    private(set) var calendar: Calendar
    var selection = HistorySelection() {
        didSet {
            if oldValue.currentID != selection.currentID { notice = nil }
        }
    }
    private(set) var loadFailed = false
    var showSearch = false
    var showFilters = false
    private(set) var pendingFocus: UUID?
    var isSavingFocusedCapture: Bool { pendingFocus.map(pendingCloudURLs.contains) ?? false }
    var notice: String?
    @ObservationIgnored private var releaseSourceCard: (() -> Void)?
    @ObservationIgnored var onReopenScreenshot: ((CaptureResult, UUID, Int) -> Void)?
    @ObservationIgnored var onImageReplaced: ((UUID) -> Void)?
    @ObservationIgnored weak var browserWindow: NSWindow?
    var captureExclusions: [NSWindow] { historyWindow?.captureExclusions ?? [] }
    private(set) var collections: [HistoryCollectionSummary] = []
    private(set) var activeCollectionID: UUID? {
        didSet {
            if oldValue != activeCollectionID { historyWindow?.resize(forCollection: activeCollectionID != nil) }
        }
    }
    private(set) var activeCollectionEntries: [HistoryEntry] = []
    private(set) var pdfImportProgress: PDFImportProgress?
    private(set) var pdfImportError: String?
    private(set) var totalSize: Int64 = 0
    private(set) var currentFilter: HistoryFilter = .all
    /// Cloud sharing coordinator — set by AppDelegate after creation.
    /// Non-nil only when cloud sharing is configured.
    var shareCoordinator: ShareCoordinator?
    /// Test seam. Production presents the panel on a later run-loop turn;
    /// tests record the request instead of calling `runModal`.
    @ObservationIgnored
    var savePanelPresentation = SavePanelPresentation.live
    let recordingExports = HistoryRecordingExports()
    // Uploads outlive the visible cards.
    let uploads = UploadRegistry()
    /// A nil ID revokes every recording when history is cleared.
    @ObservationIgnored var onRecordingRevoked: ((UUID?, Bool) -> Void)?
    /// Opens a recording from history in the video editor.
    var onEditRecording: ((HistoryRecordingSource) -> Void)?

    private var historyWindow: HistoryWindow?
    private var annotationWindow: AnnotationEditorWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    private let networkPolicy: NetworkPolicy
    private var dragFiles: [UUID: SavedScreenshotFile] = [:]
    private var dragPreparationTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingCloudURLs = PendingHistoryCloudURLTracker()
    @ObservationIgnored private var pdfImport: (id: UUID, task: Task<Void, Never>?)?
    @ObservationIgnored var pdfPageRenderer: @Sendable (PDFPage) -> CGImage? = {
        HistoryCoordinator.renderPDFPage($0)
    }
    /// Readers wait for queued writes, but only a committed image supersedes a card or its link.
    private struct ImageVersion {
        var committed = 0
        var pending = 0
    }
    private var imageVersions: [UUID: ImageVersion] = [:]
    /// Quick Access can open while the background encoder is still running.
    private struct PendingCapture {
        var edit: HistoryEdit?
    }
    @ObservationIgnored private var pendingCaptures: [UUID: PendingCapture] = [:]
    /// Inserts with agent access, edits and replacements commit in request order.
    private var imageReplacement: Task<Bool, Never>?
    @ObservationIgnored private var replacingSource: HistoryEntry?

    init(
        settings: AppSettings, store: HistoryStore? = nil, networkPolicy: NetworkPolicy = .process,
        openStore: @escaping () throws -> HistoryStore = { try HistoryStore() },
        now: @escaping () -> Date = { Date() }, calendar: @escaping () -> Calendar = { .current }
    ) {
        self.now = now
        self.currentCalendar = calendar
        self.agentAccessEnabled = settings.aiAgentsEnabled
        self.referenceDate = now()
        self.calendar = calendar()
        self.settings = settings
        self.networkPolicy = networkPolicy
        self.openStore = openStore
        self.store = store ?? (try? openStore())
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange,
                     NSLocale.currentLocaleDidChangeNotification, .NSSystemClockDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: name, object: nil)
        }
    }

    var activeCollection: HistoryCollectionSummary? {
        guard let activeCollectionID else { return nil }
        return collections.first { $0.id == activeCollectionID }
    }

    // MARK: - Window

    func prepareToShowHistory(focusing id: UUID? = nil) {
        guard id != nil || browserWindow?.isVisible != true else { return }
        pendingFocus = nil
        showSearch = false
        showFilters = false
        notice = nil
        closeCollection()
        clearFilters()
        currentFilter = .all
        pendingFocus = id
        loadEntries()
        if id == nil { selection.select(at: 0) }
    }

    func showWindow(focusing id: UUID? = nil, on screen: NSScreen? = nil, releaseCard: (() -> Void)? = nil) {
        if id != nil {
            releaseSourceCard?()
            releaseSourceCard = releaseCard
        }
        prepareToShowHistory(focusing: id)
        if historyWindow == nil { historyWindow = HistoryWindow(coordinator: self) }
        historyWindow?.show(on: screen)
    }

    func toggleWindow() {
        if browserWindow?.isVisible == true {
            browserWindow?.close()
        } else {
            showWindow()
        }
    }

    func windowDidClose() {
        releaseSourceCard?()
        releaseSourceCard = nil
        pendingFocus = nil
        notice = nil
        closeCollection()
        browserWindow = nil
        historyWindow = nil
    }

    private func resolvePendingFocus() {
        // Keep unrelated rows out of reach until the requested capture arrives or the user browses away.
        guard let id = pendingFocus, selection.ids.contains(id) else { return }
        pendingFocus = nil
        selection.focus(id)
    }

    var currentEntry: HistoryEntry? {
        pendingFocus == nil && entries.indices.contains(selection.index) ? entries[selection.index] : nil
    }

    var currentCollection: HistoryCollectionSummary? {
        let index = selection.index - entries.count
        guard pendingFocus == nil, showsCollectionsSection, collections.indices.contains(index) else { return nil }
        return collections[index]
    }

    func entry(id: UUID) -> HistoryEntry? { timeline.first { $0.id == id } }

    func imageRevision(for id: UUID) -> Int { imageVersions[id]?.committed ?? 0 }

    func isCurrentImage(_ id: UUID, revision: Int) -> Bool {
        !isReplacingImage(id) && imageRevision(for: id) == revision
    }

    private func isReplacingImage(_ id: UUID) -> Bool { (imageVersions[id]?.pending ?? 0) > 0 }

    private func waitForImageWrites(_ id: UUID) async {
        while isReplacingImage(id), let pending = imageReplacement { _ = await pending.value }
    }

    @discardableResult
    func reopenScreenshot(_ requested: HistoryEntry) async -> Bool {
        guard !requested.isRecording, requested.captureMode != .pdfPage, let onReopenScreenshot,
              currentEntry?.id == requested.id else { return false }
        let window = browserWindow
        // A replacement writes the image and its metadata together before refreshing the timeline.
        await waitForImageWrites(requested.id)
        guard !Task.isCancelled, browserWindow === window, activeCollectionID == nil,
              let entry = currentEntry, entry.id == requested.id else { return false }
        let revision = imageRevision(for: entry.id)
        guard let url = fullImageURL(for: entry) else {
            notice = String(localized: "The original file is missing or unreadable.")
            return false
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.loadCGImage(from: url).map { ($0, ImagePixelScale.ofImageFile(at: url)) }
        }.value
        guard !Task.isCancelled, browserWindow === window, activeCollectionID == nil,
              currentEntry?.id == entry.id, isCurrentImage(entry.id, revision: revision),
              currentEntry?.sourceRevision == entry.sourceRevision else { return false }
        guard let (image, scale) = decoded else {
            notice = String(localized: "The original file is missing or unreadable.")
            return false
        }
        let mode: CaptureMode = switch entry.captureMode {
        case .fullscreen: .fullscreen
        case .window: .window
        default: entry.longCaptureSource == .scrolling ? .scrolling : .area
        }
        let result = CaptureResult(
            image: image, mode: mode,
            captureRect: CGRect(x: 0, y: 0, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale),
            windowName: entry.sourceWindowTitle, appName: entry.sourceAppName,
            appBundleIdentifier: entry.sourceAppBundleID, timestamp: entry.createdAt,
            displayID: window?.screen?.displayID ?? CGMainDisplayID(), pixelScale: scale,
            longCaptureSource: entry.longCaptureSource
        )
        browserWindow?.close()
        onReopenScreenshot(result, entry.id, revision)
        return true
    }

#if DEBUG
    var isWindowVisibleForTesting: Bool {
        historyWindow?.isVisibleForTesting == true
    }
#endif

    // MARK: - Data Loading

    func loadEntries() {
        if store == nil { store = try? openStore() }
        guard let store else { loadFailed = true; return }
        persistHeldCloudURLs(using: store)
        do {
            let captures = try store.fetchAll()
            let summaries = try store.fetchCollectionSummaries()
            timeline = captures
            collections = summaries
            loadFailed = false
            refreshCategory()
            if let activeCollectionID {
                if collections.contains(where: { $0.id == activeCollectionID }) {
                    activeCollectionEntries = try store.fetchCollectionEntries(collectionID: activeCollectionID)
                } else {
                    self.activeCollectionID = nil
                    activeCollectionEntries = []
                }
            } else {
                activeCollectionEntries = []
            }
            totalSize = try store.totalFileSize()
        } catch {
            loadFailed = true
            print("Failed to load history: \(error)")
        }
    }

    func updateSearch(_ text: String) {
        searchTask?.cancel()
        searchText = text
        guard !text.isEmpty else {
            filterState.search = ""
            return
        }
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.filterState.search = text
        }
    }

    func clearFilters() {
        searchTask?.cancel()
        searchText = ""
        filterState = HistoryFilterState()
    }

    /// Escape clears the query before leaving the field.
    func escapeSearch() -> Bool {
        guard !searchText.isEmpty else { return true }
        updateSearch("")
        return false
    }

    func setFilter(_ filter: HistoryFilter) {
        currentFilter = filter
        pendingFocus = nil
        refreshCategory()
    }

    private func refreshCategory() {
        allEntries = currentFilter == .all ? timeline : timeline.filter(currentFilter.includes)
        if currentFilter == .recordings, filterState != filterState.forRecordings {
            filterState = filterState.forRecordings
        } else {
            applyFilters()
        }
    }

    @objc private nonisolated func clockChanged() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { applyFilters() }
        } else {
            Task { @MainActor in self.applyFilters() }
        }
    }

    private func applyFilters() {
        refreshAgentAccess()
        referenceDate = now()
        calendar = currentCalendar()
        filtered = HistoryFiltering.apply(
            timeline, state: filterState, calendar: calendar, now: referenceDate,
            category: currentFilter, collectionCount: collections.count
        )
        selection.reload(captures: entries.map(\.id), collections: showsCollectionsSection ? collections.map(\.id) : [])
        resolvePendingFocus()
    }

    var filtersEnabled: Bool { pendingFocus == nil && currentFilter != .collections }

    var showsCollectionsSection: Bool {
        currentFilter == .collections || (currentFilter == .all && !filterState.isActive && !collections.isEmpty)
    }

    var showsNoMatches: Bool {
        currentFilter != .collections && filterState.isActive && entries.isEmpty
            && (!timeline.isEmpty || !collections.isEmpty)
    }

    func refreshAgentAccess() {
        if settings.aiAgentsEnabled != agentAccessEnabled {
            agentAccessEnabled = settings.aiAgentsEnabled
        }
    }

    var showsAnnotationFilters: Bool {
        agentAccessEnabled || filtered.hasAnnotationHistory
    }

    var showsAnnotationNote: Bool {
        currentFilter != .collections && filterState.requiresAnnotationHistory
    }

    func visibleSelection(_ ids: Set<UUID>) -> [HistoryEntry] {
        entries.filter { ids.contains($0.id) }
    }

    /// Returns all regular screenshots in history (used by the "Add Screenshots to Deck" picker).
    func availableScreenshots() -> [HistoryEntry] {
        guard let store else { return [] }
        return (try? store.fetchAll(filter: .screenshots)) ?? []
    }

    // MARK: - PDF Collections

    func openCollection(_ id: UUID) {
        pendingFocus = nil
        if !showsCollectionsSection {
            clearFilters()
            setFilter(.collections)
        }
        selection.focus(id)
        activeCollectionID = id
        loadEntries()
    }

    func closeCollection() {
        if let activeCollectionID { selection.focus(activeCollectionID) }
        activeCollectionID = nil
        activeCollectionEntries = []
    }

    func dismissPDFImportError() {
        pdfImportError = nil
    }

    func renameCollection(_ id: UUID, to title: String) {
        guard let store else { return }
        do {
            try store.renameCollection(id: id, title: title)
            loadEntries()
        } catch {
            print("Failed to rename collection: \(error)")
        }
    }

    func deleteCollection(_ id: UUID) {
        guard let store else { return }
        do {
            let orphanedPages = try store.deleteCollection(id: id)
            removeEntryDirectories(for: orphanedPages, in: store)
            if activeCollectionID == id {
                activeCollectionID = nil
                activeCollectionEntries = []
            }
            loadEntries()
        } catch {
            print("Failed to delete collection: \(error)")
        }
    }

    func addEntries(_ entries: [HistoryEntry], toCollection collectionID: UUID, insertAt index: Int? = nil) {
        guard let store else { return }
        let screenshotIDs = entries.filter { isScreenshot($0) }.map(\.id)
        guard !screenshotIDs.isEmpty else { return }
        do {
            try store.addEntries(screenshotIDs, toCollection: collectionID, insertAt: index)
            loadEntries()
        } catch {
            print("Failed to add entries to collection: \(error)")
        }
    }

    func reorderCollection(_ collectionID: UUID, orderedEntryIDs: [UUID]) {
        guard let store else { return }
        do {
            try store.reorderCollection(collectionID: collectionID, orderedEntryIDs: orderedEntryIDs)
            loadEntries()
        } catch {
            print("Failed to reorder collection: \(error)")
        }
    }

    func moveEntry(
        _ entryID: UUID,
        before targetEntryID: UUID,
        inCollection collectionID: UUID
    ) {
        guard entryID != targetEntryID else { return }
        var ids = (try? store?.fetchCollectionEntries(collectionID: collectionID).map(\.id)) ?? []
        guard let sourceIndex = ids.firstIndex(of: entryID),
              let targetIndex = ids.firstIndex(of: targetEntryID) else { return }
        ids.remove(at: sourceIndex)
        ids.insert(entryID, at: targetIndex)
        reorderCollection(collectionID, orderedEntryIDs: ids)
    }

    func moveEntry(
        _ entryID: UUID,
        by offset: Int,
        inCollection collectionID: UUID
    ) {
        var ids = (try? store?.fetchCollectionEntries(collectionID: collectionID).map(\.id)) ?? []
        guard let sourceIndex = ids.firstIndex(of: entryID) else { return }
        let targetIndex = max(0, min(ids.count - 1, sourceIndex + offset))
        guard targetIndex != sourceIndex else { return }
        ids.remove(at: sourceIndex)
        ids.insert(entryID, at: targetIndex)
        reorderCollection(collectionID, orderedEntryIDs: ids)
    }

    func removeEntries(_ entries: [HistoryEntry], fromCollection collectionID: UUID) {
        guard let store, !entries.isEmpty else { return }
        do {
            let orphanedPages = try store.removeEntries(entries.map(\.id), fromCollection: collectionID)
            removeEntryDirectories(for: orphanedPages, in: store)
            loadEntries()
        } catch {
            print("Failed to remove entries from collection: \(error)")
        }
    }

    @discardableResult
    func pasteImageIntoCollection(_ collectionID: UUID, insertAt index: Int? = nil) -> Bool {
        guard let cgImage = ClipboardImageReader.image(from: .general) else { return false }
        Task {
            await addImage(cgImage, displayName: String(localized: "Pasted Image"), toCollection: collectionID, insertAt: index)
        }
        return true
    }

    private func addImage(
        _ image: CGImage, displayName: String, toCollection collectionID: UUID, insertAt index: Int?
    ) async -> Bool {
        guard let store else { return false }
        let generation = store.insertGeneration
        let entry = await Task.detached(priority: .userInitiated) {
            Self.stagePage(image, title: displayName, in: store.entriesDirectory)
        }.value
        guard let entry else { return false }
        do {
            guard !Task.isCancelled, store.insertGeneration == generation else { throw CancellationError() }
            try store.insertEntryAndAddToCollection(entry, collectionID: collectionID, insertAt: index)
            loadEntries()
            return true
        } catch {
            removeEntryDirectories(for: [entry], in: store)
            return false
        }
    }

    private nonisolated static func stagePage(
        _ image: CGImage, title: String, page: Int? = nil, in directory: URL
    ) -> HistoryEntry? {
        guard let png = ImageUtilities.pngData(from: image) else { return nil }
        let id = UUID()
        let folder = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let fullImageName = "capture.png"
        let thumbName = "thumbnail.jpg"
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            return nil
        }
        do {
            try png.write(to: folder.appendingPathComponent(fullImageName), options: .atomic)
            if let thumbnail = ThumbnailGenerator.generateThumbnail(from: image) {
                try thumbnail.write(to: folder.appendingPathComponent(thumbName), options: .atomic)
            }
            return HistoryEntry(
                id: id, captureMode: .pdfPage, imageWidth: image.width, imageHeight: image.height,
                sourceAppName: title, sourceWindowTitle: page.map { String(localized: "Page \($0)") },
                thumbnailFileName: thumbName, fullImageFileName: fullImageName, fileSize: Int64(png.count)
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    func importPDFWithPanel(intoCollectionID: UUID? = nil, insertAt index: Int? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = String(localized: "Import PDF")
        panel.prompt = String(localized: "Import")
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importCollectionFiles(urls, openHistoryWindow: false, intoCollectionID: intoCollectionID, insertAt: index)
        }
    }

    func importDroppedFiles(
        _ providers: [NSItemProvider], intoCollectionID: UUID? = nil, insertAt index: Int? = nil
    ) -> Task<Void, Never>? {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return nil }
        let generation = store?.insertGeneration
        return Task {
            var urls: [URL] = []
            for provider in matching {
                guard !Task.isCancelled, store?.insertGeneration == generation else { return }
                if let url = await Self.loadFileURL(from: provider) { urls.append(url) }
            }
            guard !Task.isCancelled, store?.insertGeneration == generation else { return }
            await importCollectionFiles(urls, intoCollectionID: intoCollectionID, insertAt: index)?.value
        }
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @discardableResult
    func importCollectionFiles(
        _ urls: [URL],
        openHistoryWindow: Bool = false,
        intoCollectionID: UUID? = nil,
        insertAt index: Int? = nil
    ) -> Task<Void, Never>? {
        let files = urls.compactMap { url -> (url: URL, isPDF: Bool)? in
            guard url.isFileURL else { return nil }
            let isPDF = url.pathExtension.lowercased() == "pdf"
            guard isPDF || (intoCollectionID != nil && ImageFileReader.isSupported(url)) else { return nil }
            return (url, isPDF)
        }
        guard !files.isEmpty else { return nil }
        if openHistoryWindow { showWindow() }

        // A drop containing only images must not cancel an unrelated PDF import.
        let id = files.contains(where: \.isPDF) ? beginPDFImport() : nil
        if pdfImport == nil { pdfImportError = nil }
        let generation = store?.insertGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if let id { self.finishPDFImport(id) } }
            var currentIndex = index
            var lastCreatedCollectionID: UUID?
            for (url, isPDF) in files {
                guard !Task.isCancelled, self.store?.insertGeneration == generation else { return }
                if isPDF, let id {
                    guard self.pdfImport?.id == id else { return }
                    if let result = await self.importPDFPages(
                        from: url, intoCollectionID: intoCollectionID, insertAt: currentIndex, importID: id
                    ) {
                        lastCreatedCollectionID = result.collectionID
                        currentIndex = currentIndex.map { $0 + result.inserted }
                    }
                } else if let intoCollectionID {
                    let title = url.deletingPathExtension().lastPathComponent
                    if let image = ImageFileReader.image(at: url),
                       await self.addImage(image, displayName: title, toCollection: intoCollectionID, insertAt: currentIndex) {
                        currentIndex = currentIndex.map { $0 + 1 }
                    } else if !Task.isCancelled, self.store?.insertGeneration == generation {
                        self.reportImportError(String(localized: "Could not import image \"\(url.lastPathComponent)\"."))
                    }
                }
            }
            if let lastCreatedCollectionID, intoCollectionID == nil, !Task.isCancelled, self.pdfImport?.id == id {
                self.openCollection(lastCreatedCollectionID)
            }
        }
        if id != nil { pdfImport?.task = task }
        return task
    }

    private func beginPDFImport() -> UUID {
        cancelPDFImport()
        let id = UUID()
        pdfImport = (id, nil)
        pdfImportError = nil
        return id
    }

    func cancelPDFImport() {
        guard let pdfImport else { return }
        pdfImport.task?.cancel()
        finishPDFImport(pdfImport.id)
    }

    private func finishPDFImport(_ id: UUID) {
        guard pdfImport?.id == id else { return }
        pdfImport = nil
        pdfImportProgress = nil
    }

    private func reportImportError(_ message: String) {
        pdfImportError = [pdfImportError, message].compactMap { $0 }.joined(separator: "\n")
    }

    /// Keeps readable pages and reports any missing pages in the history banner.
    @discardableResult
    func importPDF(
        from url: URL,
        intoCollectionID: UUID? = nil,
        insertAt index: Int? = nil,
        password: String? = nil
    ) async -> UUID? {
        let id = beginPDFImport()
        defer { finishPDFImport(id) }
        return await importPDFPages(
            from: url, intoCollectionID: intoCollectionID, insertAt: index, password: password, importID: id
        )?.collectionID
    }

    private func importPDFPages(
        from url: URL,
        intoCollectionID: UUID?,
        insertAt index: Int?,
        password: String? = nil,
        importID: UUID
    ) async -> (collectionID: UUID, inserted: Int)? {
        guard let store else {
            reportImportError(String(localized: "History is unavailable."))
            return nil
        }
        guard let document = PDFDocument(url: url) else {
            reportImportError(String(localized: "Could not open PDF file \"\(url.lastPathComponent)\"."))
            return nil
        }

        let resolvedPassword: String?
        if document.isLocked {
            if let password {
                resolvedPassword = password
            } else if let prompted = promptForPDFPassword(fileName: url.lastPathComponent) {
                resolvedPassword = prompted
            } else {
                return nil
            }
            guard !Task.isCancelled, pdfImport?.id == importID else { return nil }
            guard let resolvedPassword, document.unlock(withPassword: resolvedPassword) else {
                reportImportError(String(localized: "Incorrect password for \"\(url.lastPathComponent)\"."))
                return nil
            }
        } else {
            resolvedPassword = nil
        }

        let pageCount = document.pageCount
        guard pageCount > 0 else {
            reportImportError(String(localized: "PDF file \"\(url.lastPathComponent)\" has no pages."))
            return nil
        }

        let title = url.deletingPathExtension().lastPathComponent
        let collectionID = intoCollectionID ?? UUID()
        let fileName = url.lastPathComponent
        pdfImportProgress = PDFImportProgress(fileName: fileName, completedPages: 0, totalPages: pageCount)

        let entriesDirectory = store.entriesDirectory
        let renderPage = pdfPageRenderer
        var inserted = 0
        var failedPages: [Int] = []

        for pageIndex in 0..<pageCount {
            guard !Task.isCancelled, pdfImport?.id == importID else { return nil }
            let entry: HistoryEntry? = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    guard let doc = PDFDocument(url: url) else { return nil }
                    if doc.isLocked {
                        guard let resolvedPassword, doc.unlock(withPassword: resolvedPassword) else { return nil }
                    }
                    guard let page = doc.page(at: pageIndex), let image = renderPage(page) else { return nil }
                    return Self.stagePage(image, title: title, page: pageIndex + 1, in: entriesDirectory)
                }
            }.value

            // The detached renderer can finish after cancellation. Only the owning import may commit a page.
            guard !Task.isCancelled, pdfImport?.id == importID else {
                if let entry { removeEntryDirectories(for: [entry], in: store) }
                return nil
            }
            guard let entry else {
                failedPages.append(pageIndex + 1)
                continue
            }
            do {
                try store.insertEntryAndAddToCollection(
                    entry, collectionID: collectionID, insertAt: index.map { $0 + inserted },
                    newCollectionTitle: intoCollectionID == nil && inserted == 0 ? title : nil
                )
            } catch {
                removeEntryDirectories(for: [entry], in: store)
                failedPages.append(pageIndex + 1)
                continue
            }
            inserted += 1
            pdfImportProgress = PDFImportProgress(
                fileName: fileName,
                completedPages: inserted,
                totalPages: pageCount
            )
            if inserted == 1 || inserted % 5 == 0 {
                loadEntries()
            }
        }

        if !failedPages.isEmpty {
            let numbers = ListFormatter.localizedString(byJoining: failedPages.map(String.init))
            reportImportError(String(localized: "PDF import incomplete. Missing pages in \"\(fileName)\" (\(numbers))."))
        }

        loadEntries()
        return inserted > 0 ? (collectionID, inserted) : nil
    }

    /// Renders a PDF page onto an opaque white sRGB bitmap suitable for annotation.
    nonisolated static func renderPDFPage(
        _ page: PDFPage,
        scale: CGFloat = 2.0,
        maxDimension: CGFloat = 2400
    ) -> CGImage? {
        let cropBounds = page.bounds(for: .cropBox)
        let rawBounds = cropBounds.isEmpty ? page.bounds(for: .mediaBox) : cropBounds
        guard rawBounds.width > 0, rawBounds.height > 0 else { return nil }

        let rotation = ((page.rotation % 360) + 360) % 360
        let rotatedSize = (rotation == 90 || rotation == 270)
            ? CGSize(width: rawBounds.height, height: rawBounds.width)
            : rawBounds.size

        let longest = max(rotatedSize.width, rotatedSize.height)
        let effectiveScale = min(scale, maxDimension / longest)
        let pixelWidth = max(1, Int((rotatedSize.width * effectiveScale).rounded()))
        let pixelHeight = max(1, Int((rotatedSize.height * effectiveScale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.interpolationQuality = .high
        ctx.scaleBy(
            x: CGFloat(pixelWidth) / rotatedSize.width,
            y: CGFloat(pixelHeight) / rotatedSize.height
        )
        let box: PDFDisplayBox = cropBounds.isEmpty ? .mediaBox : .cropBox
        let transform = page.transform(for: box)
        ctx.concatenate(transform)
        page.draw(with: box, to: ctx)
        return ctx.makeImage()
    }

    private func promptForPDFPassword(fileName: String) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Password Required")
        alert.informativeText = String(localized: "Enter the password to unlock \"\(fileName)\".")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Unlock"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    private func removeEntryDirectories(for entries: [HistoryEntry], in store: HistoryStore) {
        let fm = FileManager.default
        for entry in entries {
            uploads.cancel(entry.id)
            let entryDir = store.entriesDirectory.appendingPathComponent(entry.id.uuidString, isDirectory: true)
            try? fm.removeItem(at: entryDir)
            clearDragFileCache(for: entry)
        }
    }

    // MARK: - Cloud URL

    /// Persist the cloud-share URL for a history entry after a successful upload.
    /// Can be called from any context (e.g. QuickAccess upload callback).
    /// `imageRevision` is the revision that was uploaded; 0 is the image as captured.
    /// The link is dropped if the image was replaced since.
    @discardableResult
    func setCloudURL(id: UUID, url: String, imageRevision: Int = 0, version: String? = nil,
                     allowPendingInsert: Bool = true) -> Bool {
        guard let store, self.imageRevision(for: id) == imageRevision else { return false }
        // The database can commit a replacement before the main actor sees its result.
        // While the write is pending, accept the link only on the original row.
        let source = replacingSource?.id == id ? replacingSource : nil
        do {
            if try store.setCloudURL(id: id, url: url, version: version, matchingSourceOf: source) {
                pendingCloudURLs.completePersistence(id: id)
                // Refresh in-memory list so the History UI reflects the change.
                loadEntries()
                return true
            }
        } catch {
            print("Failed to persist cloud URL: \(error)")
        }
        // A fast upload can finish before the detached history insert.
        if source == nil && allowPendingInsert { pendingCloudURLs.hold(url: url, for: id, version: version) }
        return false
    }

    func uploadHandle(for id: UUID, revision: Int = 0) -> UploadRegistry.Handle {
        .init(uploads, id: id, revision: revision)
    }

    func recordingUploadHandle(for id: UUID, version: String) -> UploadRegistry.Handle {
        .init(uploads, id: id, recordingVersion: version)
    }

    func uploadActivity(for id: UUID) -> UploadActivity? {
        uploadHandle(for: id, revision: imageRevision(for: id)).activity ?? uploads.draftActivity(id)
    }

    func uploadActivity(for entry: HistoryEntry) -> UploadActivity? {
        guard entry.isRecording else { return uploadActivity(for: entry.id) }
        guard uploads[entry.id] != nil, let url = storedManifestURL(for: entry.id) else { return nil }
        let version = recordingExports.version(at: url)
        return recordingUploadHandle(for: entry.id, version: version).activity
    }

    // An automatic transfer does not own a render slot. A manual raw upload
    // does, so its replacement waits for it to release that slot.
    func replaceableRecordingTransfer(_ entry: HistoryEntry) -> UploadActivity? {
        guard entry.isRecording, recordingExports.phases[entry.id] == .uploading,
              let original = recordingUploadHandle(for: entry.id, version: "raw").activity,
              recordingState(entry) != .untouched else { return nil }
        return original
    }

    func startUpload(
        _ entry: HistoryEntry, deleteOld: Bool = false, onFailure: @escaping (Error) -> Void
    ) {
        let previous = replaceableRecordingTransfer(entry)
        guard recordingExports.phases[entry.id] == nil || previous != nil else { return }
        let snapshot: HistoryRecordingExport?
        do {
            // Flush pending edits before matching an in-flight request. Render
            // these same bytes even if another save lands before the task runs.
            snapshot = entry.isRecording ? try recordingSnapshot(entry, action: .upload) : nil
        } catch {
            // An unreadable edit must not leave its original uploading instead.
            if let original = recordingUploadHandle(for: entry.id, version: "raw").activity {
                original.cancel()
                onFailure(RecordingDeliveryError.originalStopped(error.localizedDescription))
            } else {
                onFailure(error)
            }
            return
        }
        let revision = imageRevision(for: entry.id)
        let handle = snapshot.map { recordingUploadHandle(for: entry.id, version: $0.version) }
            ?? uploadHandle(for: entry.id, revision: revision)
        handle.start { activity in
            do {
                _ = await previous?.task?.value
                try Task.checkCancellation()
                guard snapshot != nil || self.isCurrentImage(entry.id, revision: revision) else {
                    throw ShareError.unknown(ImageEditSession.conflictMessage)
                }
                return try await self.uploadEntry(
                    entry, deletePrevious: deleteOld, snapshot: snapshot, progress: activity.report
                )
            } catch {
                if CaptureCoordinator.uploadFailureMessage(error) != nil { onFailure(error) }
                throw error
            }
        }
    }

    func uploadEntry(
        _ entry: HistoryEntry, deletePrevious: Bool = false,
        snapshot: HistoryRecordingExport? = nil,
        progress: @escaping @MainActor (UploadProgress) -> Void = { _ in }
    ) async throws -> URL {
        guard let coord = shareCoordinator else { throw ShareError.notConfigured }
        if entry.isRecording {
            let recording = try snapshot ?? recordingSnapshot(entry, action: .upload)
            var previous = entry
            // The card may predate a just-finished automatic upload. Respect an
            // explicit choice to keep a link that was already shown.
            if recording.version != "raw", previous.cloudURL == nil,
               let saved = timeline.first(where: { $0.id == entry.id }), saved.cloudVersion == "raw" {
                previous = saved
            }
            return try await uploadHistoryRecording(
                previous, snapshot: recording, using: coord,
                deletePrevious: deletePrevious || previous.cloudURL != entry.cloudURL, progress: progress
            )
        }
        guard !isReplacingImage(entry.id) else { throw ShareError.unknown(ImageEditSession.conflictMessage) }
        guard let sourceURL = fullImageURL(for: entry) else {
            throw ShareError.unknown("Source file not found")
        }

        let imageRevision = imageRevision(for: entry.id)
        let prepared = try await prepareUpload(sourceURL: sourceURL, mode: entry.captureMode)
        defer { withExtendedLifetime(prepared) {} }
        try Task.checkCancellation()
        guard isCurrentImage(entry.id, revision: imageRevision) else {
            throw ShareError.unknown(ImageEditSession.conflictMessage)
        }

        var saved = false
        let link = try await coord.upload(file: prepared.url, contentType: prepared.contentType, progress: progress) { url in
            saved = self.setCloudURL(id: entry.id, url: url.absoluteString, imageRevision: imageRevision,
                                     allowPendingInsert: false)
            // A replaced image may still be shared, but a deleted one must be withdrawn.
            if !saved, (try? self.store?.containsEntry(entry.id)) != true {
                throw RecordingDeliveryError.cannotSaveLink
            }
        }
        if saved && deletePrevious, let warning = await deletePreviousFile(entry, replacingWith: link, using: coord) {
            recordingExports.notify(entry.id, warning)
        }
        return link
    }

    /// Upload a just-completed recording without waiting for its asynchronous
    /// history insert. The pending-entry bridge above persists the URL once the
    /// row exists, while history-disabled users still get the share link.
    func uploadRecording(url: URL, mode: HistoryCaptureMode, entryID: UUID,
                         profile: RecordingProfile? = nil,
                         progress: @escaping @MainActor (UploadProgress) -> Void = { _ in },
                         waitForCopy: @MainActor () async -> Void = {}) async throws -> URL {
        guard let coord = shareCoordinator else {
            throw ShareError.notConfigured
        }

        let prepared = try await prepareUpload(sourceURL: url, mode: mode, profile: profile)
        defer { withExtendedLifetime(prepared) {} }

        // Prepare both files in parallel, but let the automatic file copy
        // finish before the transfer can put its link on the clipboard.
        await waitForCopy()
        return try await coord.upload(file: prepared.url, contentType: prepared.contentType, progress: progress) { url in
            self.setCloudURL(id: entryID, url: url.absoluteString, version: "raw")
        }
    }

    func deletePreviousFile(_ entry: HistoryEntry, replacingWith link: URL, using sharing: ShareCoordinator) async -> String? {
        guard let old = entry.cloudURL.flatMap(URL.init(string:)), old != link else { return nil }
        do {
            guard let key = cloudKey(for: entry, using: sharing) else {
                throw ShareError.notConfigured
            }
            try await sharing.destination.delete(key: key)
            return nil
        } catch {
            return String(localized: "Couldn’t delete the previous cloud file.")
        }
    }

    private struct PreparedUpload {
        let url: URL
        let contentType: String
        let staging: UploadStaging
    }

    private func prepareUpload(sourceURL: URL, mode: HistoryCaptureMode, profile: RecordingProfile? = nil) async throws -> PreparedUpload {
        let staging = try UploadStaging()
        let format: ExportFormat
        let fileExtension: String
        let contentType: String

        switch mode {
        case .recording:
            format = .mp4
            fileExtension = "mp4"
            contentType = "video/mp4"
        case .gif:
            format = .gif
            fileExtension = "gif"
            contentType = "image/gif"
        case .area, .fullscreen, .window, .pdfPage:
            // Map the selected file before yielding. An atomic history replacement
            // can then run while the copy or another queued transfer is in progress.
            let data = try Data(contentsOf: sourceURL, options: .alwaysMapped)
            let file = staging.directory.appendingPathComponent(sourceURL.lastPathComponent)
            try await Task.detached(priority: .userInitiated) { try data.write(to: file) }.value
            let type = UTType(filenameExtension: sourceURL.pathExtension.lowercased())
            return PreparedUpload(
                url: file,
                contentType: type?.preferredMIMEType ?? "image/png",
                staging: staging
            )
        }

        let quality = profile?.exportQuality ?? settings.exportQuality
        let codec = settings.videoExportCodec
        let temporaryURL = staging.directory.appending(path: "export." + fileExtension)
        let export = Task.detached(priority: .userInitiated) {
            if sourceURL.pathExtension.lowercased() == fileExtension {
                try FileManager.default.copyItem(at: sourceURL, to: temporaryURL)
            } else {
                try await Self.exportVideo(
                    from: sourceURL, to: temporaryURL, format: format, exportQuality: quality,
                    codec: codec, gifFrameRate: profile?.gifFrameRate
                )
            }
        }
        try await withTaskCancellationHandler {
            try await export.value
        } onCancel: { export.cancel() }
        return PreparedUpload(url: temporaryURL, contentType: contentType, staging: staging)
    }

    // MARK: - Save Capture to History

    /// A history editor and the original long capture editor may both be open.
    /// Each can replace only the pixels it opened or last committed itself.
    @MainActor
    final class ImageEditSession {
        let id: UUID
        private weak var history: HistoryCoordinator?
        private var hasStoredSource: Bool
        private var sourceRevision: UUID?
        private(set) var write: Task<Bool, Never>?

        init(history: HistoryCoordinator, entry: HistoryEntry? = nil) {
            self.history = history
            id = entry?.id ?? UUID()
            hasStoredSource = entry != nil
            sourceRevision = entry?.sourceRevision
        }

        static var conflictMessage: String {
            String(localized: "This capture was changed or deleted. Use Save As to keep your edits.")
        }

        fileprivate var isCurrent: Bool {
            if !hasStoredSource { return true }
            guard let row = try? history?.store?.fetchEntry(id: id) else { return false }
            return row.sourceRevision == sourceRevision
        }

        fileprivate func didReplaceSource() {
            sourceRevision = try? history?.store?.fetchEntry(id: id)?.sourceRevision
        }

        func uploadValidation() async -> @MainActor () throws -> Int {
            let previous = write
            if let previous { _ = await previous.value }
            await history?.waitForImageWrites(id)
            let revision = history?.imageRevision(for: id)
            return { [self] in
                guard let history, let revision, previous == write, history.isCurrentImage(id, revision: revision), isCurrent
                else { throw ShareError.unknown(Self.conflictMessage) }
                return revision
            }
        }

        func usesLocalHistory(snapshot: AnnotationSnapshot?) -> Bool {
            write != nil || history?.recordsAnnotations != true || snapshot == nil
        }

        /// Dragging out leaves the editor open. Queue further exports behind the initial insert.
        func saveLongCapture(_ result: CaptureResult, cloudURL: URL? = nil) {
            guard let history, history.settings.historyEnabled else { return }
            let previous = write
            write = Task {
                _ = await previous?.value
                guard history.settings.historyEnabled else { return false }
                // Retry a failed first insert, never a row the user subsequently deleted.
                if !hasStoredSource {
                    guard let insert = history.enqueueCapture(result: result, entryID: id, eligible: false) else {
                        return false
                    }
                    if let cloudURL { history.setCloudURL(id: id, url: cloudURL.absoluteString) }
                    hasStoredSource = await insert.value
                    return hasStoredSource
                }
                guard let row = history.entry(id: id),
                      row.sourceRevision == sourceRevision else { return false }
                return await history.replaceImage(
                    for: row, with: result.image, pixelScale: result.pixelScale, cloudURL: cloudURL?.absoluteString,
                    session: self
                ).value
            }
        }
    }

    /// Save a capture result to history.
    /// - Parameter entryID: A pre-generated UUID so the caller can reference
    ///   this entry before the async save completes (e.g. to wire the cloud URL).
    /// - Returns: The UUID used for the new entry.
    @discardableResult
    func saveCapture(
        result: CaptureResult, entryID: UUID = UUID(),
        snapshot: AnnotationSnapshot? = nil, eligible: Bool = true, parent: HistoryEdit? = nil,
        sequence: HistoryExportSequence? = nil
    ) -> UUID {
        _ = enqueueCapture(result: result, entryID: entryID, snapshot: snapshot, eligible: eligible,
                           parent: parent, sequence: sequence)
        return entryID
    }

    func saveAgentWindow(_ result: CaptureResult, agentName: String) async -> UUID? {
        let id = UUID()
        guard recordsAnnotations,
              let insert = enqueueCapture(result: result, entryID: id, agentName: agentName),
              await insert.value else { return nil }
        return id
    }

    private func enqueueCapture(
        result: CaptureResult, entryID: UUID, agentName: String? = nil,
        snapshot: AnnotationSnapshot? = nil, eligible: Bool = true, parent: HistoryEdit? = nil,
        sequence: HistoryExportSequence? = nil
    ) -> Task<Bool, Never>? {
        guard settings.historyEnabled, let store else { return nil }

        let generation = store.insertGeneration
        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        let fm = FileManager.default

        let start = settings.agentHistoryStart
        let activation = start.flatMap { date in
            eligible && result.mode != .scrolling && result.timestamp >= date ? date : nil
        }
        let previous = start == nil ? nil : imageReplacement
        let canOpenEarly = start != nil && snapshot == nil
        if canOpenEarly { pendingCaptures[entryID] = PendingCapture() }
        let task = Task.detached(priority: .utility) { () -> Bool in
            var createdFolder = false
            do {
                try fm.createDirectory(at: entryDir, withIntermediateDirectories: false)
                createdFolder = true

                // Save full image
                let fullImageName = "capture.png"
                let fullImageURL = entryDir.appendingPathComponent(fullImageName)
                // Record the capture's density so exports and drags keep it.
                guard let pngData = ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale) else {
                    throw HistorySaveError.pngEncodingFailed
                }
                try pngData.write(to: fullImageURL)

                // Generate and save thumbnail
                let thumbName = "thumbnail.jpg"
                let thumbURL = entryDir.appendingPathComponent(thumbName)
                if let thumbData = ThumbnailGenerator.generateThumbnail(from: result.image) {
                    try thumbData.write(to: thumbURL)
                }

                let mode: HistoryCaptureMode = switch result.mode {
                case .area: .area
                case .fullscreen: .fullscreen
                case .window: .window
                case .scrolling: .area
                }

                let appName = result.appName
                    ?? NSWorkspace.shared.frontmostApplication?.localizedName

                let entry = HistoryEntry(
                    id: entryID,
                    createdAt: result.timestamp,
                    captureMode: mode,
                    imageWidth: result.image.width,
                    imageHeight: result.image.height,
                    sourceAppName: appName,
                    sourceAppBundleID: result.appBundleIdentifier
                        ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                    sourceWindowTitle: result.windowName,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fullImageName,
                    fileSize: Int64(pngData.count),
                    agentName: agentName,
                    agentHistoryStart: activation,
                    longCaptureSource: result.longCaptureSource
                )

                _ = await previous?.value
                if start != nil, let snapshot {
                    try store.insert(entry, exporting: snapshot, parent: parent, sequence: sequence, generation: generation)
                } else {
                    let edit = canOpenEarly ? try await MainActor.run {
                        guard store.insertGeneration == generation else { throw CancellationError() }
                        return self.pendingCaptures.removeValue(forKey: entryID)?.edit
                    } : nil
                    try store.insert(entry, editing: edit, generation: generation)
                }

                return await self.finishPendingHistoryInsert(id: entryID, generation: generation)
            } catch {
                _ = await previous?.value
                // Agent attachment publication can fail after the row was committed.
                if createdFolder, (try? store.containsEntry(entryID)) == false {
                    try? fm.removeItem(at: entryDir)
                }
                if !(error is CancellationError) { print("Failed to save capture to history: \(error)") }
                await self.cancelPendingHistoryInsert(id: entryID, generation: generation)
                return false
            }
        }
        if start != nil { imageReplacement = task }
        return task
    }

    // MARK: - Save Recording to History

    @discardableResult
    func saveRecording(
        url: URL,
        mode: HistoryCaptureMode,
        entryID: UUID = UUID(),
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        info: HistoryRecordingInfo? = nil,
        agentSource: AgentRecordingSource? = nil
    ) -> UUID {
        _ = enqueueRecording(url: url, mode: mode, entryID: entryID, cursorTelemetryURL: cursorTelemetryURL,
                             cameraVideoURL: cameraVideoURL, info: info, agentSource: agentSource)
        return entryID
    }

    func containsRecording(_ id: UUID) throws -> Bool {
        guard let store else { throw AgentReadError.storageFailure }
        return try store.containsEntry(id)
    }

    func saveAgentRecording(id: UUID, url: URL, cursor: URL?, info: HistoryRecordingInfo,
                            source: AgentRecordingSource) async -> URL? {
        await enqueueRecording(url: url, mode: .recording, entryID: id, cursorTelemetryURL: cursor,
                               cameraVideoURL: nil, info: info, agentSource: source)?.value
    }

    func enqueueRecording(
        url: URL, mode: HistoryCaptureMode, entryID: UUID, cursorTelemetryURL: URL?, cameraVideoURL: URL?,
        info: HistoryRecordingInfo?, agentSource: AgentRecordingSource?, recovering: Bool = false
    ) -> Task<URL?, Never>? {
        guard settings.historyEnabled, let store else { return nil }

        let requireAllTracks = recovering || agentSource != nil
        guard let movie = DeliveryFileSnapshot(url) else { return nil }
        let cursor = cursorTelemetryURL.flatMap(DeliveryFileSnapshot.init)
        let camera = cameraVideoURL.flatMap(DeliveryFileSnapshot.init)
        if requireAllTracks && ((cursorTelemetryURL != nil && cursor == nil) || (cameraVideoURL != nil && camera == nil)) {
            return nil
        }
        let generation = store.insertGeneration
        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)

        return Task.detached(priority: .utility) {
            do {
                var files = try RecordingHistoryFiles(directory: entryDir)
                var committed = false
                defer { if !committed { files.discard() } }
                let fileName = url.lastPathComponent
                let saved = try files.copy(movie, named: fileName)
                let destURL = saved.url
                let fileSize = saved.identity.fileSize
                if let cursor { try files.copy(cursor, named: HistoryRecordingSource.cursorFileName) }
                if let camera { try files.copy(camera, named: HistoryRecordingSource.cameraFileName) }
                if let info {
                    try files.write(HistoryRecordingSource.infoFileName) { destination in
                        try JSONEncoder().encode(info).write(to: destination, options: .withoutOverwriting)
                    }
                }

                let thumbName = "thumbnail.jpg"
                let preview = await Self.recordingPreview(from: destURL)
                try files.validate()
                if let thumbImage = preview.frame,
                   let thumbData = ThumbnailGenerator.generateThumbnail(from: thumbImage) {
                    try files.write(thumbName) { try thumbData.write(to: $0, options: .withoutOverwriting) }
                }

                let frontmost = agentSource == nil ? NSWorkspace.shared.frontmostApplication : nil
                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: mode,
                    imageWidth: Int(exactly: preview.size.width.rounded()) ?? 0,
                    imageHeight: Int(exactly: preview.size.height.rounded()) ?? 0,
                    sourceAppName: agentSource?.appName ?? frontmost?.localizedName,
                    sourceAppBundleID: agentSource?.bundleID ?? frontmost?.bundleIdentifier,
                    sourceWindowTitle: agentSource?.windowTitle,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fileName,
                    fileSize: fileSize,
                    agentName: agentSource?.agentName
                )

                if agentSource != nil {
                    let duration = try await AVURLAsset(url: destURL).load(.duration).seconds
                    guard duration.isFinite, duration > 0 else { throw RecordingDeliveryError.missing }
                    let area = info.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
                    let manifest = try CapsoProjectManifest.agentRecording(
                        video: destURL, cursor: cursorTelemetryURL.map { _ in
                            entryDir.appendingPathComponent(HistoryRecordingSource.cursorFileName)
                        }, duration: duration, pixels: preview.size, area: area ?? preview.size
                    )
                    try files.write(HistoryRecordingSource.projectFileName) { try CapsoProjectBundle.saveManifest(manifest, to: $0) }
                }
                guard movie.currentURL != nil, self.settings.historyEnabled else { throw CancellationError() }
                try files.validate()
                try store.insert(entry, generation: generation)
                committed = true
                return await self.finishPendingHistoryInsert(id: entryID, generation: generation) ? destURL : nil
            } catch {
                await self.cancelPendingHistoryInsert(id: entryID, generation: generation)
                return nil
            }
        }
    }

    /// Where the editor keeps a recording's edits. `nil` when history is off.
    func projectManifestURL(for entryID: UUID) -> URL? {
        guard settings.historyEnabled else { return nil }
        return storedManifestURL(for: entryID)
    }

    func storedManifestURL(for entryID: UUID) -> URL? {
        guard let store else { return nil }
        return store.entriesDirectory
            .appendingPathComponent(entryID.uuidString, isDirectory: true)
            .appendingPathComponent(HistoryRecordingSource.projectFileName)
    }

    private func finishPendingHistoryInsert(id: UUID, generation: UUID) -> Bool {
        guard store?.insertGeneration == generation else { return false }
        _ = pendingCloudURLs.finish(id: id)
        loadEntries()
        return true
    }

    private func cancelPendingHistoryInsert(id: UUID, generation: UUID) {
        guard store?.insertGeneration == generation else { return }
        pendingCaptures[id] = nil
        pendingCloudURLs.cancel(id: id)
    }

    private func persistHeldCloudURLs(using store: HistoryStore) {
        for (id, cloudURL) in pendingCloudURLs.heldURLsForPersistence {
            guard replacingSource?.id != id else { continue }
            do {
                if try store.setCloudURL(id: id, url: cloudURL, version: pendingCloudURLs.heldVersions[id]) {
                    pendingCloudURLs.completePersistence(id: id)
                }
            } catch {
                // Keep the URL in the tracker so a later load can retry.
                print("Failed to persist pending cloud URL: \(error)")
            }
        }
    }

    private nonisolated static func recordingPreview(from url: URL) async -> (size: CGSize, frame: CGImage?) {
        let asset = AVURLAsset(url: url)
        // Both recording modes keep the source movie. Its thumbnail is scaled independently.
        var size = CGSize.zero
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            size = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let frame = try? await generator.image(at: .zero).image
        return (size, frame)
    }

    // MARK: - Actions

    func deleteEntry(_ entry: HistoryEntry) {
        deleteEntries([entry])
    }

    func deleteEntries(_ entries: [HistoryEntry], deletingCloudCopiesUsing sharing: ShareCoordinator? = nil) {
        guard let store, !entries.isEmpty else { return }
        for entry in entries {
            uploads.cancel(entry.id)
            recordingExports.cancel(entry.id)
        }
        var keys: [String] = []
        var localError: Error?
        for selected in entries {
            do {
                guard let entry = try store.delete(id: selected.id) else { continue }
                if entry.isRecording { onRecordingRevoked?(entry.id, true) }
                clearDragFileCache(for: entry)
                if let sharing, let key = cloudKey(for: entry, using: sharing) { keys.append(key) }
            } catch {
                localError = error
            }
        }
        loadEntries()
        if let localError { notice = localError.localizedDescription }
        guard let sharing, !keys.isEmpty else { return }
        Task {
            for key in keys {
                do {
                    guard shareCoordinator === sharing else { throw ShareError.notConfigured }
                    try await sharing.destination.delete(key: key)
                } catch {
                    notice = String(localized: "Some cloud files could not be deleted.")
                }
            }
        }
    }

    struct ClearSummary: Equatable {
        let screenshots: Int
        let recordings: Int
        let collections: Int
        let filtered: Bool
    }

    var libraryCount: Int { timeline.count + collections.count }

    var clearSummary: ClearSummary {
        // The timeline excludes PDF pages and includes every category before filtering.
        let recordings = timeline.count(where: \.isRecording)
        return ClearSummary(screenshots: timeline.count - recordings, recordings: recordings,
                            collections: collections.count, filtered: currentFilter != .all || filterState.isActive)
    }

    func clearAll() {
        guard let store else { return }
        do {
            cancelPDFImport()
            pdfImportError = nil
            pendingCaptures.removeAll()
            pendingCloudURLs = PendingHistoryCloudURLTracker()
            pendingFocus = nil
            uploads.cancelAll()
            recordingExports.cancelAll()
            try HistoryCleanup.clearAll(store: store)
            onRecordingRevoked?(nil, true)
            clearDragFileCaches()
            loadEntries()
        } catch {
            print("Failed to clear history: \(error)")
        }
    }

    /// The density recorded in the entry's stored image, or 1 for entries
    /// saved before Capso wrote one.
    private func pixelScale(for entry: HistoryEntry) -> CGFloat {
        fullImageURL(for: entry).map(ImagePixelScale.ofImageFile(at:)) ?? 1
    }

    func fullImageURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        let url = store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.fullImageFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func thumbnailURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        let url = store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.thumbnailFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func loadFullImage(for entry: HistoryEntry) -> CGImage? {
        guard let url = fullImageURL(for: entry) else { return nil }
        return Self.loadCGImage(from: url)
    }

    private func dragFileWriter(for entry: HistoryEntry) -> (@Sendable () -> SavedScreenshotFile?)? {
        guard let source = SavedScreenshotFile(fullImageURL(for: entry)) else { return nil }
        let output = settings.screenshotOutputOptions
        let template = settings.screenshotFilenameTemplate
        return {
            guard let url = source.currentURL, let image = Self.loadCGImage(from: url) else { return nil }
            let file = try? QuickAccessDragFileStore().prepareFile(
                for: image, output: output, date: entry.createdAt, sourceAppName: entry.sourceAppName,
                sourceWindowTitle: entry.sourceWindowTitle, template: template,
                pixelScale: ImagePixelScale.ofImageFile(at: url)
            )
            guard source.currentURL != nil else {
                _ = try? file?.removeIfCurrent()
                return nil
            }
            return file
        }
    }

    func prepareDragFile(for entry: HistoryEntry) {
        let id = entry.id
        guard isScreenshot(entry), dragFiles[id]?.currentURL == nil, dragPreparationTasks[id] == nil,
              let write = dragFileWriter(for: entry) else { return }
        dragPreparationTasks[id] = Task { [weak self] in
            let file = await Task.detached(priority: .utility, operation: write).value
            guard let self, !Task.isCancelled else {
                _ = try? file?.removeIfCurrent()
                return
            }
            self.dragPreparationTasks[id] = nil
            self.dragFiles[id] = file
        }
    }

    func dragFileURL(for entry: HistoryEntry) -> URL? {
        guard isScreenshot(entry) else { return nil }
        if let url = dragFiles[entry.id]?.currentURL { return url }
        dragPreparationTasks.removeValue(forKey: entry.id)?.cancel()
        let file = dragFileWriter(for: entry)?()
        dragFiles[entry.id] = file
        return file?.currentURL
    }

    var recordsAnnotations: Bool {
        settings.aiAgentsEnabled && settings.historyEnabled && store != nil
    }

    private func enqueueEdit(
        onMissing: (@MainActor @Sendable () -> Void)? = nil,
        _ work: @escaping @Sendable (HistoryStore) throws -> Void
    ) {
        guard let store else { return }
        let previous = imageReplacement
        imageReplacement = Task.detached(priority: .utility) {
            _ = await previous?.value
            do {
                try work(store)
                return true
            } catch AgentReadError.notFound where onMissing != nil {
                await onMissing?()
                return true
            } catch {
                print("History edit failed: \(error)")
                return false
            }
        }
    }

    func beginAnnotationEdit(
        id: UUID, sourceRevision: UUID? = nil, onMissing: (@MainActor @Sendable () -> Void)? = nil
    ) -> HistoryEdit? {
        // A previously saved capture can become readable again when history is re-enabled.
        guard settings.aiAgentsEnabled, store != nil else { return nil }
        let edit = HistoryEdit(entryID: id, sourceRevision: sourceRevision)
        if pendingCaptures[id] != nil {
            pendingCaptures[id]?.edit = edit
        } else {
            enqueueEdit(onMissing: onMissing) { try $0.beginEditing(edit) }
        }
        return edit
    }

    /// Wait for the durable editing marker before accepting any user edits.
    func showEditor(
        _ window: AnnotationEditorWindow, editing edit: HistoryEdit?, dismissing browser: NSWindow? = nil,
        onPresentation: @escaping (Bool) -> Void = { _ in }
    ) {
        guard let edit, pendingCaptures[edit.entryID] == nil else {
            browser?.close()
            window.show()
            onPresentation(true)
            return
        }
        let pending = imageReplacement
        Task { [weak window, weak browser] in
            guard await pending?.value == true, let window else {
                window?.close()
                onPresentation(false)
                return
            }
            browser?.close()
            window.show()
            onPresentation(true)
        }
    }

    func closeUnchanged(_ edit: HistoryEdit?) {
        guard let edit else { return }
        enqueueEdit { try $0.closeUnchanged(edit) }
    }

    func recordExport(_ export: AnnotationExport, for edit: HistoryEdit?) {
        guard recordsAnnotations, let edit, let snapshot = export.snapshot else { return }
        enqueueEdit { store in
            try store.prepareExport(edit)
            try store.publish(snapshot, for: edit)
        }
    }

    func agentCapture(id: UUID) async throws(AgentReadError) -> AgentCapture {
        guard settings.historyEnabled, let store else { throw .historyDisabled }
        guard let start = settings.agentHistoryStart else { throw .disabled }
        let pending = imageReplacement
        let result = await Task.detached(priority: .utility) {
            _ = await pending?.value
            return Result { () throws(AgentReadError) in
                try store.agentCapture(id: id, enabledSince: start)
            }
        }.value
        guard settings.historyEnabled else { throw .historyDisabled }
        guard settings.agentHistoryStart == start else { throw .disabled }
        guard pending == imageReplacement else { throw .editing }
        return try result.get()
    }

    func editEntry(_ entry: HistoryEntry, onPresentation: @escaping (Bool) -> Void = { _ in }) {
        guard let url = fullImageURL(for: entry) else {
            notice = String(localized: "The original file is missing or unreadable.")
            onPresentation(false)
            return
        }
        if !isScreenshot(entry) {
            guard let onEditRecording else { onPresentation(false); return }
            onRecordingRevoked?(entry.id, false)
            browserWindow?.close()
            onEditRecording(HistoryRecordingSource(entry: entry, videoURL: url))
            onPresentation(true)
            return
        }
        guard let image = Self.loadCGImage(from: url) else {
            notice = String(localized: "The original file is missing or unreadable.")
            onPresentation(false)
            return
        }
        let pixelScale = pixelScale(for: entry)

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main

        guard annotationWindow?.requestClose() != false else { onPresentation(false); return }
        let edit = entry.captureMode == .pdfPage ? nil : beginAnnotationEdit(id: entry.id, sourceRevision: entry.sourceRevision)
        let session = ImageEditSession(history: self, entry: entry)
        let transfers = EditorUploads(source: uploadHandle(for: entry.id, revision: imageRevision(for: entry.id)))
        let window = AnnotationEditorWindow(
            image: image,
            anchorScreen: screen,
            sourceAppName: entry.sourceAppName,
            sourceWindowTitle: entry.sourceWindowTitle,
            captureDate: entry.createdAt,
            pixelScale: pixelScale,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            includeAnnotations: edit != nil,
            transfers: transfers,
            onExternalExport: { [weak self] in self?.recordExport($0, for: edit) },
            onCloseUnchanged: { [weak self] in self?.closeUnchanged(edit) },
            onSave: { [weak self] rendered in
                guard let self, let editor = self.annotationWindow else { return false }
                let saved = await self.replaceImage(
                    for: entry, with: rendered.renderedImage, pixelScale: pixelScale,
                    edit: edit, snapshot: rendered.snapshot, editor: editor, session: session
                ).value
                return saved && self.annotationWindow === editor
            },
            onCopy: { [weak self] rendered in
                self?.recordExport(rendered, for: edit)
                self?.copyScreenshotToClipboard(rendered.renderedImage, pixelScale: pixelScale)
                self?.annotationWindow = nil
            },
            onPin: { [weak self] rendered, frame in
                self?.recordExport(rendered, for: edit)
                self?.pinImage(
                    rendered.renderedImage,
                    anchor: frame,
                    sourceAppName: entry.sourceAppName,
                    sourceWindowTitle: entry.sourceWindowTitle,
                    date: entry.createdAt,
                    pixelScale: pixelScale
                )
                self?.annotationWindow = nil
            },
            onUpload: { [weak self] rendered in
                guard let self, let editor = self.annotationWindow else { return false }
                guard let url = await EditedImageUpload.uploadFromEditor(
                    rendered.renderedImage,
                    pixelScale: pixelScale,
                    output: self.settings.screenshotOutputOptions,
                    using: self.shareCoordinator,
                    networkPolicy: self.networkPolicy,
                    editor: editor, handle: transfers.selected, session: session
                ) else { return false }
                // Saved or discarded meanwhile: the entry must keep that outcome.
                guard self.annotationWindow === editor, !editor.isSaving else { return false }
                return await self.replaceImage(
                    for: entry, with: rendered.renderedImage, pixelScale: pixelScale, cloudURL: url.absoluteString,
                    edit: edit, snapshot: rendered.snapshot, editor: editor, session: session
                ).value
            },
            onClose: { [weak self] in
                self?.annotationWindow = nil
            }
        )
        annotationWindow = window
        showEditor(window, editing: edit, dismissing: activeCollectionID == nil ? browserWindow : nil,
                   onPresentation: onPresentation)
    }

    private enum ImageWriteResult { case failed, saved, savedWithoutAnnotations }

    /// A new image invalidates the old link and all copies of the old pixels.
    /// The editor closes only if the source and any required annotations were saved.
    @discardableResult
    func replaceImage(
        for entry: HistoryEntry,
        with image: CGImage,
        pixelScale: CGFloat,
        cloudURL: String? = nil,
        edit: HistoryEdit? = nil, snapshot: AnnotationSnapshot? = nil, editor: AnnotationEditorWindow? = nil,
        session: ImageEditSession? = nil
    ) -> Task<Bool, Never> {
        func reportFailure(_ message: String) {
            guard let editor, annotationWindow === editor else { return }
            EditedImageUpload.showFailure(message, editor: editor)
        }
        func ownsSource() -> Bool {
            guard let session, !session.isCurrent else { return true }
            reportFailure(ImageEditSession.conflictMessage)
            return false
        }
        // A stale editor must not invalidate a newer card's revision.
        guard ownsSource() else { return Task { false } }
        guard isScreenshot(entry), let store, let fullURL = fullImageURL(for: entry) else {
            reportFailure(String(localized: "Failed to save screenshot"))
            return Task { false }
        }
        let activeEdit = recordsAnnotations ? edit : nil
        let thumbnailURL = fullURL.deletingLastPathComponent().appendingPathComponent(entry.thumbnailFileName)
        let previous = imageReplacement
        imageVersions[entry.id, default: ImageVersion()].pending += 1
        let task = Task { () -> Bool in
            defer { imageVersions[entry.id]?.pending -= 1 }
            _ = await previous?.value
            // A different editor may have saved this row while the export waited.
            guard ownsSource() else { return false }
            guard let source = try? store.fetchEntry(id: entry.id) else {
                reportFailure(ImageEditSession.conflictMessage)
                return false
            }
            replacingSource = source
            let result = await Task.detached(priority: .userInitiated) { () -> ImageWriteResult in
                do {
                    if let activeEdit { try store.prepareExport(activeEdit) }
                    guard let pngData = ImageUtilities.pngData(from: image, pixelScale: pixelScale) else { return .failed }
                    let previousData = try Data(contentsOf: fullURL)
                    try pngData.write(to: fullURL, options: [.atomic])
                    do {
                        try store.replaceSource(id: entry.id, width: image.width, height: image.height,
                                                fileSize: Int64(pngData.count), cloudURL: cloudURL)
                    } catch {
                        // Keep the image and the stored link in step.
                        try? previousData.write(to: fullURL, options: [.atomic])
                        throw error
                    }
                } catch {
                    print("Failed to replace history image: \(error)")
                    return .failed
                }
                // The source is committed even if publishing the Agent copy fails.
                let thumbnail = ThumbnailGenerator.generateThumbnail(from: image)
                if (try? thumbnail?.write(to: thumbnailURL, options: .atomic)) == nil {
                    try? FileManager.default.removeItem(at: thumbnailURL)
                }
                if let activeEdit, let snapshot {
                    do { try store.publish(snapshot, for: activeEdit, flattened: true) }
                    catch {
                        print("Failed to save Agent annotations: \(error)")
                        return .savedWithoutAnnotations
                    }
                }
                return .saved
            }.value
            replacingSource = nil
            if result != .failed {
                // A retry from the initial insert can only belong to the original image.
                pendingCloudURLs.completePersistence(id: entry.id)
                imageVersions[entry.id]?.committed += 1
                onImageReplaced?(entry.id)
                clearDragFileCache(for: entry)
                loadEntries()
                session?.didReplaceSource()
            }
            switch result {
            case .saved: return true
            case .failed: reportFailure(String(localized: "Failed to save screenshot"))
            case .savedWithoutAnnotations:
                reportFailure(String(localized: "Image saved. Agent annotations could not be saved."))
            }
            return false
        }
        imageReplacement = task
        return task
    }

    private func isScreenshot(_ entry: HistoryEntry) -> Bool {
        switch entry.captureMode {
        case .area, .fullscreen, .window, .pdfPage:
            return true
        case .recording, .gif:
            return false
        }
    }

    nonisolated private static func loadCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func clearDragFileCache(for entry: HistoryEntry) {
        clearDragFileCache(for: entry.id)
    }

    private func clearDragFileCache(for id: UUID) {
        dragPreparationTasks.removeValue(forKey: id)?.cancel()
        _ = try? dragFiles.removeValue(forKey: id)?.removeIfCurrent()
    }

    private func clearDragFileCaches() {
        for task in dragPreparationTasks.values { task.cancel() }
        dragPreparationTasks.removeAll()
        for file in dragFiles.values { _ = try? file.removeIfCurrent() }
        dragFiles.removeAll()
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ image: CGImage,
        preferredFile: SavedScreenshotFile? = nil,
        pixelScale: CGFloat = 1,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let temporaryFileStore = QuickAccessDragFileStore()
        return ScreenshotClipboard.copy(
            image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pixelScale: pixelScale,
            pasteboard: pasteboard
        ) {
            if let url = preferredFile?.currentURL { return url }
            return try temporaryFileStore.fileURL(
                for: image,
                id: UUID(),
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate,
                pixelScale: pixelScale
            )
        }
    }

    private func pinImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        pixelScale: CGFloat
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            onCopy: { [weak self] in
                self?.copyScreenshotToClipboard(image, pixelScale: pixelScale)
            },
            onSave: { [weak self] in
                guard let self else { return }
                ScreenshotExport.save(
                    image, using: self.settings,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: pixelScale
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    func copyToClipboard(_ entry: HistoryEntry) {
        if entry.isRecording {
            deliverRecording(entry) { try await self.copyRecording(entry) }
            return
        }
        guard let source = SavedScreenshotFile(fullImageURL(for: entry)),
              let sourceURL = source.currentURL, let image = Self.loadCGImage(from: sourceURL),
              source.currentURL != nil else {
            notice = String(localized: "The original file is missing or unreadable.")
            return
        }
        let copied = copyScreenshotToClipboard(
            image, preferredFile: source, pixelScale: ImagePixelScale.ofImageFile(at: sourceURL)
        )
        if !copied { notice = String(localized: "Could not copy the screenshot. Try Copy again or use Save As.") }
    }

    private func deliverRecording(_ entry: HistoryEntry, operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                recordingExports.notify(entry.id, error.localizedDescription)
            }
        }
    }

    func saveToFile(_ entry: HistoryEntry) {
        let fileFormat: FileFormat
        let requiresProject: Bool
        if entry.isRecording {
            do {
                let snapshot = try recordingSnapshot(entry, action: .save)
                fileFormat = snapshot.fileFormat
                requiresProject = snapshot.project != nil
            } catch is CancellationError {
                return
            } catch {
                recordingExports.notify(entry.id, error.localizedDescription)
                return
            }
        } else {
            guard let sourceURL = fullImageURL(for: entry) else {
                notice = String(localized: "The original file is missing or unreadable.")
                return
            }
            fileFormat = FileFormat(pathExtension: sourceURL.pathExtension) ?? .png
            requiresProject = false
        }
        let captureType = preferredCaptureType(for: entry)
        let sourceAppName: String? = switch captureType {
        case .screenshot:
            entry.sourceAppName
        case .recording:
            nil
        }
        let sourceWindowTitle: String? = switch captureType {
        case .screenshot:
            entry.sourceWindowTitle
        case .recording:
            nil
        }
        let filenameTemplate: String? = switch captureType {
        case .screenshot:
            settings.screenshotFilenameTemplate
        case .recording:
            nil
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = FileNaming.generateFileName(
            for: captureType,
            format: fileFormat,
            date: entry.createdAt,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: filenameTemplate
        )
        panel.allowedContentTypes = [fileFormat.contentType]
        panel.canCreateDirectories = true

        savePanelPresentation.present(panel) { destURL in
            guard let destURL else { return }
            if entry.isRecording {
                self.deliverRecording(entry) {
                    try await self.saveRecording(entry, to: destURL, requiresProject: requiresProject)
                }
                return
            }
            guard let sourceURL = self.fullImageURL(for: entry) else {
                self.notice = String(localized: "The original file is missing or unreadable.")
                return
            }
            Task.detached(priority: .utility) { [weak self] in
                do {
                    try Self.copyItemReplacingExisting(from: sourceURL, to: destURL)
                } catch {
                    await MainActor.run { self?.notice = error.localizedDescription }
                }
            }
        }
    }

    /// Combines the screenshots among `entries` into one PDF, one capture per page.
    /// By default sorts oldest-first (for chronological history groups); pass `preserveOrder: true`
    /// for ordered PDF collections.
    func exportAsPDF(
        _ entries: [HistoryEntry],
        preserveOrder: Bool = false,
        defaultFileName: String? = nil
    ) {
        let filtered = entries.filter { preferredCaptureType(for: $0) == .screenshot }
        let screenshots = preserveOrder ? filtered : filtered.sorted { $0.createdAt < $1.createdAt }
        guard let first = screenshots.first else { return }
        let imageURLs = screenshots.map { fullImageURL(for: $0) }

        let panel = NSSavePanel()
        if let defaultFileName, !defaultFileName.isEmpty {
            panel.nameFieldStringValue = defaultFileName.lowercased().hasSuffix(".pdf")
                ? defaultFileName
                : "\(defaultFileName).pdf"
        } else {
            panel.nameFieldStringValue = "Capso \(first.createdAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).pdf"
        }
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        savePanelPresentation.present(panel) { destURL in
            guard let destURL else { return }
            Task.detached(priority: .utility) { [weak self] in
                do {
                    try Self.exportPages(imageURLs, to: destURL)
                } catch {
                    await MainActor.run { self?.notice = error.localizedDescription }
                }
            }
        }
    }

    func exportCollectionAsPDF(_ collection: HistoryCollection) {
        guard let store,
              let entries = try? store.fetchCollectionEntries(collectionID: collection.id),
              !entries.isEmpty else { return }
        exportAsPDF(entries, preserveOrder: true, defaultFileName: collection.title)
    }

    /// Writes `collection`'s ordered pages directly to `destinationURL`. Used by export and tests.
    @discardableResult
    func writeCollectionPDF(_ collectionID: UUID, to destinationURL: URL) -> Bool {
        guard let store,
              let entries = try? store.fetchCollectionEntries(collectionID: collectionID) else {
            return false
        }
        let urls = entries.map { fullImageURL(for: $0) }
        return Self.writePDF(pages: urls, to: destinationURL)
    }

    nonisolated static func writePDF(pages imageURLs: [URL?], to destinationURL: URL) -> Bool {
        (try? exportPages(imageURLs, to: destinationURL)) != nil
    }

    private enum PDFExportError: LocalizedError {
        case unreadablePage(Int)

        var errorDescription: String? {
            switch self {
            case .unreadablePage(let page):
                String(localized: "Could not export PDF. Page \(page) is missing or unreadable.")
            }
        }
    }

    nonisolated private static func exportPages(_ urls: [URL?], to destination: URL) throws {
        let document = PDFDocument()
        for (index, url) in urls.enumerated() {
            guard let url, let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
                throw PDFExportError.unreadablePage(index + 1)
            }
            document.insert(page, at: document.pageCount)
        }
        try writeHistoryFile(to: destination) { staged in
            guard document.pageCount > 0, document.write(to: staged) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    func showInFinder(_ entry: HistoryEntry) {
        guard let url = fullImageURL(for: entry) else {
            notice = String(localized: "The original file is missing or unreadable.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func preferredCaptureType(for entry: HistoryEntry) -> CaptureType {
        switch entry.captureMode {
        case .recording, .gif:
            return .recording
        case .area, .fullscreen, .window, .pdfPage:
            return .screenshot
        }
    }

    private static func exportVideo(
        from sourceURL: URL,
        to destinationURL: URL,
        format: ExportFormat,
        exportQuality: ExportQuality,
        codec: VideoCodec,
        gifFrameRate: Int?
    ) async throws {
        _ = try await VideoExporter.export(
            source: sourceURL,
            options: ExportOptions(
                format: format,
                quality: exportQuality,
                codec: codec,
                destination: destinationURL,
                gifFrameRate: gifFrameRate
            )
        )
    }

    nonisolated static func copyItemReplacingExisting(from sourceURL: URL, to destinationURL: URL) throws {
        let source = try sourceURL.resourceValues(forKeys: [.fileResourceIdentifierKey])
        if let id = source.fileResourceIdentifier,
           let other = try? destinationURL.resourceValues(forKeys: [.fileResourceIdentifierKey]),
           id.isEqual(other.fileResourceIdentifier) { return }
        try writeHistoryFile(to: destinationURL) { staged in
            try FileManager.default.copyItem(at: sourceURL, to: staged)
        }
    }

    nonisolated private static func writeHistoryFile(to destination: URL, write: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
            .appendingPathExtension(destination.pathExtension)
        defer { try? fm.removeItem(at: staged) }
        try write(staged)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw CocoaError(.fileWriteNoPermission) }
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    func runCleanup() {
        guard let store else { return }
        let retention = HistoryRetention(rawValue: settings.historyRetention) ?? .oneMonth
        do {
            let removed = try HistoryCleanup.enforce(store: store, retention: retention) { entry in
                if entry.isRecording { onRecordingRevoked?(entry.id, true) }
            }
            if removed > 0 {
                print("History cleanup: removed \(removed) expired entries")
                loadEntries()
            }
        } catch {
            print("History cleanup failed: \(error)")
        }
    }

    func entryCount(for filter: HistoryFilter) -> Int {
        filter == .recordings ? filtered.availableRecordings : filtered.count(for: filter)
    }
}

/// How a recording was made, kept next to it in history so it can be edited again later.
struct HistoryRecordingInfo: Codable, Equatable {
    var profile: RecordingProfile? = nil
    var showsCursor: Bool
    var recordingAreaWidth: Double
    var recordingAreaHeight: Double
}

/// A recording in history, with whatever the editor needs that was saved alongside it.
struct HistoryRecordingSource {
    static let cursorFileName = "cursor.json"
    static let cameraFileName = "camera.mov"
    static let infoFileName = "recording.json"
    static let projectFileName = CapsoProjectBundle.manifestFileName

    let videoURL: URL
    let mode: HistoryCaptureMode
    let cursorTelemetryURL: URL?
    let cameraVideoURL: URL?
    let info: HistoryRecordingInfo?

    var entryDirectory: URL { videoURL.deletingLastPathComponent() }
    var projectManifestURL: URL { entryDirectory.appendingPathComponent(Self.projectFileName) }
    var hasSavedProject: Bool { Self.editState(at: projectManifestURL) == .edited }

    /// Keeps a project that can't be read, such as one from a newer version, from being
    /// overwritten by the next autosave.
    func setAsideSavedProject() -> Bool {
        let backup = entryDirectory.appendingPathComponent(Self.unreadableFileName)
        try? FileManager.default.removeItem(at: backup)
        do {
            try FileManager.default.moveItem(at: projectManifestURL, to: backup)
            NotificationCenter.default.post(name: .historyRecordingProjectChanged, object: projectManifestURL)
            return true
        } catch {
            return false
        }
    }

    init(entry: HistoryEntry, videoURL: URL) {
        let dir = videoURL.deletingLastPathComponent()
        func existingFile(named name: String) -> URL? {
            let url = dir.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        self.videoURL = videoURL
        self.mode = entry.captureMode
        self.cursorTelemetryURL = existingFile(named: Self.cursorFileName)
        self.cameraVideoURL = existingFile(named: Self.cameraFileName)
        self.info = (try? Data(contentsOf: dir.appendingPathComponent(Self.infoFileName)))
            .flatMap { try? JSONDecoder().decode(HistoryRecordingInfo.self, from: $0) }
    }
}

