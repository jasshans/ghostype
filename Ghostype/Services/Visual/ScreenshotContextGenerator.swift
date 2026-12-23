import CoreGraphics
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

/// File overview:
/// Converts the focused input's window or surrounding crop into OCR text for prompt injection.
/// The pipeline is: focused snapshot -> screenshot -> Apple OCR -> cleanup/selection -> bounded
/// visible-context excerpt.
///
/// Keeping capture and OCR cleanup at this boundary gives the suggestion coordinator a small
/// plain-text value instead of exposing raw screenshots or OCR implementation details.

enum ScreenshotContextGenerationError: LocalizedError {
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .failed(let message):
            return message
        }
    }
}

/// Async seam for field-scoped refresh tests; implementations own capture/OCR, not scheduling.
@MainActor
protocol ScreenshotContextGenerating {
    func generateContext(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration?,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> VisualContextExcerpt
}

@MainActor
final class ScreenshotContextGenerator: ScreenshotContextGenerating {
    private enum ContextSource: String {
        case appText = "app_text"
        case ocrFallback = "ocr_fallback"
    }

    private struct AppTextExcerpt {
        let identity: FocusedInputIdentity
        let excerpt: VisualContextExcerpt
        var wasHeld = false
    }

    private let screenshotService: any WindowScreenshotCapturing
    private let textExtractor: (any ScreenTextExtracting)?
    private let configuration: VisualContextConfiguration
    private let appTextReader: (any AppTextReading)?
    private let readsAppText: () -> Bool
    /// The last excerpt read from an app, for a busy moment in the same field (see `heldAppText`).
    private var lastAppText: AppTextExcerpt?

    /// Recent OCR extractions keyed by a pixel hash of the captured crop outside the focused field,
    /// so refocusing a window whose content has not changed, or typing into a field while the rest
    /// of the window stays put, skips the Vision pass (the dominant cost of this pipeline).
    /// Only the raw extraction is cached: hygiene and bounding still rerun against the live field
    /// text below, so a cache hit stays byte-identical to re-OCRing identical pixels. Bounded to a
    /// few entries so alt-tabbing between two or three windows keeps hitting.
    private var extractionCache: [CachedExtraction] = []

    /// One bounded cache entry couples pixels and capture policy to their OCR result.
    /// The generator owns it until eviction; live-field hygiene is never cached here.
    private struct CachedExtraction {
        let hash: UInt64
        let configuration: VisualContextConfiguration
        let extracted: ExtractedScreenText
    }
    /// Room for the pictures of two chats, or for four windows.
    private static let extractionCacheLimit = 6
    /// Pictures read next to an app's own text, nearest to the field first.
    private static let pictureLimit = 3

    init(
        screenshotService: (any WindowScreenshotCapturing)? = nil,
        textExtractor: (any ScreenTextExtracting)? = nil,
        configuration: VisualContextConfiguration? = nil,
        appTextReader: (any AppTextReading)? = nil,
        readsAppText: @escaping () -> Bool = { SpeedSettings.isReadAppTextEnabled(.standard) }
    ) {
        self.appTextReader = appTextReader
        self.readsAppText = readsAppText
        let actualConfig = configuration ?? .default
        self.screenshotService = screenshotService ?? WindowScreenshotService()
        self.textExtractor = textExtractor
        self.configuration = actualConfig
    }

