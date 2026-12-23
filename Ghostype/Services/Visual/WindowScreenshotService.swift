import AppKit
import CoreGraphics
import Foundation
import Logging
import ScreenCaptureKit

/// File overview:
/// Captures the focused window (local engines) or a field crop (endpoint) using ScreenCaptureKit.
/// This is the screenshot boundary for prompt augmentation: raw pixels enter here, and the rest
/// of the app never has to know about window discovery, crop math, or coordinate conversion APIs.
///
/// We use ScreenCaptureKit instead of deprecated Core Graphics screenshot APIs because the app
/// targets a modern macOS SDK where `CGWindowListCreateImage` is no longer available.

struct CapturedWindowScreenshot {
    let image: CGImage
    let windowTitle: String?
    var focusBounds: CGRect?
    /// Where the focused field itself sits in `image`, so its text and pixels can be kept out of
    /// screen context. Nil when the host reports no frame or the field lies outside the capture.
    var fieldRegion: FocusedFieldScreenRegion?
}

/// Test seam for screen capture.
///
/// ScreenCaptureKit is permissioned, asynchronous, and window-manager dependent. Keeping this
/// protocol narrow lets `ScreenshotContextGenerator` tests focus on context policy instead of
/// requiring a live macOS desktop capture.
protocol WindowScreenshotCapturing {
    func captureSnapshot(
        around context: FocusedInputSnapshot,
        snapshotDimension: Int,
        capturesEntireWindow: Bool
    ) async throws -> CapturedWindowScreenshot
}

enum WindowScreenshotError: LocalizedError {
    case screenRecordingPermissionMissing
    case noVisibleWindowForProcess(pid_t)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionMissing:
            return "Screen Recording permission is required to capture screenshot context."
        case let .noVisibleWindowForProcess(processIdentifier):
            return "No visible frontmost window was found for process \(processIdentifier)."
        case let .captureFailed(message):
            return "Unable to capture the frontmost window screenshot: \(message)"
        }
    }
}

struct WindowScreenshotService: WindowScreenshotCapturing {
    private enum CaptureMetrics {
        /// Extra horizontal context captured around the focused field. ScreenCaptureKit works in
        /// display points here, which map to physical pixels later through `backingScaleFactor`.
        static let horizontalPadding: CGFloat = 160

        /// Capture a taller band above the input so OCR can see nearby labels, messages, and
        /// surrounding page content instead of only the field chrome.
        static let verticalContextHeight: CGFloat = 800
    }

