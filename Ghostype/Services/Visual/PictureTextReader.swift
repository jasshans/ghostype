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

    // As in `RecentWindowMemory`: avoids the isolated-deinit back-deploy double-free.
    nonisolated deinit {}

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
            result.append(Self.withRows(Self.withLabels(recognized.compactMap { line in
                let box = line.boundingBox.map {
                    CGRect(x: picture.minX + $0.minX * picture.width, y: picture.minY + $0.minY * picture.height,
                           width: $0.width * picture.width, height: $0.height * picture.height)
                } ?? picture
                let text = OCRTextHygiene.clean(lines: [line], fieldText: "", maxChars: 200)
                guard !text.isEmpty, !published.contains(where: { $0.contains(CGPoint(x: box.midX, y: box.midY)) }) else { return nil }
                return .init(text: text, confidence: line.confidence, boundingBox: box)
            })))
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
            lines = try await extractor.extractText(from: picture).lines.map { Self.withCents(Self.withSeparators($0), in: picture) }
        } catch ScreenTextExtractionError.noRecognizedText {
            lines = []
        } catch {
            try Task.checkCancellation()
            return []
        }
        if let hash { known = Array((known + [(hash, lines)]).suffix(Self.cacheLimit)) }
        return lines
    }

    /// A big number with its label under it, "~80" over "conversations a day", is one fact. Read row by row,
    /// a line of such tiles gives all numbers first and then all labels. The label leads, as in a question
    /// about it: after "80 conversations a day" the model did not finish "how many conversations a day:".
    nonisolated private static func withLabels(_ lines: [OCRTextHygiene.OCRLine]) -> [OCRTextHygiene.OCRLine] {
        func letters(_ line: OCRTextHygiene.OCRLine) -> Int { line.text.filter(\.isLetter).count }
        func hasDigit(_ line: OCRTextHygiene.OCRLine) -> Bool { line.text.contains(where: \.isNumber) }
        var used = Set<Int>(), joined: [Int: String] = [:]
        for (index, number) in lines.enumerated() where hasDigit(number) && letters(number) <= 3 {
            guard let top = number.boundingBox, let label = lines.indices.first(where: { other in
                guard !used.contains(other), letters(lines[other]) >= 3, !hasDigit(lines[other]),
                      let under = lines[other].boundingBox else { return false }
                let gap = top.minY - under.maxY
                return gap > -top.height / 2 && gap < top.height * 1.5
                    && (abs(under.minX - top.minX) < 0.02 || abs(under.midX - top.midX) < 0.02)
            }) else { continue }
            used.insert(label)
            joined[index] = lines[label].text + ": " + number.text
        }
        return lines.indices.filter { !used.contains($0) }.map { index in
            let line = lines[index]
            return .init(text: joined[index] ?? line.text, confidence: line.confidence, boundingBox: line.boundingBox)
        }
    }

    /// The amounts to the right of a name in a table belong to it: "Income tax: -40.00 480.00".
    nonisolated private static func withRows(_ lines: [OCRTextHygiene.OCRLine]) -> [OCRTextHygiene.OCRLine] {
        func isAmount(_ line: OCRTextHygiene.OCRLine) -> Bool {
            line.text.contains(where: \.isNumber) && line.text.filter(\.isLetter).count <= 3
        }
        var rows: [Int: [Int]] = [:]
        for index in lines.indices where isAmount(lines[index]) {
            guard let amount = lines[index].boundingBox else { continue }
            // The nearest name to the left on the same height.
            let name = lines.indices.filter { other in
                guard !isAmount(lines[other]), let box = lines[other].boundingBox, box.maxX <= amount.minX else { return false }
                return abs(box.midY - amount.midY) < min(box.height, amount.height) / 2
            }.max { lines[$0].boundingBox!.maxX < lines[$1].boundingBox!.maxX }
            if let name { rows[name, default: []].append(index) }
        }
        let used = Set(rows.values.joined())
        return lines.indices.filter { !used.contains($0) }.map { index in
            let line = lines[index]
            guard let amounts = rows[index]?.sorted(by: { lines[$0].boundingBox!.minX < lines[$1].boundingBox!.minX }) else { return line }
            let text = line.text + ": " + amounts.map { lines[$0].text }.joined(separator: " ")
            return .init(text: text, confidence: line.confidence, boundingBox: line.boundingBox)
        }
    }

    /// A comma in print is easily read as a dot: "$136.275.50" for "$136,275.50".
    nonisolated private static func withSeparators(_ line: OCRTextHygiene.OCRLine) -> OCRTextHygiene.OCRLine {
        let text = line.text.replacing(/\d[\d.,]*(\s\d\d\b)?/) { number -> String in
            let number = number.output.0
            guard let parts = number.wholeMatch(of: /(\d{1,3})[.,](\d{3})([.,])\s?(\d\d)/)?.output,
                  parts.3 == "." || !number.contains(" ") else { return String(number) }
            return "\(parts.1)\(parts.3 == "." ? "," : ".")\(parts.2)\(parts.3)\(parts.4)"
        }
        return .init(text: text, confidence: line.confidence, boundingBox: line.boundingBox)
    }

    /// Shops print the cents small and raised, which is read as "$14999". The last digit then has nothing
    /// in the lower part of the line, unlike the one of a real "$14999".
    nonisolated private static func withCents(_ line: OCRTextHygiene.OCRLine, in picture: CGImage) -> OCRTextHygiene.OCRLine {
        let text = line.text.trimmingCharacters(in: .whitespaces)
        guard let box = line.boundingBox, text.wholeMatch(of: /\p{Sc}\s?\d{3,}/) != nil else { return line }
        let width = box.width * CGFloat(picture.width), height = box.height * CGFloat(picture.height)
        let left = box.minX * CGFloat(picture.width), top = (1 - box.maxY) * CGFloat(picture.height)
        let digit = CGRect(
            x: left + width * (1 - 1 / CGFloat(text.count)), y: top + height * 0.65,
            width: width / CGFloat(text.count), height: height * 0.2
        ).integral
        guard let crop = picture.cropping(to: digit), let context = CGContext(
            data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: crop.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return line }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        guard let data = context.data else { return line }
        let pixels = UnsafeRawBufferPointer(start: data, count: crop.width * crop.height)
        guard let darkest = pixels.min(), let brightest = pixels.max(), brightest - darkest < 60 else { return line }
        return .init(text: "\(text.dropLast(2)).\(text.suffix(2))", confidence: line.confidence, boundingBox: box)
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
