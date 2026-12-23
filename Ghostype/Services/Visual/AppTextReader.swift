import ApplicationServices
import Foundation

/// File overview:
/// Reads the text of a window straight from the app through Accessibility, as lines with their place in
/// the window. It answers in tens of milliseconds, exactly as written, where a screenshot plus text
/// recognition takes several times longer and misreads words. The result has the shape of OCR output,
/// so everything after it (ranking by distance from the field, hygiene, limits) is shared.
///
/// Many apps publish little or nothing here (canvas editors, some web views). `isUsable` tells the
/// caller when to take the screenshot instead.
nonisolated struct AppWindowText: Sendable {
    let title: String?
    /// The addresses of the web pages in the window, for the per-site rules.
    let urls: [String]
    /// Reading order; boxes are unit coordinates with the origin at the bottom left, like Vision's.
    var lines: [OCRTextHygiene.OCRLine]
    /// The window in display points with a top-left origin.
    let frame: CGRect
    /// The field in use sits in the lower half, as in a chat, so the last lines are the newest.
    var endsAtField = false
    /// False when time ran out first, so text may be missing.
    var isComplete = true
    /// Where the pictures are, in the same unit coordinates as `lines`. An app publishes no text for them.
    var pictures: [CGRect] = []

    /// The picture's lines go where the picture is: before the first line below it.
    mutating func insert(_ recognized: [OCRTextHygiene.OCRLine], from picture: CGRect) {
        let index = lines.firstIndex { line in
            line.boundingBox.map { $0.midY < picture.midY && $0.maxX > picture.minX && $0.minX < picture.maxX } ?? false
        }
        lines.insert(contentsOf: recognized, at: index ?? lines.count)
    }

    /// Enough text in the field's own column. A sidebar alone means the app does not publish the part
    /// the user is writing in, and a screenshot would show more.
    func isUsable(focusBounds: CGRect) -> Bool {
        let inColumn = lines.filter { line in
            line.boundingBox.map { $0.maxX > focusBounds.minX && $0.minX < focusBounds.maxX } ?? false
        }
        return inColumn.reduce(0) { $0 + $1.text.count } >= 200
    }
}

/// Test seam: a live Accessibility tree cannot exist in a unit test.
nonisolated protocol AppTextReading: Sendable {
    /// Text around the focused field, nearest first until time runs out.
    func readAroundFocus(processIdentifier: pid_t) async -> AppWindowText?
    /// Text of the app's focused window, from its middle outwards until time runs out.
    func readWindow(processIdentifier: pid_t) async -> AppWindowText?
}

nonisolated struct AppTextReader: AppTextReading {
    /// Off the main thread: a slow app must delay its own context, never the user's typing.
    private static let queue = DispatchQueue(label: "ghostype.app-text", qos: .userInitiated)
    /// Its own queue: the page just left must not hold up the text around the field now in use.
    private static let pageQueue = DispatchQueue(label: "ghostype.page-text", qos: .userInitiated)

    func readAroundFocus(processIdentifier: pid_t) async -> AppWindowText? {
        await read(processIdentifier, aroundFocus: true)
    }

    func readWindow(processIdentifier: pid_t) async -> AppWindowText? {
        await read(processIdentifier, aroundFocus: false)
    }

    private func read(_ pid: pid_t, aroundFocus: Bool) async -> AppWindowText? {
        // Within one process macOS answers on the calling thread, and AppKit views allow only the main one.
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return await withCheckedContinuation { continuation in
            (aroundFocus ? Self.queue : Self.pageQueue).async { continuation.resume(returning: Self.walk(pid, aroundFocus: aroundFocus)) }
        }
    }

    /// The read itself, on the caller's thread. Tests use it on their own window, from the main thread.
    static func walk(_ pid: pid_t, aroundFocus: Bool) -> AppWindowText? {
        AppTextWalk().run(pid: pid, aroundFocus: aroundFocus)
    }
}