    /// Finds the most relevant visible window for the focused process and captures an expanded
    /// region above the focused input. The crop is expressed in global display points so the
    /// caller does not need to know anything about ScreenCaptureKit's capture coordinate system.
    func captureSnapshot(
        around context: FocusedInputSnapshot,
        snapshotDimension: Int,
        capturesEntireWindow: Bool = false
    ) async throws -> CapturedWindowScreenshot {
        let processIdentifier = pid_t(context.processIdentifier)

        guard CGPreflightScreenCaptureAccess() else {
            GhostypeLogger.app.warning("Screenshot blocked: Screen Recording permission missing")
            throw WindowScreenshotError.screenRecordingPermissionMissing
        }

        let shareableContent = try await currentShareableContent()
        try Task.checkCancellation()
        let caretCG = convertBetweenAppKitAndCG(rect: context.caretRect)
        let appWindows = shareableContent.windows.filter {
            $0.owningApplication?.processID == processIdentifier && $0.isOnScreen
        }
        // Front-most window under the caret, then front-most active, then any (see
        // `CaptureWindowSelector`): with two documents of one app open, the first active window in
        // ScreenCaptureKit's unordered list could be the background one.
        let selectedWindowID = CaptureWindowSelector.select(
            appWindows.map { .init(id: $0.windowID, frame: $0.frame, isActive: $0.isActive) },
            caret: CGPoint(x: caretCG.midX, y: caretCG.midY),
            frontToBack: Self.frontToBackWindowIDs(for: processIdentifier)
        )
        let matchingWindow = appWindows.first { $0.windowID == selectedWindowID }

        guard let matchingWindow else {
            GhostypeLogger.app.debug("No visible window for pid \(processIdentifier)")
            throw WindowScreenshotError.noVisibleWindowForProcess(processIdentifier)
        }
        let windowTitle = matchingWindow.title ?? "untitled"
        let windowWidth = Int(matchingWindow.frame.width)
        let windowHeight = Int(matchingWindow.frame.height)
        GhostypeLogger.app.trace("Capturing window: \(windowTitle) (\(windowWidth)x\(windowHeight))")

        let sourceRect = capturesEntireWindow ? matchingWindow.frame : snapshotRect(
            around: context,
            windowFrame: matchingWindow.frame,
            snapshotDimension: CGFloat(snapshotDimension)
        )
        guard !sourceRect.isEmpty, !sourceRect.isInfinite, !sourceRect.isNull else {
            throw WindowScreenshotError.captureFailed("The focused window has no captureable bounds.")
        }
        let outputScale = backingScaleFactor(for: sourceRect)

        let filter = SCContentFilter(desktopIndependentWindow: matchingWindow)
        let configuration = SCStreamConfiguration()

        let localSourceRect = CGRect(
            x: sourceRect.minX - matchingWindow.frame.minX,
            y: sourceRect.minY - matchingWindow.frame.minY,
            width: sourceRect.width,
            height: sourceRect.height
        )

        configuration.sourceRect = localSourceRect
        configuration.width = max(Int((localSourceRect.width * outputScale).rounded(.up)), 1)
        configuration.height = max(Int((localSourceRect.height * outputScale).rounded(.up)), 1)
        configuration.showsCursor = false

        let image = try await captureImage(filter: filter, configuration: configuration)
        try Task.checkCancellation()
        let focusBounds = Self.focusBounds(of: context, in: sourceRect)
        let fieldRegion = Self.fieldRegion(of: context, in: sourceRect)
        return CapturedWindowScreenshot(
            image: image,
            windowTitle: matchingWindow.title,
            focusBounds: focusBounds,
            fieldRegion: fieldRegion
        )
    }

    /// The whole window of an app that sits at `frame` (display points, top-left origin), also when
    /// another window now covers it.
    static func captureWindow(processIdentifier: pid_t, frame: CGRect) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else { throw WindowScreenshotError.screenRecordingPermissionMissing }
        let service = WindowScreenshotService()
        let content = try await service.currentShareableContent()
        try Task.checkCancellation()
        guard let window = content.windows.first(where: {
            $0.owningApplication?.processID == processIdentifier && frame.insetBy(dx: -4, dy: -4).contains($0.frame)
                && $0.frame.insetBy(dx: -4, dy: -4).contains(frame)
        }) else { throw WindowScreenshotError.noVisibleWindowForProcess(processIdentifier) }
        let scale = service.backingScaleFactor(for: window.frame)
        let configuration = SCStreamConfiguration()
        configuration.width = max(Int((window.frame.width * scale).rounded(.up)), 1)
        configuration.height = max(Int((window.frame.height * scale).rounded(.up)), 1)
        configuration.showsCursor = false
        return try await service.captureImage(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
    }

    /// The caret line, as wide as its field, in unit coordinates of `area` with the origin at the
    /// bottom left. `area` is in display points with a top-left origin, as AX and ScreenCaptureKit use.
    static func focusBounds(of context: FocusedInputSnapshot, in area: CGRect) -> CGRect {
        let height = NSScreen.primaryDisplayHeight
        let field = DisplayCoordinateConverter.flipped(context.inputFrameRect ?? context.caretRect, primaryDisplayHeight: height)
        let caret = DisplayCoordinateConverter.flipped(context.caretRect, primaryDisplayHeight: height)
        return CGRect(
            x: (field.minX - area.minX) / area.width,
            y: 1 - (caret.maxY - area.minY) / area.height,
            width: field.width / area.width,
            height: caret.height / area.height
        )
    }

