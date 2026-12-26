import Foundation

/// Loads and caches the values shown in metadata columns. Thread safe.
///
/// An outdated entry (the file changed) keeps being shown until its replacement is read, so cells
/// don't flash; `needsLoad` tells whether it has to be read again.
final class FileMetadataStore: @unchecked Sendable {
    static let shared = FileMetadataStore()

    private struct Entry {
        let values: FileMetadataReader.Values
        /// The file's modification date when it was read, and the date its item had then (an item
        /// can lag behind its file). Either one matching means the entry is current.
        let fileDate: Date?
        let itemDate: Date?
        var isOutdated = false
        var lastUse: UInt64
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var useCounter: UInt64 = 0
    private static let maxEntries = 30_000
    private static let maxParallelReads = 4

    /// Files on disk only: archive entries, Photos items and network services have none.
    static func canRead(_ item: FileItem) -> Bool {
        !item.isFromArchive && item.url.isFileURL
    }

    /// The value for display and sorting; nil when there's none or it wasn't read yet. No disk access.
    func value(_ field: FileMetadataField, for item: FileItem) -> FileMetadataValue? {
        guard Self.canRead(item) else { return nil }
        return lock.withLock { entries[item.url.standardizedPathKey]?.values[field] }
    }

    /// Whether anything (possibly outdated) was read for the item. No disk access.
    func hasEntry(for item: FileItem) -> Bool {
        lock.withLock { entries[item.url.standardizedPathKey] != nil }
    }

    /// Whether the item's metadata was never read, or changed since. No disk access.
    func needsLoad(_ item: FileItem) -> Bool {
        guard Self.canRead(item) else { return false }
        return lock.withLock { !isCurrent(key: item.url.standardizedPathKey, itemDate: item.modificationDate) }
    }

    private func isCurrent(key: String, itemDate: Date?) -> Bool {
        guard let entry = entries[key], !entry.isOutdated else { return false }
        return itemDate == nil || itemDate == entry.itemDate || itemDate == entry.fileDate
    }

    /// Reads the items that need it, a few at a time. Returns once all are cached (or, when the
    /// task was cancelled, after the reads that had started).
    func load(_ items: [FileItem]) async {
        let needed = items.filter(needsLoad)
        guard !needed.isEmpty else { return }
        // Only before a load, and never what it reads: a sorted folder keeps all its entries
        evictIfNeeded(keeping: items)
        await withTaskGroup(of: Void.self) { group in
            for (index, item) in needed.enumerated() {
                if index >= Self.maxParallelReads {
                    await group.next()
                }
                guard !Task.isCancelled else { break }
                group.addTask(priority: .userInitiated) { [self] in
                    // Another load may have read it meanwhile
                    guard needsLoad(item) else { return }
                    let fileDate = Self.modificationDate(of: item.url)
                    let values = await FileMetadataReader.read(item.url)
                    store(values, for: item, fileDate: fileDate)
                }
            }
        }
    }

    /// `load`, blocking. Only for dispatch queue threads (never the main thread or a Swift task).
    func loadAndWait(_ items: [FileItem]) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard items.contains(where: needsLoad) else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await self.load(items)
            done.signal()
        }
        done.wait()
    }

    /// The files at these paths (`standardizedPathKey`) may have changed: read them again when
    /// needed. Returns whether any of them had been read.
    func markOutdated(paths: Set<String>) -> Bool {
        lock.withLock {
            var found = false
            for path in paths where entries[path] != nil {
                entries[path]?.isOutdated = true
                found = true
            }
            return found
        }
    }

    /// Everything directly inside `folder` may have changed.
    func markOutdated(directory folder: URL) {
        let parent = folder.standardizedPathKey
        lock.withLock {
            for path in entries.keys where (path as NSString).deletingLastPathComponent == parent {
                entries[path]?.isOutdated = true
            }
        }
    }

    private func store(_ values: FileMetadataReader.Values, for item: FileItem, fileDate: Date?) {
        lock.withLock {
            useCounter &+= 1
            entries[item.url.standardizedPathKey] = Entry(
                values: values, fileDate: fileDate, itemDate: item.modificationDate, lastUse: useCounter)
        }
    }

    private func evictIfNeeded(keeping items: [FileItem]) {
        lock.withLock {
            guard entries.count > Self.maxEntries else { return }
            let kept = Set(items.map(\.url.standardizedPathKey))
            let oldest = entries.filter { !kept.contains($0.key) }.sorted { $0.value.lastUse < $1.value.lastUse }
            for (path, _) in oldest.prefix(entries.count - Self.maxEntries * 3 / 4) {
                entries.removeValue(forKey: path)
            }
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
