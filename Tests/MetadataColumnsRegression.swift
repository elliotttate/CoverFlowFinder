import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@main
struct MetadataColumnsRegression {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
        print("ok: \(message)")
    }

    static func waitUntil(_ message: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { print("ok: \(message)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure(description: "timed out: \(message)")
    }

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try columnModel()
                try sorting()
                try await caching()
                try await reading()
                print("PASS")
                exit(0)
            } catch {
                print("FAIL: \(error)")
                exit(1)
            }
        }
        app.run()
    }

    // MARK: - Column model

    @MainActor
    private static func columnModel() throws {
        let all = ListColumn.allCases + FileMetadataField.allCases.map(ListColumn.metadata)
        try check(all.allSatisfy { ListColumn(rawValue: $0.rawValue) == $0 }, "every column round-trips its raw value")
        try check(Set(all.map(\.rawValue)).count == all.count, "raw values are unique")
        try check(FileMetadataField.Group.allCases.flatMap(\.fields).count == FileMetadataField.allCases.count,
                  "every field is in one menu group")

        // Layouts saved by earlier versions
        let old = Data(#"[{"column":"Name","width":250,"isVisible":true},{"column":"iCloud Status","width":80,"isVisible":true}]"#.utf8)
        let decoded = try JSONDecoder().decode([ColumnSettings].self, from: old)
        try check(decoded.map(\.column) == [.name, .cloudStatus], "old layouts decode")
        try check(ListColumnConfigManager.normalizedColumns(decoded).count == 7, "unused metadata columns stay out of layouts")

        let suite = "flowfinder-metadata-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = ListColumnConfigManager(defaults: defaults)
        config.toggleColumnVisibility(.metadata(.cameraMake))
        config.sortColumn = .metadata(.cameraMake)
        config.flushPendingSave()
        let restored = ListColumnConfigManager(defaults: defaults)
        try check(restored.visibleColumns.last?.column == .metadata(.cameraMake), "a shown metadata column is remembered")
        try check(restored.sortColumn == .metadata(.cameraMake), "sorting by it is remembered")
        restored.resetToDefaults()
        try check(!restored.visibleColumns.contains { $0.column.metadataField != nil }, "Reset to Defaults removes it")
    }

    private static func sorting() throws {
        let items = ["none", "b", "a", "ten", "nine"].map { FileItem(url: URL(fileURLWithPath: "/nowhere/\($0)"), loadMetadata: false) }
        func names(_ field: FileMetadataField, _ direction: SortDirection, _ values: [String: FileMetadataValue]) -> [String] {
            ListColumnConfigManager.sortedItems(
                items, sortState: SortState(column: .metadata(field), direction: direction), foldersFirst: false,
                tagProvider: { _ in [] }, metadataProvider: { _, item in values[item.name] }).map(\.name)
        }
        let numbers = ["ten": FileMetadataValue(10, text: "10")!, "nine": FileMetadataValue(9, text: "9")!]
        try check(names(.iso, .ascending, numbers) == ["nine", "ten", "a", "b", "none"], "numbers sort by value, missing last")
        try check(names(.iso, .descending, numbers) == ["ten", "nine", "a", "b", "none"], "missing stays last when descending")
        try check(FileMetadataValue(text: " \0 ") == nil, "blank values count as missing")
        try check(FileMetadataValue(.nan, text: "x") == nil, "NaN counts as missing")
    }

    // MARK: - Cache

    private actor Reads {
        private(set) var count = 0
        func next() -> Int { count += 1; return count }
    }

    private static func caching() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flowfinder-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func item(_ name: String) throws -> FileItem {
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return FileItem(url: url, loadMetadata: false)
        }

        // The file changes while it's read for the first time
        let changing = try item("changing"), changingReads = Reads()
        let (started, startedSignal) = AsyncStream.makeStream(of: Void.self)
        let (resumed, resumedSignal) = AsyncStream.makeStream(of: Void.self)
        let store = FileMetadataStore { _ in
            let number = await changingReads.next()
            if number == 1 {
                startedSignal.finish()
                for await _ in resumed {}
            }
            return [.cameraMake: FileMetadataValue(text: number == 1 ? "old" : "new")!]
        }
        let loading = Task { await store.load([changing]) }
        for await _ in started {}
        try check(store.markOutdated(paths: [changing.url.standardizedPathKey]), "a change during a read is noticed")
        resumedSignal.finish()
        await loading.value
        try check(store.value(.cameraMake, for: changing)?.text == "new" && !store.needsLoad(changing), "the file is read again then")

        // Large folders' items have no date
        let undated = try item("undated"), undatedReads = Reads()
        let undatedStore = FileMetadataStore { _ in [.cameraMake: FileMetadataValue(text: "\(await undatedReads.next())")!] }
        let key = undated.url.standardizedPathKey
        await undatedStore.load([undated])
        undatedStore.markUnchecked(paths: [key])
        try check(undated.modificationDate == nil && undatedStore.needsLoad(undated), "a file without a date is checked when listed again")
        await undatedStore.load([undated])
        try check(undatedStore.value(.cameraMake, for: undated)?.text == "1" && !undatedStore.needsLoad(undated), "unchanged: not read again")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: undated.url.path)
        undatedStore.markUnchecked(paths: [key])
        await undatedStore.load([undated])
        try check(undatedStore.value(.cameraMake, for: undated)?.text == "2", "changed: read again")

        // The least recently used entries go first
        let files = try (0..<6).map { try item("file\($0)") }
        let small = FileMetadataStore(maxEntries: 4) { _ in [:] }
        for file in files[0..<5] { await small.load([file]) }
        _ = small.needsLoad(files[0])
        await small.load([files[5]])
        try check(small.hasEntry(for: files[0]) && !small.hasEntry(for: files[1]), "recently used entries are kept")
    }

    // MARK: - Files

    @MainActor
    private static func reading() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flowfinder-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let photo = folder.appendingPathComponent("a-photo.jpg")
        try writePhoto(to: photo, make: "Zeiss")
        let movie = folder.appendingPathComponent("b-movie.mov")
        try await writeMovie(to: movie)
        let text = folder.appendingPathComponent("c-notes.txt")
        try Data("hello".utf8).write(to: text)
        try Data("not a movie".utf8).write(to: folder.appendingPathComponent("d-broken.mov"))

        let photoValues = await FileMetadataReader.read(photo)
        try check(photoValues[.cameraMake]?.text == "Zeiss", "photo make")
        try check(photoValues[.software]?.text == "Test 1.0", "photo software")
        try check(photoValues[.iso]?.text == "200", "photo ISO")
        try check(photoValues[.dimensions]?.text == "8 × 16", "a rotated photo has its displayed dimensions")
        try check(photoValues[.location]?.text == "33.50000° S, 70.25000° W", "photo location keeps south and west")
        let movieValues = await FileMetadataReader.read(movie)
        try check(movieValues[.cameraMake]?.text == "Apple", "movie make")
        try check(movieValues[.cameraModel]?.text == "iPhone 15 Pro", "movie model")
        try check(movieValues[.software]?.text == "17.4", "movie software")
        try check(movieValues[.location]?.text == "47.49790° N, 19.04020° E", "movie location")
        try check(movieValues[.altitude]?.text == "105 m", "movie altitude")
        try check(movieValues[.dimensions]?.text == "64 × 48", "movie dimensions")
        try check(movieValues[.videoCodec]?.text == "H.264", "movie codec")
        try check(movieValues[.dateTaken] != nil, "movie date taken")
        let missing = await FileMetadataReader.read(folder.appendingPathComponent("gone.mov"))
        try check(missing.isEmpty, "a missing file has no values")
        try check(FileMetadataReader.parseISO6709("garbage") == nil, "a malformed location is ignored")
        for form in ["+47.5125-070.2525/", "+4730.75-07015.15/", "+473045-0701509+105/"] {
            let place = FileMetadataReader.parseISO6709(form)
            try check(place.map { abs($0.latitude - 47.5125) < 1e-9 && abs($0.longitude + 70.2525) < 1e-9 } == true, "location form \(form)")
        }
        try check(FileMetadataReader.parseISO6709("+4775-07015/") == nil, "75 minutes aren't a location")
        let bare = FileManager.default.temporaryDirectory.appendingPathComponent("flowfinder-metadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bare) }
        try writePhoto(to: bare, make: "Zeiss", direction: 400)
        let bareValues = await FileMetadataReader.read(bare)
        try check(bareValues[.cameraMake]?.text == "Zeiss", "a photo without an extension")
        try check(bareValues[.imageDirection] == nil, "a direction out of range is ignored")
        try check(photoValues[.imageDirection]?.text == "123.4°", "photo direction")

        // A pane sorted by a metadata column reads the folder, then sorts by it
        defer {
            PerFolderColumnStateManager.shared.clearState(for: folder)
            ListColumnConfigManager.shared.resetToDefaults()
            UserDefaults.standard.removePersistentDomain(forName: folder.lastPathComponent)
        }
        let model = FileBrowserViewModel(initialPath: folder)
        try await waitUntil("the folder loads") { model.filteredItems.count == 4 }
        model.setSort(SortState(column: .metadata(.cameraMake), direction: .ascending))
        try await waitUntil("sorting reads values first, files without one last") {
            model.filteredItems.map(\.name) == ["b-movie.mov", "a-photo.jpg", "c-notes.txt", "d-broken.mov"]
        }

        // The list shows the column
        let config = ListColumnConfigManager(defaults: UserDefaults(suiteName: folder.lastPathComponent)!)
        let coordinator = FileTableCoordinator(viewModel: model, columnConfig: config, appSettings: .shared)
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        coordinator.update(items: model.filteredItems, tagRefreshToken: 0)
        coordinator.toggleColumn(.metadata(.software))
        scrollView.layoutSubtreeIfNeeded()
        let table = coordinator.tableView!
        try check(table.tableColumns.last?.title == "Software", "the column's header")
        func cellTexts() -> [String] {
            (0..<table.numberOfRows).map { row in
                let cell = table.view(atColumn: table.numberOfColumns - 1, row: row, makeIfNecessary: true)
                return (cell?.subviews.first as? NSTextField)?.stringValue ?? "?"
            }
        }
        try await waitUntil("cells show values, or -- without one") { cellTexts() == ["17.4", "Test 1.0", "--", "--"] }

        // The menu
        coordinator.setupHeaderMenu()
        let menu = table.headerView!.menu!
        coordinator.menuNeedsUpdate(menu)
        let more = menu.items.first { $0.title == "More…" }
        try check(more?.submenu?.items.map(\.title) == FileMetadataField.Group.allCases.map(\.rawValue), "More… lists the groups")
        let camera = more?.submenu?.items.first { $0.title == "Camera" }?.submenu
        try check(camera?.items.first { $0.state == .on }?.title == "Software", "the shown column is checked")

        // The file changes on disk
        try writePhoto(to: photo, make: "Aaton")
        try await waitUntil("a changed file is read again and re-sorted") {
            model.filteredItems.first?.name == "a-photo.jpg"
        }
    }

    private static func writePhoto(to url: URL, make: String, direction: Double = 123.4) throws {
        let context = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: make, kCGImagePropertyTIFFSoftware: "Test 1.0"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [200]],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.5, kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 70.25, kCGImagePropertyGPSLongitudeRef: "W",
                kCGImagePropertyGPSImgDirection: direction
            ]
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure(description: "couldn't write \(url.lastPathComponent)") }
    }

    private static func writeMovie(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = value as NSString
            return item
        }
        writer.metadata = [
            item(.quickTimeMetadataMake, "Apple"), item(.quickTimeMetadataModel, "iPhone 15 Pro"),
            item(.quickTimeMetadataSoftware, "17.4"), item(.quickTimeMetadataLocationISO6709, "+47.4979+019.0402+105.000/"),
            item(.quickTimeMetadataCreationDate, "2024-05-01T12:00:00+0200")
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(description: "couldn't write the movie") }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
        for frame in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(description: "couldn't finish the movie") }
    }
}