    /// Where the field itself lies in `area`, given as for `focusBounds`. The element's own frame, not
    /// the widened `inputFrameRect`: widening reaches neighbouring labels and buttons that are screen
    /// context, not the user's text.
    static func fieldRegion(of context: FocusedInputSnapshot, in area: CGRect) -> FocusedFieldScreenRegion? {
        let height = NSScreen.primaryDisplayHeight
        return context.elementFrameRect.flatMap {
            FocusedFieldScreenRegion(
                fieldFrame: DisplayCoordinateConverter.flipped($0, primaryDisplayHeight: height),
                caretFrame: DisplayCoordinateConverter.flipped(context.caretRect, primaryDisplayHeight: height),
                captureRect: area,
                fieldTextIsComplete: !context.precedingTextMayBeTruncated && !context.trailingTextMayBeTruncated
            )
        }
    }

    /// The process's normal-layer on-screen window numbers, front-most first. ScreenCaptureKit's
    /// window list has no documented order; the window server's list (`CGWindowListCopyWindowInfo`,
    /// returned as a bridged CFArray of CFDictionary) is front to back. A failed or empty read
    /// yields `[]`, which makes the selector fall back to ScreenCaptureKit's list order.
    private static func frontToBackWindowIDs(for processIdentifier: pid_t) -> [CGWindowID] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { return nil }
            return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        }
    }

    private func snapshotRect(
        around context: FocusedInputSnapshot,
        windowFrame: CGRect,
        snapshotDimension: CGFloat
    ) -> CGRect {
        let targetHeight = min(CaptureMetrics.verticalContextHeight, windowFrame.height)
        let targetWidth: CGFloat
        let proposedX: CGFloat
        let proposedY: CGFloat

        if let inputFrameAppKit = context.inputFrameRect, !inputFrameAppKit.isEmpty {
            let inputFrameCG = convertBetweenAppKitAndCG(rect: inputFrameAppKit)
            targetWidth = min(
                inputFrameCG.width + (CaptureMetrics.horizontalPadding * 2),
                windowFrame.width
            )
            proposedX = inputFrameCG.minX - CaptureMetrics.horizontalPadding
            proposedY = inputFrameCG.minY - targetHeight
        } else {
            // Fall back to the caret if the input frame is completely unavailable.
            let caretRectCG = convertBetweenAppKitAndCG(rect: context.caretRect)
            targetWidth = min(
                snapshotDimension + (CaptureMetrics.horizontalPadding * 2),
                windowFrame.width
            )
            proposedX = caretRectCG.midX - (targetWidth / 2)
            proposedY = caretRectCG.minY - targetHeight
        }

        // Clamp within the window frame bounds so SCK does not fail or crop incorrectly.
        let clampedX = min(max(proposedX, windowFrame.minX), windowFrame.maxX - targetWidth)
        let clampedY = min(max(proposedY, windowFrame.minY), windowFrame.maxY - targetHeight)

        return CGRect(
            x: clampedX,
            y: clampedY,
            width: targetWidth,
            height: targetHeight
        ).integral
    }

    private func backingScaleFactor(for rect: CGRect) -> CGFloat {
        let appKitRect = convertBetweenAppKitAndCG(rect: rect)
        let midpoint = CGPoint(x: appKitRect.midX, y: appKitRect.midY)

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(midpoint) }) {
            return screen.backingScaleFactor
        }

        return NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func convertBetweenAppKitAndCG(rect: CGRect) -> CGRect {
        DisplayCoordinateConverter.flipped(rect, primaryDisplayHeight: NSScreen.primaryDisplayHeight)
    }

    /// Wraps ScreenCaptureKit's callback API so the rest of the app can use structured concurrency.
    private func currentShareableContent() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { continuation in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
                if let error {
                    continuation.resume(throwing: WindowScreenshotError.captureFailed(error.localizedDescription))
                    return
                }

                guard let content else {
                    continuation.resume(throwing: WindowScreenshotError.captureFailed("Shareable content was unavailable."))
                    return
                }

                continuation.resume(returning: content)
            }
        }
    }

    /// Captures one CGImage for the chosen window filter.
    private func captureImage(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                if let error {
                    continuation.resume(throwing: WindowScreenshotError.captureFailed(error.localizedDescription))
                    return
                }

                guard let image else {
                    continuation.resume(throwing: WindowScreenshotError.captureFailed("ScreenCaptureKit returned no image."))
                    return
                }

                continuation.resume(returning: image)
            }
        }
    }
}
