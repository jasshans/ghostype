import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads the current pasteboard only when Ghostype is about to build a prompt.
///
/// Clipboard contents are highly sensitive and change outside Ghostype's control, so this service
/// never caches or publishes clipboard *text*. Image summaries contain only format, dimensions,
/// and filename. ImageIO reads image headers and properties without asking AppKit to decode a full
/// bitmap on the main thread. Summaries are memoized per `changeCount`; a new copy invalidates them.
/// The coordinator asks for a fresh, bounded description at generation time, and
/// `SuggestionRequestFactory` still owns the final prompt clipping policy.
@MainActor
final class ClipboardContextProvider: ClipboardContextProviding {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var currentChangeCount: Int { pasteboard.changeCount }

    func currentContext() -> String? {
        guard !Self.holdsSecret(pasteboard) else { return nil }
        if let text = normalizedText(pasteboard.string(forType: .string)) {
            return text
        }

        return imageContext()
    }

    /// A copied password must never become prompt context. Password managers follow the
    /// nspasteboard.org convention: they mark the secret concealed, and many also name themselves
    /// as its source. Either marker is enough.
    static func holdsSecret(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.types?.contains(concealedType) == true { return true }
        return SecureFieldDetector.isPasswordManager(pasteboard.string(forType: sourceType))
    }

    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

    private static let knownImageTypes: [(type: UTType, label: String)] = [
        (.png, "PNG"),
        (.jpeg, "JPEG"),
        (.tiff, "TIFF"),
        (.gif, "GIF"),
        (.heic, "HEIC")
    ]

    private func normalizedText(_ text: String?) -> String? {
        guard let text else {
            return nil
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        return trimmed
    }

    /// Image context is read as metadata rather than through `NSImage`, which may synchronously
    /// decode the full bitmap on this main-actor path. That decode can stall normal typing after a
    /// large image is copied. The result is memoized per copy, so ImageIO is consulted only once.
    private func imageContext() -> String? {
        let changeCount = pasteboard.changeCount
        if let cachedImageContext, cachedImageContext.changeCount == changeCount {
            return cachedImageContext.summary
        }

        let pasteboardTypes = Set(pasteboard.types ?? [])
        var summary: String?
        for (type, label) in Self.knownImageTypes {
            let pasteboardType = NSPasteboard.PasteboardType(type.identifier)
            guard pasteboardTypes.contains(pasteboardType),
                  let data = pasteboard.data(forType: pasteboardType)
            else {
                continue
            }
            summary = Self.imageSummary(for: data, format: label)
            break
        }
        if summary == nil {
            summary = imageFileContext()
        }

        cachedImageContext = (changeCount, summary)
        return summary
    }

    private var cachedImageContext: (changeCount: Int, summary: String?)?

    private func imageFileContext() -> String? {
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return nil
        }

        guard let imageURL = urls.first(where: isImageFile) else {
            return nil
        }

        let format = imageURL.pathExtension.isEmpty ? nil : imageURL.pathExtension.uppercased()
        let imageDescription = Self.imageSummary(for: imageURL, format: format)
        return "\(imageDescription): \(imageURL.lastPathComponent)"
    }

    private static func imageSummary(for data: Data, format: String?) -> String {
        imageSummary(format: format, dimensions: pixelDimensions(for: data))
    }

    private static func imageSummary(for url: URL, format: String?) -> String {
        imageSummary(format: format, dimensions: pixelDimensions(for: url))
    }

    private static func imageSummary(format: String?, dimensions: String?) -> String {
        let details = [format, dimensions].compactMap { $0 }
        guard !details.isEmpty else {
            return "Image file"
        }

        return "Image (\(details.joined(separator: ", ")))"
    }

    private static func pixelDimensions(for data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return pixelDimensions(from: source)
    }

    private static func pixelDimensions(for url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return pixelDimensions(from: source)
    }

    private static func pixelDimensions(from source: CGImageSource) -> String? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,
              height > 0
        else {
            return nil
        }

        return "\(width)x\(height) px"
    }

    private func isImageFile(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension)
        else {
            return false
        }

        return type.conforms(to: .image)
    }
}