/// One walk over a window's Accessibility tree. Lives for a single read, on the reader's queue.
nonisolated private final class AppTextWalk {
    private static let timeLimit: TimeInterval = 0.15
    /// Nobody waits for the page that was left, and a long article takes this long.
    private static let pageTimeLimit: TimeInterval = 0.6
    /// Per element, so one stuck view costs a part of the time limit instead of all of it.
    private static let messagingTimeout: Float = 0.05
    /// Children of a long list outside the window: after this many in a row the rest is not visible either.
    private static let hiddenRunLimit = 6

    private static let skippedRoles: Set<String> = [
        kAXButtonRole, kAXMenuBarRole, kAXMenuRole, kAXMenuItemRole, kAXMenuButtonRole, kAXPopUpButtonRole,
        kAXToolbarRole, kAXScrollBarRole, kAXSplitterRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole,
        kAXImageRole, kAXComboBoxRole, kAXIncrementorRole, kAXDisclosureTriangleRole, kAXProgressIndicatorRole,
        // One-line fields hold form entries: card numbers, codes, addresses.
        kAXTextFieldRole
    ]
    /// A picture to click is a button in many web chats.
    private static let pictureRoles: Set<String> = [kAXImageRole, kAXButtonRole]
    /// Display points. Keeps profile pictures, icons, stickers and the rows of a chat list out.
    private static let minimumPictureSide: CGFloat = 100
    private static let clippingRoles: Set<String> = [kAXScrollAreaRole, "AXWebArea"]
    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXChildrenAttribute
    ] as CFArray

    private struct Node {
        let role: String
        let subrole: String?
        let value: String?
        let frame: CGRect?
        let children: [AXUIElement]
    }

    private var deadline = ProcessInfo.processInfo.systemUptime + timeLimit
    private var urls: [String] = []

    func run(pid: pid_t, aroundFocus: Bool) -> AppWindowText? {
        if !aroundFocus { deadline += Self.pageTimeLimit - Self.timeLimit }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
        let focused = element(kAXFocusedUIElementAttribute, of: app)
        guard let window = focused.flatMap({ element(kAXWindowAttribute, of: $0) })
                ?? element(kAXFocusedWindowAttribute, of: app) ?? element(kAXMainWindowAttribute, of: app),
              let root = node(window), let frame = root.frame, frame.width > 0, frame.height > 0 else { return nil }
        let fragments: [AppTextFragment]
        if aroundFocus {
            guard let focused else { return nil }
            fragments = surroundings(of: focused, window: window, clip: frame)
        } else if let middle = middle(of: frame, in: app, window: window), let info = node(middle, timeout: timeLeft) {
            // First of all: no address, no check against the sites that are off.
            urls = addresses(above: middle, window: window)
            let own = text(of: info, element: middle, clip: frame, newestFirst: false)
            fragments = surroundings(of: middle, window: window, clip: frame, startingWith: own)
        } else {
            fragments = collect(root.children, clip: frame, newestFirst: false)
        }
        return AppWindowText(
            title: attribute(kAXTitleAttribute, of: window) as? String, urls: urls,
            lines: AppTextFragment.lines(from: fragments.filter { !$0.isPicture }, window: frame), frame: frame,
            endsAtField: focused.flatMap { node($0) }.map { field in
                [kAXTextAreaRole, kAXTextFieldRole].contains(field.role) && (field.frame?.minY ?? 0) > frame.midY
            } ?? false,
            isComplete: !isOutOfTime,
            pictures: fragments.filter(\.isPicture).map { AppTextFragment.unitRect($0.visible, in: frame) }
        )
    }

    /// The element in the middle of the window, where the eyes are. A gap between paragraphs belongs to a
    /// large container, so a few more places are tried for one that holds text itself.
    private func middle(of frame: CGRect, in app: AXUIElement, window: AXUIElement) -> AXUIElement? {
        let places = [(0.5, 0.5), (0.4, 0.45), (0.5, 0.6), (0.4, 0.35), (0.5, 0.7), (0.6, 0.4)]
        var fallback: AXUIElement?
        // Chrome guesses at first, often the list of all comments, and knows the paragraph a moment later.
        for pauses in [[0, 20_000], [40_000]] as [[UInt32]] {
            for (across, down) in places {
                let position = CGPoint(x: frame.minX + frame.width * across, y: frame.minY + frame.height * down)
                for pause in pauses {
                    usleep(pause)
                    var found: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(app, Float(position.x), Float(position.y), &found) == .success, let found,
                          element(kAXWindowAttribute, of: found).map({ CFEqual($0, window) }) == true else { break }
                    let role = attribute(kAXRoleAttribute, of: found) as? String
                    if role == kAXStaticTextRole { return found }
                    fallback = fallback ?? found
                    guard role == kAXGroupRole || role == kAXListRole || role == "AXWebArea" else { break }
                }
            }
            // The search must not use up the time to read.
            deadline = max(deadline, ProcessInfo.processInfo.systemUptime + Self.pageTimeLimit / 2)
        }
        return fallback
    }

    /// The pages `inner` is in, the outermost first: a frame inside a page is not what the user went to.
    private func addresses(above inner: AXUIElement, window: AXUIElement) -> [String] {
        var found: [String] = []
        var current = inner
        for _ in 0..<100 where !CFEqual(current, window) {
            guard let parent = element(kAXParentAttribute, of: current) else { break }
            if attribute(kAXRoleAttribute, of: parent) as? String == "AXWebArea" { found.insert(address(of: parent), at: 0) }
            current = parent
        }
        return found
    }

    private func address(of page: AXUIElement) -> String {
        let url = attribute(kAXURLAttribute, of: page)
        return (url as? URL)?.absoluteString ?? url as? String ?? ""
    }

    /// Climbs from the field to the window. At each level the siblings before the field come first,
    /// nearest first: in a chat that is the newest message above the composer.
    ///
    /// The tree also lists text that a floating composer covers. Parts laid out side by side do not
    /// overlap, so text inside the area of the part being climbed out of is behind it, and is left out.
    ///
    /// `own` is the text of a place that is no field. Nothing floats over it, and whatever is on screen next
    /// to it starts right beside it, so a long list is left after a few hidden entries.
    private func surroundings(
        of focused: AXUIElement, window: AXUIElement, clip: CGRect, startingWith own: [AppTextFragment]? = nil
    ) -> [AppTextFragment] {
        var found = own ?? []
        var current = focused
        var inner = node(focused)?.frame ?? .null
        for _ in 0..<100 where !isOutOfTime && !CFEqual(current, window) {
            guard let parent = element(kAXParentAttribute, of: current), let info = node(parent, timeout: timeLeft) else { break }
            let index = info.children.firstIndex { CFEqual($0, current) } ?? info.children.count
            let bounds = clipped(clip, by: info)
            let before = collect(Array(info.children[..<index]), clip: bounds, newestFirst: true, besideVisible: own != nil)
            let after = collect(
                Array(info.children.dropFirst(index + 1)), clip: bounds, newestFirst: false, besideVisible: own != nil
            )
            let isBehind = { (fragment: AppTextFragment) in
                own == nil && inner.contains(CGPoint(x: fragment.visible.midX, y: fragment.visible.midY))
            }
            found = before.filter { !isBehind($0) } + found + after.filter { !isBehind($0) }
            current = parent
            inner = info.frame ?? inner
        }
        return found
    }

    /// The text under `elements` in document order, whichever end the walk starts from.
    private func collect(
        _ elements: [AXUIElement], clip: CGRect, newestFirst: Bool, besideVisible: Bool = false
    ) -> [AppTextFragment] {
        var groups: [[AppTextFragment]] = []
        var squeezed: [(info: Node, element: AXUIElement)] = []
        var hiddenRun = 0
        var sawVisible = besideVisible
        for child in newestFirst ? elements.reversed() : elements {
            guard !isOutOfTime, !(sawVisible && hiddenRun >= Self.hiddenRunLimit) else { break }
            guard let info = node(child) else { continue }
            let frame = info.frame ?? .infinite
            guard frame.isEmpty || frame.intersects(clip) else {
                hiddenRun += 1
                continue
            }
            // Chrome squeezes what is scrolled out of view into a line of a point or less at the window's edge.
            guard min(frame.width, frame.height) > 1 else {
                hiddenRun += 1
                if !info.children.isEmpty, squeezed.count < Self.hiddenRunLimit { squeezed.append((info, child)) }
                continue
            }
            hiddenRun = 0
            sawVisible = true
            groups.append(text(of: info, element: child, clip: clip, newestFirst: newestFirst))
        }
        // A box without a height of its own can still hold a whole visible page.
        if groups.isEmpty { groups = squeezed.map { text(of: $0.info, element: $0.element, clip: clip, newestFirst: newestFirst) } }
        return (newestFirst ? groups.reversed() : groups).flatMap { $0 }
    }

    private func text(of info: Node, element: AXUIElement, clip: CGRect, newestFirst: Bool) -> [AppTextFragment] {
        if Self.pictureRoles.contains(info.role), let frame = info.frame {
            let visible = frame.intersection(clip)
            guard min(visible.width, visible.height) >= Self.minimumPictureSide else { return [] }
            return [AppTextFragment(text: "", frame: frame, visible: visible, isPicture: true)]
        }
        guard !Self.skippedRoles.contains(info.role), info.subrole != kAXSecureTextFieldSubrole else { return [] }
        if info.role == "AXWebArea" { urls.append(address(of: element)) }
        if info.role == kAXStaticTextRole || info.role == kAXTextAreaRole {
            guard let value = info.value, let frame = info.frame else { return [] }
            return [AppTextFragment(text: value, frame: frame, visible: frame.intersection(clip))]
        }
        return collect(info.children, clip: clipped(clip, by: info), newestFirst: newestFirst)
    }

    private func clipped(_ clip: CGRect, by info: Node) -> CGRect {
        guard Self.clippingRoles.contains(info.role), let frame = info.frame, frame.intersects(clip) else { return clip }
        return frame.intersection(clip)
    }

    /// For a list of hundreds of comments, which takes longer to answer than one paragraph.
    private var timeLeft: Float { Float(max(0.01, deadline - ProcessInfo.processInfo.systemUptime)) }

    private var isOutOfTime: Bool { ProcessInfo.processInfo.systemUptime >= deadline }

    /// All of a node's facts in one request to the app; one request each would be six times slower.
    private func node(_ element: AXUIElement, timeout: Float = messagingTimeout) -> Node? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == 6, let role = values[0] as? String else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        let hasFrame = read(values[3], .cgPoint, &origin) && read(values[4], .cgSize, &size)
        return Node(
            role: role, subrole: values[1] as? String, value: values[2] as? String,
            frame: hasFrame ? CGRect(origin: origin, size: size) : nil,
            children: (values[5] as? [AnyObject] ?? []).compactMap(asElement)
        )
    }

    private func read(_ value: AnyObject, _ type: AXValueType, _ result: UnsafeMutableRawPointer) -> Bool {
        // A missing attribute comes back as an AXValue holding an error, which fails the type check.
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), type, result)
    }

    private func attribute(_ name: String, of element: AXUIElement) -> AnyObject? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func element(_ name: String, of parent: AXUIElement) -> AXUIElement? {
        attribute(name, of: parent).flatMap(asElement)
    }

    private func asElement(_ value: AnyObject) -> AXUIElement? {
        CFGetTypeID(value) == AXUIElementGetTypeID() ? unsafeDowncast(value, to: AXUIElement.self) : nil
    }
}

