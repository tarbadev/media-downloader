import Combine
import Foundation

/// One link in the queue, with its settings and what happened to it.
public struct QueueItem: Identifiable, Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case waiting, running, done, failed, cancelled

        public var isFinished: Bool { self == .done || self == .failed || self == .cancelled }
    }

    public let id: UUID
    public var url: String
    public var mode: Mode
    public var folder: URL
    public var addedAt: Date

    public var state: State = .waiting
    public var title: String?
    public var status = "Waiting"
    public var progress: Double?
    public var stage: JobProgress.Stage?
    public var files: [URL] = []
    public var failed = 0
    public var unconverted = 0
    public var error: String?
    public var startedAt: Date?
    public var finishedAt: Date?

    public init(id: UUID = UUID(), url: String, mode: Mode, folder: URL, addedAt: Date = Date()) {
        self.id = id
        self.url = url
        self.mode = mode
        self.folder = folder
        self.addedAt = addedAt
    }

    /// What to show as the item's name: its title once known, the link before that.
    public var displayTitle: String { title ?? url }

    /// Where the item ended up: the album/playlist folder if it created one, the chosen folder otherwise.
    public var location: URL {
        let parents = Set(files.map { $0.deletingLastPathComponent().standardizedFileURL })
        if parents.count == 1, let only = parents.first { return only }
        return folder
    }

    /// Back to the start, ready to run again.
    mutating func reset() {
        self = QueueItem(id: id, url: url, mode: mode, folder: folder, addedAt: addedAt)
    }
}

extension Mode: Codable {}

/// Runs queued downloads, up to `maxParallel` at a time, in the order they were added.
@MainActor
public final class DownloadQueue: ObservableObject {
    public static let parallelRange = 1...6

    @Published public private(set) var items: [QueueItem] = []
    @Published public var maxParallel: Int {
        didSet {
            // (Re-assigning a @Published property in its didSet calls didSet again: only do it when needed.)
            let clamped = min(max(maxParallel, Self.parallelRange.lowerBound), Self.parallelRange.upperBound)
            if clamped != maxParallel { maxParallel = clamped; return }
            if maxParallel != oldValue { schedule() }
        }
    }

    /// Called when an item starts and when it finishes (used for test reports and notifications).
    public var onItemStarted: (QueueItem) -> Void = { _ in }
    public var onItemFinished: (QueueItem) -> Void = { _ in }
    /// Called whenever nothing is running or waiting anymore.
    public var onIdle: () -> Void = {}

    /// True while the one-time setup (installing/updating yt-dlp) runs; downloads wait for it.
    @Published public private(set) var preparing = false

    private let environment: JobEnvironment
    private let storeURL: URL?
    private var jobs: [UUID: DownloadJob] = [:]
    private var setupError: String?
    private var ready = false

    /// Items restored from `storeURL` that were waiting start once setup is done (or on `resume()` when
    /// there is no setup).
    /// - Parameters:
    ///   - storeURL: where the queue is saved so it survives relaunches (nil: not saved).
    ///   - setup: runs right away, once, before any download (installing/updating yt-dlp); returns an error
    ///     message if downloads can't work.
    public init(environment: JobEnvironment, maxParallel: Int = 1, storeURL: URL? = nil,
                setup: (@Sendable () async -> String?)? = nil) {
        self.environment = environment
        self.maxParallel = min(max(maxParallel, Self.parallelRange.lowerBound), Self.parallelRange.upperBound)
        self.storeURL = storeURL
        items = Self.load(from: storeURL)
        if let setup {
            preparing = true
            Task {
                setupError = await setup()
                ready = true
                preparing = false
                schedule()
            }
        } else {
            ready = true
        }
    }

    // MARK: Queries

    public var runningCount: Int { items.filter { $0.state == .running }.count }
    public var waitingCount: Int { items.filter { $0.state == .waiting }.count }
    public var finishedCount: Int { items.filter(\.state.isFinished).count }
    public var isBusy: Bool { items.contains { $0.state == .running || $0.state == .waiting } }

    public func item(_ id: UUID) -> QueueItem? { items.first { $0.id == id } }

    // MARK: Actions

