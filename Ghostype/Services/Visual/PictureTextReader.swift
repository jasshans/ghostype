import CoreGraphics
import Foundation

/// File overview:
/// Reads the words inside pictures: a product photo, a screenshot someone sent. Apps publish no text
/// for them (see `AppTextReader`), so the window is captured once and only the pictures are recognized.
/// Each picture is read once and then known by its pixels, a photo without words included.
@MainActor
protocol PictureTextReading {
    /// The lines found in each of `pictures`, placed in `window`. Best effort: empty when capture fails.
    func lines(of pictures: [CGRect], in window: AppWindowText, processIdentifier: pid_t) async throws -> [[OCRTextHygiene.OCRLine]]
}

@MainActor
final class PictureTextReader: PictureTextReading {
    /// Pictures read at once.
    static let limit = 3
    private static let cacheLimit = 8

    private let capture: (_ processIdentifier: pid_t, _ frame: CGRect) async throws -> CGImage
    private let extractor: any ScreenTextExtracting
    private var known: [(hash: UInt64, lines: [OCRTextHygiene.OCRLine])] = []

    init(
        extractor: (any ScreenTextExtracting)? = nil,
        capture: @escaping (_ processIdentifier: pid_t, _ frame: CGRect) async throws -> CGImage = WindowScreenshotService.captureWindow
    ) {
        self.capture = capture
        self.extractor = extractor ?? ScreenTextExtractor(
            maxImageDimension: VisualContextConfiguration.local.maxImageDimension,
            maxRecognizedCharacters: VisualContextConfiguration.local.maxRecognizedCharacters
        )
    }

    func lines(of pictures: [CGRect], in window: AppWindowText, processIdentifier: pid_t) async throws -> [[OCRTextHygiene.OCRLine]] {
        guard !pictures.isEmpty, let image = try? await capture(processIdentifier, window.frame) else {
            try Task.checkCancellation()
            return []
        }
        // Text over a picture, such as a caption, may be published as well.
        let published = window.lines.compactMap(\.boundingBox)
        var result: [[OCRTextHygiene.OCRLine]] = []
        for picture in pictures.prefix(Self.limit) {
            let pixels = CGRect(
                x: picture.minX * CGFloat(image.width), y: (1 - picture.maxY) * CGFloat(image.height),
                width: picture.width * CGFloat(image.width), height: picture.height * CGFloat(image.height)
            ).integral
            let recognized = try await recognized(pixels, of: image)
            result.append(recognized.compactMap { line in
                let box = line.boundingBox.map {
                    CGRect(x: picture.minX + $0.minX * picture.width, y: picture.minY + $0.minY * picture.height,
                           width: $0.width * picture.width, height: $0.height * picture.height)
                } ?? picture
                let text = OCRTextHygiene.clean(lines: [line], fieldText: "", maxChars: 200)
                guard !text.isEmpty, !published.contains(where: { $0.contains(CGPoint(x: box.midX, y: box.midY)) }) else { return nil }
                return .init(text: text, confidence: line.confidence, boundingBox: box)
            })
        }
        return result
    }

    private func recognized(_ pixels: CGRect, of image: CGImage) async throws -> [OCRTextHygiene.OCRLine] {
        let (picture, hash) = await Task.detached(priority: .utility) {
            let picture = Self.copy(pixels, of: image)
            return (picture, picture.flatMap { ScreenshotContextGenerator.pixelHash(of: $0, excluding: nil) })
        }.value
        try Task.checkCancellation()
        guard let picture else { return [] }
        if let known = known.first(where: { $0.hash == hash }) { return known.lines }
        let lines: [OCRTextHygiene.OCRLine]
        do {
            lines = try await extractor.extractText(from: picture).lines
        } catch ScreenTextExtractionError.noRecognizedText {
            lines = []
        } catch {
            try Task.checkCancellation()
            return []
        }
        if let hash { known = Array((known + [(hash, lines)]).suffix(Self.cacheLimit)) }
        return lines
    }

    /// Its own pixels: a cropped `CGImage` still points into the whole screenshot, whose hash changes with every key.
    nonisolated private static func copy(_ pixels: CGRect, of image: CGImage) -> CGImage? {
        guard let crop = image.cropping(to: pixels), let context = CGContext(
            data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return context.makeImage()
    }
}
