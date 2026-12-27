import Foundation

/// A piece of file metadata that can be shown as a list column (column menu ▸ More…).
/// Raw values are saved in column layouts: don't rename them.
enum FileMetadataField: String, CaseIterable, Hashable {
    // General
    case title, dimensions, duration, contentCreated, dateAdded, lastOpened, comment, itemDescription
    case keywords, rating, whereFrom, version, copyright
    // Camera
    case cameraMake, cameraModel, lensMake, lensModel, software
    // Photo
    case dateTaken, megapixels, iso, aperture, shutterSpeed, focalLength, focalLength35mm, exposureBias
    case exposureProgram, meteringMode, whiteBalance, flash, orientation, colorModel, colorProfile, bitDepth
    case dpi, hasAlpha
    // Video
    case frameRate, videoCodec, videoBitRate, totalBitRate, dynamicRange
    // Audio
    case artist, album, genre, composer, trackNumber, year, audioCodec, audioBitRate, sampleRate, audioChannels
    // Location
    case location, latitude, longitude, altitude, imageDirection, gpsSpeed, city, state, country
    // Document
    case author, pageCount, creatorApp, publisher, language

    enum Group: String, CaseIterable {
        case general = "General"
        case camera = "Camera"
        case photo = "Photo"
        case video = "Video"
        case audio = "Audio"
        case location = "Location"
        case document = "Document"

        var fields: [FileMetadataField] {
            FileMetadataField.allCases.filter { $0.group == self }
        }
    }

    var group: Group {
        switch self {
        case .title, .dimensions, .duration, .contentCreated, .dateAdded, .lastOpened, .comment, .itemDescription,
             .keywords, .rating, .whereFrom, .version, .copyright:
            return .general
        case .cameraMake, .cameraModel, .lensMake, .lensModel, .software:
            return .camera
        case .dateTaken, .megapixels, .iso, .aperture, .shutterSpeed, .focalLength, .focalLength35mm, .exposureBias,
             .exposureProgram, .meteringMode, .whiteBalance, .flash, .orientation, .colorModel, .colorProfile,
             .bitDepth, .dpi, .hasAlpha:
            return .photo
        case .frameRate, .videoCodec, .videoBitRate, .totalBitRate, .dynamicRange:
            return .video
        case .artist, .album, .genre, .composer, .trackNumber, .year, .audioCodec, .audioBitRate, .sampleRate,
             .audioChannels:
            return .audio
        case .location, .latitude, .longitude, .altitude, .imageDirection, .gpsSpeed, .city, .state, .country:
            return .location
        case .author, .pageCount, .creatorApp, .publisher, .language:
            return .document
        }
    }

    /// Column header and menu title
    var title: String {
        switch self {
        case .title: return "Title"
        case .dimensions: return "Dimensions"
        case .duration: return "Duration"
        case .contentCreated: return "Content Created"
        case .dateAdded: return "Date Added"
        case .lastOpened: return "Date Last Opened"
        case .comment: return "Comments"
        case .itemDescription: return "Description"
        case .keywords: return "Keywords"
        case .rating: return "Rating"
        case .whereFrom: return "Where From"
        case .version: return "Version"
        case .copyright: return "Copyright"
        case .cameraMake: return "Camera – Make"
        case .cameraModel: return "Camera – Model"
        case .lensMake: return "Lens – Make"
        case .lensModel: return "Lens – Model"
        case .software: return "Software"
        case .dateTaken: return "Date Taken"
        case .megapixels: return "Megapixels"
        case .iso: return "ISO"
        case .aperture: return "Aperture"
        case .shutterSpeed: return "Shutter Speed"
        case .focalLength: return "Focal Length"
        case .focalLength35mm: return "Focal Length (35 mm)"
        case .exposureBias: return "Exposure Bias"
        case .exposureProgram: return "Exposure Program"
        case .meteringMode: return "Metering Mode"
        case .whiteBalance: return "White Balance"
        case .flash: return "Flash"
        case .orientation: return "Orientation"
        case .colorModel: return "Color Model"
        case .colorProfile: return "Color Profile"
        case .bitDepth: return "Bit Depth"
        case .dpi: return "DPI"
        case .hasAlpha: return "Alpha Channel"
        case .frameRate: return "Frame Rate"
        case .videoCodec: return "Video Codec"
        case .videoBitRate: return "Video Bit Rate"
        case .totalBitRate: return "Total Bit Rate"
        case .dynamicRange: return "Dynamic Range"
        case .artist: return "Artist"
        case .album: return "Album"
        case .genre: return "Genre"
        case .composer: return "Composer"
        case .trackNumber: return "Track Number"
        case .year: return "Year"
        case .audioCodec: return "Audio Codec"
        case .audioBitRate: return "Audio Bit Rate"
        case .sampleRate: return "Sample Rate"
        case .audioChannels: return "Audio Channels"
        case .location: return "Location"
        case .latitude: return "Latitude"
        case .longitude: return "Longitude"
        case .altitude: return "Altitude"
        case .imageDirection: return "Direction"
        case .gpsSpeed: return "Speed"
        case .city: return "City"
        case .state: return "State or Province"
        case .country: return "Country"
        case .author: return "Author"
        case .pageCount: return "Pages"
        case .creatorApp: return "Created With"
        case .publisher: return "Publisher"
        case .language: return "Language"
        }
    }

    var defaultWidth: CGFloat {
        switch self {
        case .location, .whereFrom, .itemDescription, .lensModel:
            return 210
        case .contentCreated, .dateAdded, .lastOpened, .dateTaken, .title, .comment, .keywords, .copyright,
             .colorProfile, .album, .focalLength35mm:
            return 150
        default:
            return 135
        }
    }

    /// Dates start newest first, like Date Modified
    var sortsDescendingFirst: Bool {
        switch self {
        case .contentCreated, .dateAdded, .lastOpened, .dateTaken: return true
        default: return false
        }
    }
}

/// One metadata value: the text shown and what it sorts by.
struct FileMetadataValue: Equatable {
    enum SortKey: Equatable {
        case number(Double)
        case text(String)
    }

    let text: String
    let sortKey: SortKey

    /// nil for blank text (cameras pad unknown values with spaces or NULs)
    init?(text: String?) {
        let blank = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard let trimmed = text?.trimmingCharacters(in: blank), !trimmed.isEmpty else { return nil }
        self.text = trimmed.replacingOccurrences(of: "\n", with: " ")
        self.sortKey = .text(self.text)
    }

    /// nil when there's no text or the number isn't finite
    init?(_ number: Double, text: String?) {
        guard number.isFinite, let text else { return nil }
        self.text = text
        self.sortKey = .number(number)
    }

    init(date: Date) {
        text = Self.dateFormatter.string(from: date)
        sortKey = .number(date.timeIntervalSinceReferenceDate)
    }

    func compare(_ other: FileMetadataValue) -> ComparisonResult {
        switch (sortKey, other.sortKey) {
        case (.number(let lhs), .number(let rhs)):
            return lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
        case (.text(let lhs), .text(let rhs)):
            return lhs.localizedStandardCompare(rhs)
        case (.number, .text):
            return .orderedAscending
        case (.text, .number):
            return .orderedDescending
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