    /// Adds a link to the end of the queue and starts it as soon as a slot is free.
    @discardableResult
    public func add(url: String, mode: Mode, folder: URL) -> QueueItem {
        let item = QueueItem(url: url.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode, folder: folder)
        items.append(item)
        changed()
        return item
    }

    /// Stops a running item, or takes a waiting one out of the line.
    public func cancel(_ id: UUID) {
        guard let i = index(id) else { return }
        switch items[i].state {
        case .running:
            jobs[id]?.cancel()
        case .waiting:
            items[i].state = .cancelled
            items[i].status = "Cancelled"
            items[i].finishedAt = Date()
            onItemFinished(items[i])
            changed()
        default:
            break
        }
    }

    public func cancelAll() {
        for item in items where item.state == .waiting || item.state == .running { cancel(item.id) }
    }

    /// Stops all running downloads because the app is quitting. They stay "running" in the saved queue, so
    /// they go back in line (and resume their partial downloads) next launch.
    public func stopForQuit() {
        save()
        for job in jobs.values { job.stopForQuit() }
    }

    /// Puts a failed or cancelled item back in line.
    public func retry(_ id: UUID) {
        guard let i = index(id), items[i].state == .failed || items[i].state == .cancelled else { return }
        items[i].reset()
        changed()
    }

    /// Removes an item from the list (stopping it first if it's running). Downloaded files are kept.
    public func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        if items[i].state == .running { jobs[id]?.cancel() }
        items.remove(at: i)
        changed()
    }

    /// Removes every finished item (done, failed or cancelled) from the list.
    public func clearFinished() {
        items.removeAll { $0.state.isFinished }
        changed()
    }

    // MARK: Scheduling

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func changed() {
        save()
        schedule()
    }

    private func schedule() {
        guard ready else { return }
        var free = maxParallel - runningCount
        for item in items where item.state == .waiting && free > 0 {
            start(item.id)
            free -= 1
        }
        if !isBusy { onIdle() }
    }

    private func start(_ id: UUID) {
        guard let i = index(id) else { return }
        items[i].state = .running
        items[i].status = "Getting ready…"
        items[i].progress = nil
        items[i].stage = .starting
        items[i].startedAt = Date()
        let item = items[i]
        onItemStarted(item)

        if let setupError {
            finish(id, JobResult(error: setupError))
            return
        }
        let job = DownloadJob(url: item.url, mode: item.mode, folder: item.folder, environment: environment) { [weak self] p in
            guard let self, let i = self.index(id) else { return }
            self.items[i].status = p.status
            self.items[i].progress = p.fraction
            self.items[i].stage = p.stage
            if let title = p.playlistTitle ?? p.title { self.items[i].title = title }
        }
        jobs[id] = job
        save()
        Task {
            let result = await job.run()
            jobs[id] = nil
            finish(id, result)
        }
    }

    private func finish(_ id: UUID, _ result: JobResult) {
        guard let i = index(id) else { schedule(); return }  // removed while running
        items[i].files = result.files
        items[i].failed = result.failed
        items[i].unconverted = result.unconverted
        items[i].progress = nil
        items[i].stage = nil
        items[i].finishedAt = Date()
        if result.cancelled {
            items[i].state = .cancelled
            items[i].status = result.files.isEmpty ? "Cancelled" : "Cancelled · \(items[i].mode.count(result.files.count)) kept"
        } else if let error = result.error {
            items[i].state = .failed
            items[i].error = error
            items[i].status = error
        } else {
            items[i].state = .done
            var status = "\(items[i].mode.count(result.files.count)) saved"
            if result.failed > 0 { status += " · \(result.failed) failed" }
            if result.unconverted > 0 { status += " · \(result.unconverted) not converted" }
            items[i].status = status
        }
        onItemFinished(items[i])
        changed()
    }

    // MARK: Persistence

    private func save() {
        guard let storeURL else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoder.encode(items).write(to: storeURL, options: .atomic)
    }

    /// Loads a saved queue. Items that were running when the app quit go back in line.
    static func load(from url: URL?) -> [QueueItem] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var items = try? decoder.decode([QueueItem].self, from: data) else { return [] }
        for i in items.indices where items[i].state == .running { items[i].reset() }
        return items
    }

    /// Starts whatever is waiting (e.g. items restored from a previous session).
    public func resume() { schedule() }
}