    /// Captures according to the selected engine's privacy profile and returns bounded text.
    /// An override lives only for this call; switching engines cannot reuse a mutable configuration.
    func generateContext(
        for context: FocusedInputSnapshot,
        configuration override: VisualContextConfiguration? = nil,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)? = nil
    ) async throws -> VisualContextExcerpt {
        let configuration = override ?? self.configuration
        if let excerpt = try await appTextExcerpt(for: context, configuration: configuration, onStatusChange: onStatusChange) {
            return excerpt
        }
        let screenshot = try await captureScreenshot(for: context, configuration: configuration, onStatusChange: onStatusChange)
        try Task.checkCancellation()

        onStatusChange?(.extractingText)

        let fieldPixels = screenshot.fieldRegion?.pixelRect(width: screenshot.image.width, height: screenshot.image.height)
        let pixelHash = await Task.detached(priority: .utility) {
            Self.pixelHash(of: screenshot.image, excluding: fieldPixels)
        }.value
        try Task.checkCancellation()
        if let pixelHash, let cached = cachedExtraction(for: pixelHash, configuration: configuration) {
            return try await finishedExcerpt(
                from: cached, context: context, screenshot: screenshot, configuration: configuration, reusedExtraction: true
            )
        }

        let extracted: ExtractedScreenText
        do {
            extracted = try await extractor(for: configuration).extractText(from: screenshot.image)
            try Task.checkCancellation()
        } catch ScreenTextExtractionError.noRecognizedText {
            guard let windowTitle = screenshot.windowTitle else {
                throw ScreenshotContextGenerationError.unavailable(
                    "The screenshot did not contain enough visible text to build prompt context."
                )
            }

            let normalizedTitle = normalizeRecognizedText(windowTitle, configuration: configuration)
            guard hasMeaningfulSignal(normalizedTitle, configuration: configuration)
            else {
                throw ScreenshotContextGenerationError.unavailable(
                    "The screenshot did not contain enough visible text to build prompt context."
                )
            }

            let finalTitleContext = boundedSummaryText(normalizedTitle, configuration: configuration)
            GhostypeLogger.app.debug(
                "Visual context ready source=\(ContextSource.ocrFallback.rawValue) chars=\(finalTitleContext.count)"
            )
            return VisualContextExcerpt(text: finalTitleContext)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ScreenTextExtractionError {
            throw ScreenshotContextGenerationError.unavailable(error.localizedDescription)
        } catch {
            throw ScreenshotContextGenerationError.failed(error.localizedDescription)
        }

        storeExtraction(extracted, for: pixelHash, configuration: configuration)
        return try await finishedExcerpt(
            from: extracted, context: context, screenshot: screenshot, configuration: configuration, reusedExtraction: false
        )
    }

    /// The excerpt from the app's own text, or nil when a screenshot is needed: the reader is off, or
    /// the app publishes too little around the field.
    private func appTextExcerpt(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> VisualContextExcerpt? {
        guard let appTextReader, configuration.capturesEntireWindow, readsAppText() else { return nil }
        onStatusChange?(.extractingText)
        let started = ProcessInfo.processInfo.systemUptime
        let window = await appTextReader.readAroundFocus(processIdentifier: context.processIdentifier)
        try Task.checkCancellation()
        if window?.isComplete != true, let held = heldAppText(for: context) { return held }
        guard var window else { return nil }
        // The draft reaches the prompt on its own, so it is neither context nor a sign of a good read.
        if let field = WindowScreenshotService.fieldRegion(of: context, in: window.frame) {
            window.lines = field.excluding(window.lines)
        }
        let focusBounds = WindowScreenshotService.focusBounds(of: context, in: window.frame)
        guard window.isUsable(focusBounds: focusBounds) else { return nil }
        try await readPictures(in: &window, context: context, focusBounds: focusBounds, configuration: configuration)
        let text = try await selectedText(
            from: window.lines, context: context, focusBounds: focusBounds, configuration: configuration, isRecognized: false
        )
        guard hasMeaningfulSignal(text, configuration: configuration) else { return nil }
        GhostypeLogger.app.debug(
            "Visual context ready source=\(ContextSource.appText.rawValue) chars=\(text.count)",
            metadata: ["read_ms": .stringConvertible(Int((ProcessInfo.processInfo.systemUptime - started) * 1000))]
        )
        let excerpt = VisualContextExcerpt(text: text)
        lastAppText = AppTextExcerpt(identity: context.identity, excerpt: excerpt)
        return excerpt
    }

    /// Adds the text inside the pictures near the field: a product photo, a screenshot someone sent.
    /// Best effort: without it the app's own text is still a good excerpt.
    private func readPictures(
        in window: inout AppWindowText, context: FocusedInputSnapshot, focusBounds: CGRect, configuration: VisualContextConfiguration
    ) async throws {
        let pictures = window.pictures
            .filter { $0.maxX > focusBounds.minX && $0.minX < focusBounds.maxX }
            .sorted { abs($0.midY - focusBounds.midY) < abs($1.midY - focusBounds.midY) }
            .prefix(Self.pictureLimit)
        guard !pictures.isEmpty,
              let image = try? await captureScreenshot(for: context, configuration: configuration, onStatusChange: nil).image
        else { return try Task.checkCancellation() }
        for picture in pictures {
            let pixels = CGRect(
                x: picture.minX * CGFloat(image.width), y: (1 - picture.maxY) * CGFloat(image.height),
                width: picture.width * CGFloat(image.width), height: picture.height * CGFloat(image.height)
            ).integral
            guard let crop = await Task.detached(priority: .utility, operation: { Self.copy(pixels, of: image) }).value else { continue }
            let recognized = try await pictureLines(crop, configuration: configuration)
            // Text over a picture, such as a caption, may be published as well.
            let known = window.lines.compactMap(\.boundingBox)
            window.insert(recognized.compactMap { line in
                let box = line.boundingBox.map {
                    CGRect(x: picture.minX + $0.minX * picture.width, y: picture.minY + $0.minY * picture.height,
                           width: $0.width * picture.width, height: $0.height * picture.height)
                } ?? picture
                let text = OCRTextHygiene.clean(lines: [line], fieldText: "", maxChars: 200)
                guard !text.isEmpty, !known.contains(where: { $0.contains(CGPoint(x: box.midX, y: box.midY)) }) else { return nil }
                return .init(text: text, confidence: line.confidence, boundingBox: box)
            }, from: picture)
        }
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

    /// Reads each picture once: a photo without text is remembered as well.
    private func pictureLines(_ picture: CGImage, configuration: VisualContextConfiguration) async throws -> [OCRTextHygiene.OCRLine] {
        let hash = await Task.detached(priority: .utility) { Self.pixelHash(of: picture, excluding: nil) }.value
        try Task.checkCancellation()
        if let hash, let cached = cachedExtraction(for: hash, configuration: configuration) { return cached.lines }
        do {
            let extracted = try await extractor(for: configuration).extractText(from: picture)
            storeExtraction(extracted, for: hash, configuration: configuration)
            return extracted.lines
        } catch ScreenTextExtractionError.noRecognizedText {
            storeExtraction(ExtractedScreenText(text: "", lineCount: 0), for: hash, configuration: configuration)
            return []
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return []
        }
    }

    private func extractor(for configuration: VisualContextConfiguration) -> any ScreenTextExtracting {
        textExtractor ?? ScreenTextExtractor(
            maxImageDimension: configuration.maxImageDimension, maxRecognizedCharacters: configuration.maxRecognizedCharacters
        )
    }

    /// The previous excerpt, once, when the app was too busy to answer in time. A screenshot of the same
    /// screen breaks its lines elsewhere, which would count as a new screen and restart the context
    /// twice. Only with a draft long enough to tell two chats apart, as in `SuggestionCoordinator`.
    private func heldAppText(for context: FocusedInputSnapshot) -> VisualContextExcerpt? {
        guard let last = lastAppText, !last.wasHeld, last.identity == context.identity,
              context.precedingText.count >= 12 else { return nil }
        lastAppText?.wasHeld = true
        return last.excerpt
    }

    /// Hygiene, normalization, bounding, and the meaningful-signal gate, shared by the fresh and
    /// cache-hit paths so a hit stays byte-identical to re-OCRing the same pixels. The field-text
    /// stripping in particular must rerun per call: the cached extraction may have been taken when
    /// the user's own typed text differed.
    private func finishedExcerpt(
        from extracted: ExtractedScreenText,
        context: FocusedInputSnapshot,
        screenshot: CapturedWindowScreenshot,
        configuration: VisualContextConfiguration,
        reusedExtraction: Bool
    ) async throws -> VisualContextExcerpt {
        // The focused field's own lines go first, by position: its text is already the caret prefix,
        // and the screenshot usually shows a keystroke or two more than the snapshot it is compared
        // with, so the text-based echo strip below misses exactly the line being typed. On a cache
        // hit the stale typed text sits inside the same region and is dropped the same way. In a
        // long document the region is only the caret's line (see `FocusedFieldScreenRegion`).
        let lines = screenshot.fieldRegion?.excluding(extracted.lines) ?? extracted.lines
        let droppedFieldLineCount = extracted.lines.count - lines.count
        let finalContextText = try await selectedText(
            from: lines, context: context, focusBounds: screenshot.focusBounds, configuration: configuration
        )

        if GhostypeDebugOptions.isEnabled {
            saveDebugScreenshot(
                screenshot.image,
                text: extracted.text,
                name: sanitizedDebugName(from: context.applicationName)
            )
        }

        guard hasMeaningfulSignal(finalContextText, configuration: configuration) else {
            throw ScreenshotContextGenerationError.unavailable(
                "The screenshot did not contain enough visible text to build prompt context."
            )
        }

        GhostypeLogger.app.debug(
            "Visual context ready source=\(ContextSource.ocrFallback.rawValue) chars=\(finalContextText.count)",
            metadata: [
                "ocr": .string(reusedExtraction ? "cached" : "fresh"),
                "field_lines_dropped": .stringConvertible(droppedFieldLineCount)
            ]
        )

        return VisualContextExcerpt(text: finalContextText)
    }

    /// The part of `lines` the prompt gets, from either source.
    private func selectedText(
        from lines: [OCRTextHygiene.OCRLine],
        context: FocusedInputSnapshot,
        focusBounds: CGRect?,
        configuration: VisualContextConfiguration,
        isRecognized: Bool = true
    ) async throws -> String {
        // Filter OCR corruption (garbled / symbol-noise / digit-substituted lines) and strip any
        // line that merely echoes the user's own field text, then sanitize for prompt-injection
        // safety. No model summarization: a base model conditions fine on cleaned raw context, and
        // the old summary step cost an extra generation per refresh and could hallucinate.
        let normalizedText = await Task.detached(priority: .utility) {
            let cleanedOCR = configuration.capturesEntireWindow ? VisualContextExcerptSelector.select(
                lines: lines,
                fieldText: context.precedingText + " " + context.trailingText,
                focusBounds: focusBounds,
                maxCharacters: configuration.maxSummaryCharacters,
                maxTokens: configuration.maxSummaryTokens,
                isRecognized: isRecognized
            ) : OCRTextHygiene.clean(
                lines: lines,
                fieldText: context.precedingText + " " + context.trailingText,
                maxChars: configuration.maxRecognizedCharacters
            )
            return configuration.capturesEntireWindow
                ? PromptContextSanitizer.sanitize(cleanedOCR, maxCharacters: configuration.maxRecognizedCharacters)
                : PromptContextSanitizer.sanitizeOCR(cleanedOCR, maxCharacters: configuration.maxRecognizedCharacters)
        }.value
        try Task.checkCancellation()
        return boundedSummaryText(normalizedText, configuration: configuration)
    }

    // MARK: - Extraction cache

    /// FNV-1a over a strided sample of the image bytes, mixed with the dimensions. Sampling every
    /// 16th byte keeps the hash sub-millisecond on Retina crops while still touching every row;
    /// any real content change moves enough antialiased pixels that a stride collision is
    /// vanishingly unlikely, and the worst case of one is reusing OCR text for a window whose
    /// pixels barely changed. `nil` (no readable backing data) simply disables caching.
    ///
    /// `excluded` is the focused field (see `FocusedFieldScreenRegion`): its pixels change with
    /// every keystroke while its text never reaches the excerpt, so skipping them lets a recapture
    /// whose only change is the user's typing hit the cache. The rectangle itself is mixed in, so
    /// the cached lines are always judged against the same field geometry they were recognized with.
    nonisolated private static func pixelHash(
        of image: CGImage,
        excluding excluded: FocusedFieldScreenRegion.PixelRect?
    ) -> UInt64? {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else {
            return nil
        }

        let length = CFDataGetLength(data)
        let bytesPerRow = image.bytesPerRow
        let bytesPerPixel = max(image.bitsPerPixel / 8, 1)
        let prime: UInt64 = 0x0000_0100_0000_01B3
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var index = 0
        // 17, not 16: with 4-byte pixels a multiple-of-4 stride lands on the same color channel
        // forever, so a chroma-only change (e.g. a theme toggle with unchanged luminance) could
        // hash identically. A stride coprime with the pixel size cycles through all four channels.
        while index < length {
            if let excluded, bytesPerRow > 0,
               excluded.rows.contains(index / bytesPerRow),
               excluded.columns.contains((index % bytesPerRow) / bytesPerPixel) {
                index += 17
                continue
            }
            hash = (hash ^ UInt64(bytes[index])) &* prime
            index += 17
        }
        hash = (hash ^ UInt64(image.width)) &* prime
        hash = (hash ^ UInt64(image.height)) &* prime
        if let excluded {
            for edge in [excluded.rows.lowerBound, excluded.rows.upperBound,
                         excluded.columns.lowerBound, excluded.columns.upperBound] {
                hash = (hash ^ UInt64(edge)) &* prime
            }
        }
        return hash
    }

    private func cachedExtraction(for hash: UInt64, configuration: VisualContextConfiguration) -> ExtractedScreenText? {
        extractionCache.first(where: { $0.hash == hash && $0.configuration == configuration })?.extracted
    }

    private func storeExtraction(_ extracted: ExtractedScreenText, for hash: UInt64?, configuration: VisualContextConfiguration) {
        guard let hash else {
            return
        }

        extractionCache.removeAll { $0.hash == hash }
        extractionCache.append(CachedExtraction(hash: hash, configuration: configuration, extracted: extracted))
        if extractionCache.count > Self.extractionCacheLimit {
            extractionCache.removeFirst(extractionCache.count - Self.extractionCacheLimit)
        }
    }

    private func captureScreenshot(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> CapturedWindowScreenshot {
        onStatusChange?(.capturing)
        do {
            return try await screenshotService.captureSnapshot(
                around: context,
                snapshotDimension: configuration.snapshotDimension,
                capturesEntireWindow: configuration.capturesEntireWindow
            )
        } catch let error as WindowScreenshotError {
            throw ScreenshotContextGenerationError.unavailable(error.localizedDescription)
        } catch {
            throw ScreenshotContextGenerationError.failed(error.localizedDescription)
        }
    }

    /// OCR is noisy by nature. We normalize line whitespace, strip short-token noise from UI
    /// chrome, and keep only a bounded excerpt so the prompt receives meaningful text.
    private func normalizeRecognizedText(_ rawText: String, configuration: VisualContextConfiguration) -> String {
        PromptContextSanitizer.sanitizeOCR(
            rawText,
            maxCharacters: configuration.maxRecognizedCharacters
        )
    }

    /// Applies the final prompt-injection budget after OCR cleanup.
    ///
    /// `maxRecognizedCharacters` bounds OCR cleanup input. This separate cap protects the
    /// autocomplete prompt from a verbose recognized-text result.
    private func boundedSummaryText(_ text: String, configuration: VisualContextConfiguration) -> String {
        PromptContextSanitizer.sanitize(
            text,
            maxCharacters: configuration.maxSummaryCharacters
        )
    }

    /// We reject OCR text that is mostly punctuation or numeric noise because that would hurt
    /// the completion prompt more than help it.
    private func hasMeaningfulSignal(_ text: String, configuration: VisualContextConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= configuration.minRecognizedCharacterCount else {
            return false
        }

        let letterCount = trimmed.unicodeScalars.filter(CharacterSet.letters.contains).count
        return letterCount >= 4
    }

    /// Maximum number of debug capture pairs (png + txt) kept per application folder.
    private static let maxDebugCapturesPerApp = 20

    private func saveDebugScreenshot(_ image: CGImage, text: String, name: String) {
        guard let desktopURL = FileManager.default.urls(
            for: .desktopDirectory,
            in: .userDomainMask
        ).first else {
            return
        }

        let appFolderURL = desktopURL
            .appendingPathComponent("ghostype-debug-screenshots")
            .appendingPathComponent(name)
        SecureFileUtilities.createSecureDirectory(at: appFolderURL)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, yyyy 'at' h.mm.ss.SSS a"
        let timestamp = formatter.string(from: Date())

        let fileURL = appFolderURL.appendingPathComponent("\(timestamp).png")
        let textURL = appFolderURL.appendingPathComponent("\(timestamp).txt")

        if let dest = CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) {
            CGImageDestinationAddImage(dest, image, nil)
            if CGImageDestinationFinalize(dest) {
                SecureFileUtilities.setOwnerOnlyFilePermissions(url: fileURL)
                try? SecureFileUtilities.secureWrite(text, to: textURL)
                evictOldDebugCaptures(in: appFolderURL)
            }
        }
    }

    /// Keeps only the newest `maxDebugCapturesPerApp` png+txt pairs per app folder,
    /// deleting the oldest files first (by creation date).
    private func evictOldDebugCaptures(in folderURL: URL) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return
        }

        let pngFiles = contents
            .filter { $0.pathExtension == "png" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return lhsDate < rhsDate
            }

        let overflow = pngFiles.count - Self.maxDebugCapturesPerApp
        guard overflow > 0 else { return }

        for pngURL in pngFiles.prefix(overflow) {
            let txtURL = pngURL.deletingPathExtension().appendingPathExtension("txt")
            try? fm.removeItem(at: pngURL)
            try? fm.removeItem(at: txtURL)
        }
    }

    private func sanitizedDebugName(from rawName: String) -> String {
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let replacement = UnicodeScalar("_")
        let sanitizedScalars = rawName.unicodeScalars.map { scalar in
            allowedCharacters.contains(scalar) ? scalar : replacement
        }
        let sanitizedName = String(String.UnicodeScalarView(sanitizedScalars))
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return sanitizedName.isEmpty ? "unknown-app" : sanitizedName
    }
}
