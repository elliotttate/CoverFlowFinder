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
        /// Whether the file may have changed unseen. Only matters for items without a date, whose
        /// file date is compared before the entry is trusted again.
        var needsCheck = false
        var lastUse: UInt64
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    /// Files being read: by how many reads, and when the file last changed meanwhile (0: it didn't)
    private var reads: [String: (count: Int, lastChange: UInt64)] = [:]
    /// Orders uses and changes
    private var counter: UInt64 = 0
    private let maxEntries: Int
    private let read: @Sendable (URL) async -> FileMetadataReader.Values
    private static let maxParallelReads = 4

    init(maxEntries: Int = 30_000, read: @escaping @Sendable (URL) async -> FileMetadataReader.Values = { await FileMetadataReader.read($0) }) {
        self.maxEntries = maxEntries
        self.read = read
    }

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

    /// Whether the item's metadata was never read, or may have changed since. No disk access.
    /// Asked for every item that's shown or sorted, so it also counts as a use of the entry.
    func needsLoad(_ item: FileItem) -> Bool {
        guard Self.canRead(item) else { return false }
        let key = item.url.standardizedPathKey
        return lock.withLock {
            counter &+= 1
            entries[key]?.lastUse = counter
            return !isCurrent(key: key, itemDate: item.modificationDate)
        }
    }

    private func isCurrent(key: String, itemDate: Date?) -> Bool {
        guard let entry = entries[key], !entry.isOutdated else { return false }
        guard let itemDate else { return !entry.needsCheck }
        return itemDate == entry.itemDate || itemDate == entry.fileDate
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
                    // Again when the file changed during the read
                    for _ in 0..<2 {
                        if await readAndStore(item) { return }
                    }
                }
            }
        }
    }

    /// Returns false when the file changed meanwhile: what was read may be outdated.
    private func readAndStore(_ item: FileItem) async -> Bool {
        let key = item.url.standardizedPathKey
        let start = lock.withLock {
            counter &+= 1
            reads[key, default: (0, 0)].count += 1
            return counter
        }
        let fileDate = Self.modificationDate(of: item.url)
        let isUnchanged = lock.withLock {
            guard item.modificationDate == nil, let fileDate, let entry = entries[key],
                  !entry.isOutdated, entry.fileDate == fileDate else { return false }
            entries[key]?.needsCheck = false
            return true
        }
        let values = isUnchanged ? nil : await read(item.url)
        return lock.withLock {
            let isOutdated = (reads[key]?.lastChange ?? 0) > start
            reads[key]?.count -= 1
            if reads[key]?.count == 0 {
                reads.removeValue(forKey: key)
            }
            // Never replace what a later read found with outdated values
            if let values, !isOutdated || entries[key]?.isOutdated != false {
                counter &+= 1
                entries[key] = Entry(values: values, fileDate: fileDate, itemDate: item.modificationDate,
                                     isOutdated: isOutdated, lastUse: counter)
            }
            return !isOutdated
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
    /// needed. Returns whether any of them had been read or is being read.
    func markOutdated(paths: Set<String>) -> Bool {
        lock.withLock {
            counter &+= 1
            var found = false
            for path in paths where entries[path] != nil || reads[path] != nil {
                entries[path]?.isOutdated = true
                reads[path]?.lastChange = counter
                found = true
            }
            return found
        }
    }

    /// These files were listed again after a time nobody watched them: entries of items without a
    /// date are compared with the file before they're trusted.
    func markUnchecked(paths: some Sequence<String>) {
        lock.withLock {
            guard !entries.isEmpty else { return }
            for path in paths {
                entries[path]?.needsCheck = true
            }
        }
    }

    /// Everything directly inside `folder` may have changed.
    func markOutdated(directory folder: URL) {
        let parent = folder.standardizedPathKey
        lock.withLock {
            counter &+= 1
            for path in Array(entries.keys) where (path as NSString).deletingLastPathComponent == parent {
                entries[path]?.isOutdated = true
            }
            for path in Array(reads.keys) where (path as NSString).deletingLastPathComponent == parent {
                reads[path]?.lastChange = counter
            }
        }
    }

    private func evictIfNeeded(keeping items: [FileItem]) {
        lock.withLock {
            guard entries.count > maxEntries else { return }
            let kept = Set(items.map(\.url.standardizedPathKey))
            let oldest = entries.filter { !kept.contains($0.key) }.sorted { $0.value.lastUse < $1.value.lastUse }
            for (path, _) in oldest.prefix(entries.count - maxEntries * 3 / 4) {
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