/// A run of text as an app publishes it: a whole paragraph, or a piece of one next to a link.
nonisolated struct AppTextFragment {
    let text: String
    /// Display points, origin at the top left. `visible` is the part inside the window and its scroll area.
    let frame: CGRect
    let visible: CGRect
    var isPicture = false

    /// `rect` as a part of `window`, with the origin at the bottom left.
    static func unitRect(_ rect: CGRect, in window: CGRect) -> CGRect {
        CGRect(x: (rect.minX - window.minX) / window.width, y: 1 - (rect.maxY - window.minY) / window.height,
               width: rect.width / window.width, height: rect.height / window.height)
    }

    /// Longer pieces are split, so the excerpt's limit can take part of a long paragraph.
    private static let maximumLineLength = 200

    /// Joins pieces that share a visual line, splits long paragraphs, and places every line in `window`.
    static func lines(from fragments: [AppTextFragment], window: CGRect) -> [OCRTextHygiene.OCRLine] {
        var joined: [AppTextFragment] = []
        for fragment in fragments where !fragment.visible.isEmpty && !fragment.visible.isNull {
            if let last = joined.last, last.continues(into: fragment) {
                joined[joined.count - 1] = AppTextFragment(
                    text: last.text + (last.text.last?.isWhitespace == false && fragment.text.first?.isWhitespace == false
                        && fragment.frame.minX - last.frame.maxX > 1 ? " " : "") + fragment.text,
                    frame: last.frame.union(fragment.frame), visible: last.visible.union(fragment.visible)
                )
            } else {
                joined.append(fragment)
            }
        }
        return joined.flatMap { $0.split(in: window) }
    }

    /// The next piece starts where this one ends, on the same line ("see " + "the plan" + " today").
    private func continues(into next: AppTextFragment) -> Bool {
        let height = min(frame.height, next.frame.height)
        guard height > 0, !text.hasSuffix("\n") else { return false }
        let sharedHeight = min(frame.maxY, next.frame.maxY) - max(frame.minY, next.frame.minY)
        return sharedHeight > height / 2 && abs(next.frame.minX - frame.maxX) < 24
    }

    /// One entry per line of text, each at its estimated height inside the frame. Lines scrolled out
    /// of view are left out, as they would be in a screenshot.
    private func split(in window: CGRect) -> [OCRTextHygiene.OCRLine] {
        var pieces: [Substring] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var rest = line
            // Never counts the whole rest: a one-line file of a megabyte would take minutes.
            while let limit = rest.index(rest.startIndex, offsetBy: Self.maximumLineLength, limitedBy: rest.endIndex),
                  limit < rest.endIndex {
                let end = rest[..<limit].lastIndex(where: \.isWhitespace) ?? limit
                pieces.append(rest[..<end])
                rest = rest[end...].drop(while: \.isWhitespace)
            }
            if !rest.isEmpty { pieces.append(rest) }
        }
        let height = frame.height / CGFloat(max(1, pieces.count))
        return pieces.enumerated().compactMap { index, piece in
            let line = CGRect(x: frame.minX, y: frame.minY + CGFloat(index) * height, width: frame.width, height: height)
            guard line.maxY > visible.minY, line.minY < visible.maxY else { return nil }
            return OCRTextHygiene.OCRLine(text: String(piece), confidence: 1, boundingBox: Self.unitRect(line, in: window))
        }
    }
}
