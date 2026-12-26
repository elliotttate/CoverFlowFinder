import AVFoundation
import CoreGraphics
import CoreServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads the metadata shown in metadata columns. What the file itself says comes first; Spotlight
/// fills the gaps (it has no camera make, model or software for movies, but knows Finder comments,
/// download sources and Office documents).
enum FileMetadataReader {
    typealias Values = [FileMetadataField: FileMetadataValue]

    static func read(_ url: URL) async -> Values {
        var values: Values = [:]
        var info = stat()
        guard stat(url.path, &info) == 0 else { return values }

        // Opening a file that isn't downloaded would fetch it: those only get what Spotlight knows
        let isDownloaded = info.st_flags & UInt32(SF_DATALESS) == 0
        let isReadable = isDownloaded && (info.st_mode & S_IFMT) == S_IFREG
        var type = UTType(filenameExtension: url.pathExtension)
        if isReadable, url.pathExtension.isEmpty {
            type = contentType(of: url)
        }
        if isReadable, let type {
            if type.conforms(to: .image) {
                readImage(url, into: &values)
            } else if type.conforms(to: .audiovisualContent) {
                await readMedia(url, into: &values)
            } else if type.conforms(to: .pdf) {
                readPDF(url, into: &values)
            }
        }
        readSpotlight(url, isImage: type?.conforms(to: .image) == true, into: &values)
        return values
    }

