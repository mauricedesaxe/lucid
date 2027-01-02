import AppKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// One saved screenshot.
public struct LibraryItem: Identifiable, Equatable, Sendable {
    public var url: URL
    public var created: Date
    public var pixelSize: PixelSize?

    public var id: URL { url }
    public var name: String { url.deletingPathExtension().lastPathComponent }
}

/// The local folder Lucid saves screenshots to, and what it holds.
///
/// Everything stays on this Mac: the library reads and writes only its folder.
@MainActor
@Observable
public final class CaptureLibrary {
    public let folder: URL
    public private(set) var items: [LibraryItem] = []
    /// Per screenshot file name, goes up each time its marks are saved, so its thumbnail alone redraws with them.
    private var marksRevisions: [String: Int] = [:]

    private let fileManager: FileManager

    /// ~/Pictures/Lucid.
    public static var defaultFolder: URL {
        URL.picturesDirectory.appending(path: "Lucid", directoryHint: .isDirectory)
    }

    public init(folder: URL = CaptureLibrary.defaultFolder, fileManager: FileManager = .default) {
        self.folder = folder
        self.fileManager = fileManager
        reload()
    }

    /// Reads the folder again, newest first.
    public func reload() {
        let keys: [URLResourceKey] = [.creationDateKey]
        let urls =
            (try? fileManager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        items =
            urls
            .filter { $0.pathExtension.lowercased() == "png" }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return LibraryItem(
                    url: url, created: values?.creationDate ?? .distantPast, pixelSize: Self.pixelSize(of: url))
            }
            .sorted(by: Self.newestFirst)
    }

    private static func newestFirst(_ a: LibraryItem, _ b: LibraryItem) -> Bool {
        (a.created, a.name) > (b.created, b.name)
    }

    /// Saves `image` as a PNG at its full pixel size, recording `scale` as its resolution so Retina shots
    /// open at their true point size. Returns the new item.
    @discardableResult
    public func save(_ image: CGImage, scale: CGFloat, at date: Date = .now) throws -> LibraryItem {
        try write(image, scale: scale, to: nextFileURL(for: date), created: date)
    }

    /// Saves a styled copy beside `original` as "<name> styled.png", leaving the original untouched.
    @discardableResult
    public func saveStyled(_ still: StyledStill, from original: LibraryItem, at date: Date = .now) throws -> LibraryItem
    {
        try write(still.image, scale: still.scale, to: nextFileURL(base: original.name + " styled"), created: date)
    }

    private func write(_ image: CGImage, scale: CGFloat, to url: URL, created date: Date) throws -> LibraryItem {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appending(path: ".\(UUID().uuidString).png")
        guard
            let destination = CGImageDestinationCreateWithURL(
                staging as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            throw LibraryError.cannotWrite(url)
        }
        let dpi = 72 * scale
        let properties: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? fileManager.removeItem(at: staging)
            throw LibraryError.cannotWrite(url)
        }
        try fileManager.moveItem(at: staging, to: url)
        let item = LibraryItem(url: url, created: date, pixelSize: PixelSize(width: image.width, height: image.height))
        items.append(item)
        items.sort(by: Self.newestFirst)
        return item
    }

    /// "Lucid 2027-01-01 at 17.05.03.png", with " 2", " 3"… when a shot in the same second exists.
    public func nextFileURL(for date: Date) -> URL {
        nextFileURL(base: "Lucid " + Self.nameFormat.format(date))
    }

    /// "<base>.png", or "<base> 2.png", "<base> 3.png"… when that name is taken.
    func nextFileURL(base: String) -> URL {
        var url = folder.appending(path: base + ".png")
        var counter = 2
        while fileManager.fileExists(atPath: url.path) {
            url = folder.appending(path: "\(base) \(counter).png")
            counter += 1
        }
        return url
    }

    /// Saves the marks beside the screenshot.
    public func saveAnnotations(_ annotations: StillAnnotations, for item: LibraryItem) throws {
        try annotations.write(for: item.url)
        marksRevisions[item.url.lastPathComponent, default: 0] += 1
    }

    /// How many times this screenshot's marks were saved since the library opened.
    public func marksRevision(for item: LibraryItem) -> Int {
        marksRevisions[item.url.lastPathComponent] ?? 0
    }

    /// Moves the file to the Trash, so a mistaken delete can be undone in Finder. Returns where it went.
    @discardableResult
    public func delete(_ item: LibraryItem) throws -> URL? {
        var trashed: NSURL?
        try fileManager.trashItem(at: item.url, resultingItemURL: &trashed)
        items.removeAll { $0.url == item.url }
        // Its marks go with it, so a later screenshot of the same name never picks them up.
        let marks = StillAnnotations.url(for: item.url)
        if fileManager.fileExists(atPath: marks.path) { try fileManager.trashItem(at: marks, resultingItemURL: nil) }
        return trashed as URL?
    }

    /// Puts the image on the pasteboard, as PNG data and as the file, so it pastes into editors and Finder.
    /// A screenshot with marks is copied with them burned in, as PNG data only: the file itself is the unmasked
    /// original.
    public func copy(_ item: LibraryItem, to pasteboard: NSPasteboard = .general) throws {
        if let marks = try StillAnnotations.read(for: item.url)?.marks, !marks.isEmpty {
            let (redacted, scale) = try StillMarkRenderer.redacted(at: item.url)
            guard let data = StillRenderer.pngData(redacted, scale: scale) else {
                throw LibraryError.cannotCopy(item.url)
            }
            copy(png: data, to: pasteboard)
            return
        }
        let data = try Data(contentsOf: item.url)
        copy(png: data, file: item.url, to: pasteboard)
    }

    /// Puts PNG bytes on the pasteboard, with the file they were saved to when there is one.
    public func copy(png data: Data, file: URL? = nil, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        let entry = NSPasteboardItem()
        entry.setData(data, forType: .png)
        if let file { entry.setString(file.absoluteString, forType: .fileURL) }
        pasteboard.writeObjects([entry])
    }

    public func revealInFinder(_ item: LibraryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    public func revealFolder() {
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    static func pixelSize(of url: URL) -> PixelSize? {
        guard
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return PixelSize(width: width, height: height)
    }

    static let nameFormat = Date.VerbatimFormatStyle(
        format:
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) at \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )
}

public enum LibraryError: LocalizedError, Equatable {
    case cannotWrite(URL)
    case cannotCopy(URL)

    public var errorDescription: String? {
        switch self {
        case .cannotWrite(let url): "Lucid could not save \(url.lastPathComponent)."
        case .cannotCopy(let url): "Lucid could not copy \(url.lastPathComponent)."
        }
    }
}