    /// The type of an image or PDF without a file name extension, from its content (for those the
    /// system only knows "data").
    private static func contentType(of url: URL) -> UTType? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        if (try? file.read(upToCount: 5)) == Data("%PDF-".utf8) { return .pdf }
        return CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
    }

    // MARK: - Images

    private static func readImage(_ url: URL, into values: inout Values) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]

        func number(_ dictionary: [CFString: Any], _ key: CFString) -> Double? {
            (dictionary[key] as? NSNumber)?.doubleValue
        }
        func text(_ dictionary: [CFString: Any], _ key: CFString) -> FileMetadataValue? {
            FileMetadataValue(text: dictionary[key] as? String)
        }

        let orientation = number(properties, kCGImagePropertyOrientation).flatMap(MediaInfoFormatting.integer) ?? 1
        if let width = number(properties, kCGImagePropertyPixelWidth),
           let height = number(properties, kCGImagePropertyPixelHeight) {
            // As displayed: orientations 5–8 are rotated by 90°
            let isRotated = (5...8).contains(orientation)
            setDimensions(isRotated ? height : width, isRotated ? width : height, into: &values)
        }

        values[.cameraMake] = text(tiff, kCGImagePropertyTIFFMake)
        values[.cameraModel] = text(tiff, kCGImagePropertyTIFFModel)
        values[.software] = text(tiff, kCGImagePropertyTIFFSoftware)
        values[.lensMake] = text(exif, kCGImagePropertyExifLensMake)
        values[.lensModel] = text(exif, kCGImagePropertyExifLensModel)
        values[.artist] = text(tiff, kCGImagePropertyTIFFArtist)
        values[.copyright] = text(tiff, kCGImagePropertyTIFFCopyright) ?? text(iptc, kCGImagePropertyIPTCCopyrightNotice)
        values[.itemDescription] = text(tiff, kCGImagePropertyTIFFImageDescription) ?? text(iptc, kCGImagePropertyIPTCCaptionAbstract)
        values[.title] = text(iptc, kCGImagePropertyIPTCObjectName)
        values[.keywords] = FileMetadataValue(text: (iptc[kCGImagePropertyIPTCKeywords] as? [String])?.joined(separator: ", "))
        values[.city] = text(iptc, kCGImagePropertyIPTCCity)
        values[.state] = text(iptc, kCGImagePropertyIPTCProvinceState)
        values[.country] = text(iptc, kCGImagePropertyIPTCCountryPrimaryLocationName)

        if let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
           let date = exifDate(taken, offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String) {
            values[.dateTaken] = FileMetadataValue(date: date)
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue {
            values[.iso] = FileMetadataValue(Double(iso), text: MediaInfoFormatting.iso(iso))
        }
        if let aperture = number(exif, kCGImagePropertyExifFNumber) {
            values[.aperture] = FileMetadataValue(aperture, text: MediaInfoFormatting.aperture(aperture))
        }
        if let exposure = number(exif, kCGImagePropertyExifExposureTime) {
            values[.shutterSpeed] = FileMetadataValue(exposure, text: MediaInfoFormatting.shutterSpeed(exposure))
        }
        if let focal = number(exif, kCGImagePropertyExifFocalLength) {
            values[.focalLength] = FileMetadataValue(focal, text: MediaInfoFormatting.focalLength(focal))
        }
        if let focal = number(exif, kCGImagePropertyExifFocalLenIn35mmFilm) {
            setFocalLength35mm(focal, into: &values)
        }
        if let bias = number(exif, kCGImagePropertyExifExposureBiasValue) {
            values[.exposureBias] = FileMetadataValue(bias, text: String(format: "%.1f EV", bias))
        }
        func name(_ key: CFString, _ names: [Int: String]) -> FileMetadataValue? {
            number(exif, key).flatMap(MediaInfoFormatting.integer).flatMap { FileMetadataValue(text: names[$0]) }
        }
        values[.exposureProgram] = name(kCGImagePropertyExifExposureProgram, [
            1: "Manual", 2: "Program AE", 3: "Aperture Priority", 4: "Shutter Priority",
            5: "Creative", 6: "Action", 7: "Portrait", 8: "Landscape"
        ])
        values[.meteringMode] = name(kCGImagePropertyExifMeteringMode, [
            1: "Average", 2: "Center-weighted", 3: "Spot", 4: "Multi-spot", 5: "Pattern", 6: "Partial"
        ])
        values[.whiteBalance] = name(kCGImagePropertyExifWhiteBalance, [0: "Auto", 1: "Manual"])
        if let flash = number(exif, kCGImagePropertyExifFlash).flatMap(MediaInfoFormatting.integer) {
            values[.flash] = FileMetadataValue(text: flash & 1 != 0 ? "Fired" : "Did not fire")
        }

        values[.colorModel] = text(properties, kCGImagePropertyColorModel)
        values[.colorProfile] = text(properties, kCGImagePropertyProfileName)
        if let depth = number(properties, kCGImagePropertyDepth) {
            values[.bitDepth] = FileMetadataValue(depth, text: String(format: "%.0f bits", depth))
        }
        if let dpi = number(properties, kCGImagePropertyDPIWidth), dpi > 0 {
            values[.dpi] = FileMetadataValue(dpi, text: String(format: "%.0f", dpi))
        }
        if let hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool {
            values[.hasAlpha] = FileMetadataValue(text: hasAlpha ? "Yes" : "No")
        }

        if var latitude = number(gps, kCGImagePropertyGPSLatitude),
           var longitude = number(gps, kCGImagePropertyGPSLongitude) {
            if gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" { latitude = -latitude }
            if gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" { longitude = -longitude }
            setLocation(latitude: latitude, longitude: longitude, into: &values)
        }
        if let altitude = number(gps, kCGImagePropertyGPSAltitude) {
            let isBelowSeaLevel = number(gps, kCGImagePropertyGPSAltitudeRef) == 1
            setAltitude(isBelowSeaLevel ? -altitude : altitude, into: &values)
        }
        if let direction = number(gps, kCGImagePropertyGPSImgDirection), let text = MediaInfoFormatting.direction(direction) {
            values[.imageDirection] = FileMetadataValue(direction, text: text)
        }
        if let speed = number(gps, kCGImagePropertyGPSSpeed) {
            let unit = gps[kCGImagePropertyGPSSpeedRef] as? String
            let kmhPerUnit = unit == "M" ? 1.609344 : (unit == "N" ? 1.852 : 1)
            setSpeed(speed * kmhPerUnit, into: &values)
        }
    }

    private static func exifDate(_ string: String, offset: String?) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if let offset {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
            if let date = formatter.date(from: string + offset) { return date }
        }
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: string)
    }

    // MARK: - Movies and audio

    private static func readMedia(_ url: URL, into values: inout Values) async {
        let asset = AVURLAsset(url: url)
        var metadata = (try? await asset.load(.metadata)) ?? []
        let tracks = (try? await asset.load(.tracks)) ?? []
        let videoTrack = tracks.first { $0.mediaType == .video }
        if let videoTrack {
            // iPhones store the lens with the video track
            metadata += (try? await videoTrack.load(.metadata)) ?? []
        }

        func string(_ identifiers: AVMetadataIdentifier...) async -> String? {
            for identifier in identifiers {
                for item in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier) {
                    if let value = try? await item.load(.stringValue), !value.isEmpty { return value }
                }
            }
            return nil
        }
        func quickTime(_ key: String) -> AVMetadataIdentifier {
            AVMetadataIdentifier("mdta/com.apple.quicktime." + key)
        }

        values[.cameraMake] = FileMetadataValue(text: await string(.commonIdentifierMake, .quickTimeMetadataMake))
        values[.cameraModel] = FileMetadataValue(text: await string(.commonIdentifierModel, .quickTimeMetadataModel))
        values[.software] = FileMetadataValue(text: await string(.commonIdentifierSoftware, .quickTimeMetadataSoftware, .iTunesMetadataEncodingTool))
        values[.lensModel] = FileMetadataValue(text: await string(quickTime("camera.lens_model")))
        if let focal = await string(quickTime("camera.focal_length.35mm_equivalent")).flatMap(Double.init) {
            setFocalLength35mm(focal, into: &values)
        }
        values[.title] = FileMetadataValue(text: await string(.commonIdentifierTitle))
        values[.itemDescription] = FileMetadataValue(text: await string(.commonIdentifierDescription))
        values[.copyright] = FileMetadataValue(text: await string(.commonIdentifierCopyrights))
        values[.artist] = FileMetadataValue(text: await string(.commonIdentifierArtist))
        values[.album] = FileMetadataValue(text: await string(.commonIdentifierAlbumName))
        values[.genre] = FileMetadataValue(text: await string(.iTunesMetadataUserGenre, .id3MetadataContentType, .quickTimeMetadataGenre))
        values[.composer] = FileMetadataValue(text: await string(.iTunesMetadataComposer, .id3MetadataComposer))
        if let created = await string(.quickTimeMetadataCreationDate), let date = isoDate(created) {
            values[.dateTaken] = FileMetadataValue(date: date)
        }
        if let position = await string(.commonIdentifierLocation, .quickTimeMetadataLocationISO6709),
           let parsed = parseISO6709(position) {
            setLocation(latitude: parsed.latitude, longitude: parsed.longitude, into: &values)
            if let altitude = parsed.altitude { setAltitude(altitude, into: &values) }
        }

        if let duration = try? await asset.load(.duration).seconds {
            values[.duration] = FileMetadataValue(duration, text: MediaInfoFormatting.duration(duration) ?? (duration > 0 ? "0:00" : nil))
        }

        var totalRate = 0.0
        for track in tracks {
            totalRate += Double((try? await track.load(.estimatedDataRate)) ?? 0)
        }
        values[.totalBitRate] = bitRate(totalRate)

        if let videoTrack {
            if let (size, transform) = try? await videoTrack.load(.naturalSize, .preferredTransform) {
                let shown = CGRect(origin: .zero, size: size).applying(transform)
                setDimensions(Double(abs(shown.width)), Double(abs(shown.height)), into: &values)
            }
            if let rate = try? await videoTrack.load(.nominalFrameRate), rate > 0 {
                let text = String(format: "%.2f", rate).replacingOccurrences(of: ".00", with: "")
                values[.frameRate] = FileMetadataValue(Double(rate), text: text + " fps")
            }
            values[.videoBitRate] = bitRate(Double((try? await videoTrack.load(.estimatedDataRate)) ?? 0))
            if let format = (try? await videoTrack.load(.formatDescriptions))?.first {
                values[.videoCodec] = FileMetadataValue(text: videoCodecName(CMFormatDescriptionGetMediaSubType(format)))
                let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String {
                    values[.dynamicRange] = FileMetadataValue(text: "HDR (HLG)")
                } else if transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String {
                    values[.dynamicRange] = FileMetadataValue(text: "HDR (PQ)")
                } else {
                    values[.dynamicRange] = FileMetadataValue(text: "SDR")
                }
            }
        }

        if let audioTrack = tracks.first(where: { $0.mediaType == .audio }) {
            values[.audioBitRate] = bitRate(Double((try? await audioTrack.load(.estimatedDataRate)) ?? 0))
            if let format = (try? await audioTrack.load(.formatDescriptions))?.first {
                values[.audioCodec] = FileMetadataValue(text: audioCodecName(CMFormatDescriptionGetMediaSubType(format)))
                if let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                    setSampleRate(description.mSampleRate, into: &values)
                    setChannels(Double(description.mChannelsPerFrame), into: &values)
                }
            }
        }
    }

    private static func isoDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss.SSSZ"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }

    /// "+47.4979+019.0402+105.000/" → latitude, longitude and (optional) altitude. Coordinates can
    /// also be degrees and minutes (+4729.87) or degrees, minutes and seconds (+472952.4).
    static func parseISO6709(_ string: String) -> (latitude: Double, longitude: Double, altitude: Double?)? {
        let numbers = string.matches(of: #/[+-]\d+(?:\.\d+)?/#).map { String($0.output) }
        guard numbers.count >= 2,
              let latitude = iso6709Degrees(numbers[0], degreeDigits: 2),
              let longitude = iso6709Degrees(numbers[1], degreeDigits: 3) else { return nil }
        return (latitude, longitude, numbers.count > 2 ? Double(numbers[2]) : nil)
    }

    /// The number of digits before the decimal point tells the form: DD, DDMM or DDMMSS (one more
    /// for longitudes).
    private static func iso6709Degrees(_ string: String, degreeDigits: Int) -> Double? {
        guard let number = Double(string) else { return nil }
        let digits = string.dropFirst().prefix { $0 != "." }.count
        let value = abs(number)
        let degrees, minutes, seconds: Double
        switch digits {
        case ...degreeDigits:
            return number
        case degreeDigits + 2:
            (degrees, minutes, seconds) = ((value / 100).rounded(.down), value.truncatingRemainder(dividingBy: 100), 0)
        case degreeDigits + 4:
            degrees = (value / 10_000).rounded(.down)
            minutes = (value / 100).rounded(.down).truncatingRemainder(dividingBy: 100)
            seconds = value.truncatingRemainder(dividingBy: 100)
        default:
            return nil
        }
        guard minutes < 60, seconds < 60 else { return nil }
        return (degrees + minutes / 60 + seconds / 3600) * (string.hasPrefix("-") ? -1 : 1)
    }

    private static func fourCharacterCode(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        return String(decoding: bytes.filter { (32...126).contains($0) }, as: UTF8.self)
    }

    private static func videoCodecName(_ code: FourCharCode) -> String {
        let text = fourCharacterCode(code)
        switch text {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "dvh1", "dvhe": return "Dolby Vision"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "apch": return "ProRes 422 HQ"
        case "apcn": return "ProRes 422"
        case "apcs": return "ProRes 422 LT"
        case "apco": return "ProRes 422 Proxy"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        case "mp4v": return "MPEG-4"
        case "jpeg", "mjpa", "mjpb": return "Motion JPEG"
        default: return text
        }
    }

    private static func audioCodecName(_ code: FourCharCode) -> String {
        switch code {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD: return "AAC"
        case kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: return "HE-AAC"
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatAppleLossless: return "Apple Lossless"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatOpus: return "Opus"
        case kAudioFormatAC3: return "Dolby Digital"
        case kAudioFormatEnhancedAC3: return "Dolby Digital Plus"
        default: return fourCharacterCode(code)
        }
    }

    // MARK: - PDF

    private static func readPDF(_ url: URL, into values: inout Values) {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked else { return }
        setPageCount(Double(document.numberOfPages), into: &values)
        guard let info = document.info else { return }
        func text(_ key: String) -> FileMetadataValue? {
            var string: CGPDFStringRef?
            guard CGPDFDictionaryGetString(info, key, &string), let string else { return nil }
            return FileMetadataValue(text: CGPDFStringCopyTextString(string) as String?)
        }
        values[.title] = text("Title")
        values[.author] = text("Author")
        values[.keywords] = text("Keywords")
        values[.creatorApp] = text("Creator")
    }

    // MARK: - Spotlight

    /// Fills the fields the file itself didn't give. Asks for all attributes at once.
    private static func readSpotlight(_ url: URL, isImage: Bool, into values: inout Values) {
        guard let item = MDItemCreate(nil, url.path as CFString) else { return }
        let names = [
            kMDItemTitle, kMDItemContentCreationDate, kMDItemDateAdded, kMDItemLastUsedDate, kMDItemFinderComment,
            kMDItemDescription, kMDItemKeywords, kMDItemStarRating, kMDItemWhereFroms, kMDItemVersion, kMDItemCopyright,
            kMDItemPixelWidth, kMDItemPixelHeight, kMDItemDurationSeconds, kMDItemAcquisitionMake,
            kMDItemAcquisitionModel, kMDItemCreator, kMDItemEncodingApplications, kMDItemISOSpeed, kMDItemFNumber,
            kMDItemExposureTimeSeconds, kMDItemFocalLength, kMDItemColorSpace, kMDItemProfileName,
            kMDItemBitsPerSample, kMDItemHasAlphaChannel, kMDItemVideoBitRate, kMDItemTotalBitRate, kMDItemAudioBitRate,
            kMDItemAudioSampleRate, kMDItemAudioChannelCount, kMDItemAuthors, kMDItemAlbum, kMDItemMusicalGenre,
            kMDItemComposer, kMDItemAudioTrackNumber, kMDItemRecordingYear, kMDItemLatitude, kMDItemLongitude,
            kMDItemAltitude, kMDItemImageDirection, kMDItemSpeed, kMDItemCity, kMDItemStateOrProvince, kMDItemCountry,
            kMDItemNumberOfPages, kMDItemPublishers, kMDItemLanguages
        ].compactMap { $0 }
        guard let found = MDItemCopyAttributes(item, names as CFArray) as? [String: Any] else { return }

        var spotlight: Values = [:]
        func number(_ key: CFString?) -> Double? {
            key.flatMap { found[$0 as String] as? NSNumber }?.doubleValue
        }
        func text(_ key: CFString?) -> FileMetadataValue? {
            guard let value = key.flatMap({ found[$0 as String] }) else { return nil }
            if let list = value as? [String] {
                return FileMetadataValue(text: list.filter { !$0.isEmpty }.joined(separator: ", "))
            }
            return FileMetadataValue(text: value as? String)
        }
        func date(_ key: CFString?) -> FileMetadataValue? {
            key.flatMap { found[$0 as String] as? Date }.map { FileMetadataValue(date: $0) }
        }

        spotlight[.title] = text(kMDItemTitle)
        spotlight[.contentCreated] = date(kMDItemContentCreationDate)
        spotlight[.dateAdded] = date(kMDItemDateAdded)
        spotlight[.lastOpened] = date(kMDItemLastUsedDate)
        spotlight[.comment] = text(kMDItemFinderComment)
        spotlight[.itemDescription] = text(kMDItemDescription)
        spotlight[.keywords] = text(kMDItemKeywords)
        if let rating = number(kMDItemStarRating), (0.5...5).contains(rating) {
            spotlight[.rating] = FileMetadataValue(rating, text: String(repeating: "★", count: Int(rating.rounded())))
        }
        spotlight[.whereFrom] = text(kMDItemWhereFroms)
        spotlight[.version] = text(kMDItemVersion)
        spotlight[.copyright] = text(kMDItemCopyright)
        if let width = number(kMDItemPixelWidth), let height = number(kMDItemPixelHeight) {
            setDimensions(width, height, into: &spotlight)
        }
        if let duration = number(kMDItemDurationSeconds) {
            spotlight[.duration] = FileMetadataValue(duration, text: MediaInfoFormatting.duration(duration))
        }
        spotlight[.cameraMake] = text(kMDItemAcquisitionMake)
        spotlight[.cameraModel] = text(kMDItemAcquisitionModel)
        // An image's "creator" is its EXIF Software; a document's is the app that made it
        if isImage {
            spotlight[.software] = text(kMDItemCreator)
        } else {
            spotlight[.software] = text(kMDItemEncodingApplications)
            spotlight[.creatorApp] = text(kMDItemCreator)
        }
        if let iso = number(kMDItemISOSpeed) {
            spotlight[.iso] = FileMetadataValue(iso, text: MediaInfoFormatting.integer(iso).flatMap(MediaInfoFormatting.iso))
        }
        if let aperture = number(kMDItemFNumber) {
            spotlight[.aperture] = FileMetadataValue(aperture, text: MediaInfoFormatting.aperture(aperture))
        }
        if let exposure = number(kMDItemExposureTimeSeconds) {
            spotlight[.shutterSpeed] = FileMetadataValue(exposure, text: MediaInfoFormatting.shutterSpeed(exposure))
        }
        if let focal = number(kMDItemFocalLength) {
            spotlight[.focalLength] = FileMetadataValue(focal, text: MediaInfoFormatting.focalLength(focal))
        }
        spotlight[.colorModel] = text(kMDItemColorSpace)
        spotlight[.colorProfile] = text(kMDItemProfileName)
        if let depth = number(kMDItemBitsPerSample), isImage {
            spotlight[.bitDepth] = FileMetadataValue(depth, text: String(format: "%.0f bits", depth))
        }
        if let hasAlpha = number(kMDItemHasAlphaChannel) {
            spotlight[.hasAlpha] = FileMetadataValue(text: hasAlpha != 0 ? "Yes" : "No")
        }
        spotlight[.videoBitRate] = number(kMDItemVideoBitRate).flatMap(bitRate)
        spotlight[.totalBitRate] = number(kMDItemTotalBitRate).flatMap(bitRate)
        spotlight[.audioBitRate] = number(kMDItemAudioBitRate).flatMap(bitRate)
        if let rate = number(kMDItemAudioSampleRate) { setSampleRate(rate, into: &spotlight) }
        if let channels = number(kMDItemAudioChannelCount) { setChannels(channels, into: &spotlight) }
        // "Authors" are the performers of audio and the photographers of images
        spotlight[.author] = text(kMDItemAuthors)
        spotlight[.artist] = values[.duration] != nil || spotlight[.duration] != nil || isImage ? text(kMDItemAuthors) : nil
        spotlight[.album] = text(kMDItemAlbum)
        spotlight[.genre] = text(kMDItemMusicalGenre)
        spotlight[.composer] = text(kMDItemComposer)
        if let track = number(kMDItemAudioTrackNumber), track > 0 {
            spotlight[.trackNumber] = FileMetadataValue(track, text: String(format: "%.0f", track))
        }
        if let year = number(kMDItemRecordingYear), year > 0 {
            spotlight[.year] = FileMetadataValue(year, text: String(format: "%.0f", year))
        }
        if let latitude = number(kMDItemLatitude), let longitude = number(kMDItemLongitude) {
            setLocation(latitude: latitude, longitude: longitude, into: &spotlight)
        }
        if let altitude = number(kMDItemAltitude) { setAltitude(altitude, into: &spotlight) }
        if let direction = number(kMDItemImageDirection), let text = MediaInfoFormatting.direction(direction) {
            spotlight[.imageDirection] = FileMetadataValue(direction, text: text)
        }
        if let speed = number(kMDItemSpeed) { setSpeed(speed, into: &spotlight) }
        spotlight[.city] = text(kMDItemCity)
        spotlight[.state] = text(kMDItemStateOrProvince)
        spotlight[.country] = text(kMDItemCountry)
        if let pages = number(kMDItemNumberOfPages) { setPageCount(pages, into: &spotlight) }
        spotlight[.publisher] = text(kMDItemPublishers)
        spotlight[.language] = text(kMDItemLanguages)

        values.merge(spotlight) { fromFile, _ in fromFile }
    }

    // MARK: - Shared formatting

    private static func setDimensions(_ width: Double, _ height: Double, into values: inout Values) {
        guard let columns = MediaInfoFormatting.integer(width.rounded()),
              let rows = MediaInfoFormatting.integer(height.rounded()), columns > 0, rows > 0 else { return }
        values[.dimensions] = FileMetadataValue(width * height, text: "\(columns) × \(rows)")
        values[.megapixels] = FileMetadataValue(width * height, text: String(format: "%.1f MP", width * height / 1_000_000))
        let orientation = columns == rows ? "Square" : (columns > rows ? "Landscape" : "Portrait")
        values[.orientation] = FileMetadataValue(text: orientation)
    }

    private static func setFocalLength35mm(_ focal: Double, into values: inout Values) {
        values[.focalLength35mm] = FileMetadataValue(
            focal, text: MediaInfoFormatting.integer(focal.rounded()).flatMap(MediaInfoFormatting.focalLength35mm))
    }

    private static func setLocation(latitude: Double, longitude: Double, into values: inout Values) {
        // Corrupt metadata can hold NaN or out-of-range coordinates
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return }
        let latitudeText = String(format: "%.5f° %@", abs(latitude), latitude < 0 ? "S" : "N")
        let longitudeText = String(format: "%.5f° %@", abs(longitude), longitude < 0 ? "W" : "E")
        values[.latitude] = FileMetadataValue(latitude, text: latitudeText)
        values[.longitude] = FileMetadataValue(longitude, text: longitudeText)
        values[.location] = FileMetadataValue(latitude, text: "\(latitudeText), \(longitudeText)")
    }

    private static func setAltitude(_ metres: Double, into values: inout Values) {
        values[.altitude] = FileMetadataValue(metres, text: String(format: "%.0f m", metres))
    }

    private static func setSpeed(_ kilometresPerHour: Double, into values: inout Values) {
        values[.gpsSpeed] = FileMetadataValue(kilometresPerHour, text: String(format: "%.1f km/h", kilometresPerHour))
    }

    private static func setSampleRate(_ hertz: Double, into values: inout Values) {
        values[.sampleRate] = FileMetadataValue(hertz, text: MediaInfoFormatting.sampleRate(hertz))
    }

    private static func setChannels(_ count: Double, into values: inout Values) {
        guard count > 0 else { return }
        let text = count == 1 ? "Mono" : (count == 2 ? "Stereo" : String(format: "%.0f", count))
        values[.audioChannels] = FileMetadataValue(count, text: text)
    }

    private static func setPageCount(_ count: Double, into values: inout Values) {
        guard count > 0 else { return }
        values[.pageCount] = FileMetadataValue(count, text: String(format: "%.0f", count))
    }

    private static func bitRate(_ bitsPerSecond: Double) -> FileMetadataValue? {
        guard bitsPerSecond > 0 else { return nil }
        let text = bitsPerSecond >= 1_000_000
            ? String(format: "%.1f Mbps", bitsPerSecond / 1_000_000)
            : String(format: "%.0f kbps", bitsPerSecond / 1000)
        return FileMetadataValue(bitsPerSecond, text: text)
    }
}
