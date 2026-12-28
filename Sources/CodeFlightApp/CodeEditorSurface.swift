import SwiftUI
import AppKit

struct EditorUndoableReplace: Equatable, Sendable {
    let id = UUID()
    let file: String
    let newText: String
}

/// Lightweight native macOS code editor backed by AppKit NSTextView.
/// Provides IDEA-style edit-in-place with visible-only line number gutter,
/// non-undo-polluting syntax highlighting, search highlighting/navigation,
/// 4-space soft tabs, and zero indexing overhead.
struct CodeEditorSurface: NSViewRepresentable {
    let file: String
    @Binding var text: String
    let fontSize: CGFloat
    let language: String
    let search: String
    var navigation: FileSearchNavigation? = nil
    var goToLine: EditorLineTarget? = nil
    var undoableReplace: EditorUndoableReplace? = nil
    var isEditable: Bool = true
    let onTextChange: (String) -> Void
    let onSave: () -> Void
    var onCursorChange: ((Int, Int) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CodeEditorContainer {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = WorkbenchChrome.editorColor
        scroll.contentView.postsBoundsChangedNotifications = true

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let textView = EditorTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), textContainer: textContainer)
        textView.delegate = context.coordinator
        textView.onSave = onSave
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.usesFindBar = false
        textView.drawsBackground = true
        textView.backgroundColor = WorkbenchChrome.editorColor
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.minSize = NSSize(width: 640, height: 480)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width, .height]

        scroll.documentView = textView

        let gutter = EditorGutterView(textView: textView, scrollView: scroll)
        let container = CodeEditorContainer(gutter: gutter, scroll: scroll, textView: textView)

        context.coordinator.attach(textView: textView, scrollView: scroll, gutter: gutter)
        context.coordinator.loadInitialContent(text, fontSize: fontSize, language: language, search: search)

        return container
    }

    func updateNSView(_ container: CodeEditorContainer, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(
            file: file,
            text: text,
            fontSize: fontSize,
            language: language,
            search: search,
            navigation: navigation,
            goToLine: goToLine,
            undoableReplace: undoableReplace,
            isEditable: isEditable,
            colorScheme: colorScheme
        )
    }

    static func dismantleNSView(_ nsView: CodeEditorContainer, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditorSurface
        weak var textView: EditorTextView?
        weak var scrollView: NSScrollView?
        weak var gutter: EditorGutterView?

        private var isUpdatingFromView = false
        private var isSyncingFromModel = false
        private let editorUndoManager = UndoManager()
        private var currentFile = ""
        private var currentLanguage = ""
        private var currentSearch = ""
        private var currentFontSize: CGFloat = 13
        private var currentColorScheme: ColorScheme?
        private var lastNavigationID: UUID?
        private var lastLineTargetID: UUID?
        private var lastReplaceID: UUID?
        private var highlightTask: Task<Void, Never>?
        private var scrollHighlightTask: Task<Void, Never>?
        nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
        nonisolated(unsafe) private var frameObserver: NSObjectProtocol?

        init(_ parent: CodeEditorSurface) { self.parent = parent }

        deinit {
            highlightTask?.cancel()
            scrollHighlightTask?.cancel()
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        }

        func attach(textView: EditorTextView, scrollView: NSScrollView, gutter: EditorGutterView) {
            self.textView = textView
            self.scrollView = scrollView
            self.gutter = gutter
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self, weak gutter, weak textView] _ in
                Task { @MainActor in
                    gutter?.needsDisplay = true
                    textView?.dismissCompletion()
                    guard let self, let tv = textView, (tv.string as NSString).length > 40_000 else { return }
                    self.scrollHighlightTask?.cancel()
                    let lang = self.currentLanguage
                    let q = self.currentSearch
                    let size = self.currentFontSize
                    self.scrollHighlightTask = Task { @MainActor [weak self, weak tv] in
                        try? await Task.sleep(nanoseconds: 45_000_000)
                        guard !Task.isCancelled, let self, let tv else { return }
                        self.applyHighlighting(to: tv, language: lang, search: q, fontSize: size)
                    }
                }
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak gutter] _ in
                Task { @MainActor in gutter?.needsDisplay = true }
            }
        }

        func detach() {
            highlightTask?.cancel()
            scrollHighlightTask?.cancel()
            textView?.dismissCompletion()
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
            boundsObserver = nil
            frameObserver = nil
        }

        func loadInitialContent(_ text: String, fontSize: CGFloat, language: String, search: String) {
            guard let textView else { return }
            currentFile = parent.file
            currentFontSize = fontSize
            currentLanguage = language
            currentSearch = search
            textView.editorLanguage = language
            textView.indentStyle = EditorIndentStyle.detect(text: text, language: language)
            textView.dismissCompletion()
            applyBaseTypingAttributes(to: textView, fontSize: fontSize)
            isSyncingFromModel = true
            textView.string = text
            isSyncingFromModel = false
            textView.undoManager?.removeAllActions()
            applyHighlighting(to: textView, language: language, search: search, fontSize: fontSize)
            gutter?.updateWidthIfNeeded()
            gutter?.needsDisplay = true
            notifyCursorPosition(for: textView)
        }

        func sync(file: String, text: String, fontSize: CGFloat, language: String, search: String, navigation: FileSearchNavigation?, goToLine: EditorLineTarget?, undoableReplace: EditorUndoableReplace?, isEditable: Bool, colorScheme: ColorScheme) {
            guard let textView else { return }
            textView.onSave = parent.onSave
            textView.isEditable = isEditable
            textView.backgroundColor = WorkbenchChrome.editorColor
            scrollView?.backgroundColor = WorkbenchChrome.editorColor

            let fileChanged = currentFile != file
            let fontChanged = abs(currentFontSize - fontSize) > 0.01
            let languageChanged = currentLanguage != language
            let searchChanged = currentSearch != search
            let schemeChanged = currentColorScheme != colorScheme

            currentFile = file
            currentFontSize = fontSize
            currentLanguage = language
            currentSearch = search
            currentColorScheme = colorScheme

            if fontChanged || schemeChanged {
                applyBaseTypingAttributes(to: textView, fontSize: fontSize)
            }

            if fileChanged {
                isUpdatingFromView = false
                textView.editorLanguage = language
                textView.indentStyle = EditorIndentStyle.detect(text: text, language: language)
                textView.dismissCompletion()
                isSyncingFromModel = true
                textView.string = text
                isSyncingFromModel = false
                textView.undoManager?.removeAllActions()
                applyHighlighting(to: textView, language: language, search: search, fontSize: fontSize)
                textView.scrollToBeginningOfDocument(nil)
                gutter?.updateWidthIfNeeded()
                gutter?.needsDisplay = true
            } else if !isUpdatingFromView && textView.string != text {
                let selected = textView.selectedRanges
                isSyncingFromModel = true
                textView.string = text
                isSyncingFromModel = false
                textView.undoManager?.removeAllActions()
                let length = (text as NSString).length
                let clamped = selected.map { rangeVal -> NSValue in
                    let r = rangeVal.rangeValue
                    let loc = min(r.location, length)
                    let len = min(r.length, max(0, length - loc))
                    return NSValue(range: NSRange(location: loc, length: len))
                }
                textView.selectedRanges = clamped
                applyHighlighting(to: textView, language: language, search: search, fontSize: fontSize)
                gutter?.updateWidthIfNeeded()
                gutter?.needsDisplay = true
            } else if fontChanged || languageChanged || searchChanged || schemeChanged {
                applyHighlighting(to: textView, language: language, search: search, fontSize: fontSize)
                gutter?.updateWidthIfNeeded()
                gutter?.needsDisplay = true
            }

            if let navigation, navigation.file == file, navigation.id != lastNavigationID {
                lastNavigationID = navigation.id
                navigateSearch(in: textView, query: search, direction: navigation.direction)
            }
            if let goToLine, goToLine.file == file, goToLine.id != lastLineTargetID {
                lastLineTargetID = goToLine.id
                scrollToLine(goToLine.line, column: goToLine.column, in: textView)
            }
            if let req = undoableReplace, req.file == file, req.id != lastReplaceID, isEditable {
                lastReplaceID = req.id
                if textView.string != req.newText {
                    let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
                    if textView.shouldChangeText(in: fullRange, replacementString: req.newText) {
                        textView.replaceCharacters(in: fullRange, with: req.newText)
                        textView.didChangeText()
                    }
                }
            }
        }

        private func scrollToLine(_ targetLine: Int, column: Int?, in textView: EditorTextView) {
            let ns = textView.string as NSString
            let length = ns.length
            var currentLine = 1
            var lineStart = 0
            while currentLine < targetLine && lineStart < length {
                let lineRange = ns.lineRange(for: NSRange(location: lineStart, length: 0))
                lineStart = NSMaxRange(lineRange)
                currentLine += 1
            }
            let clampedStart = min(lineStart, length)
            let lineRange = ns.lineRange(for: NSRange(location: clampedStart, length: 0))
            let colOffset = max(0, (column ?? 1) - 1)
            let targetLocation = min(lineRange.location + colOffset, max(lineRange.location, NSMaxRange(lineRange) - (lineRange.length > 0 && ns.character(at: NSMaxRange(lineRange) - 1) == 10 ? 1 : 0)))
            let selection = NSRange(location: min(targetLocation, length), length: 0)
            textView.setSelectedRange(selection)
            textView.scrollRangeToVisible(lineRange)
            if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer, let scrollView {
                layoutManager.ensureLayout(for: textContainer)
                let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
                let lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                let visibleHeight = scrollView.contentView.bounds.height
                let centeredY = max(0, lineRect.midY + textView.textContainerInset.height - visibleHeight * 0.4)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: centeredY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            textView.window?.makeFirstResponder(textView)
            gutter?.needsDisplay = true
            textView.needsDisplay = true
            notifyCursorPosition(for: textView)
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            editorUndoManager
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? EditorTextView else { return }
            notifyCursorPosition(for: tv)
            gutter?.needsDisplay = true
            tv.needsDisplay = true
        }

        private func notifyCursorPosition(for textView: NSTextView) {
            guard let callback = parent.onCursorChange else { return }
            let ns = textView.string as NSString
            let loc = min(textView.selectedRange().location, ns.length)
            var line = 1
            var lastNewlineEnd = 0
            var scan = 0
            while scan < loc {
                let nl = ns.range(of: "\n", options: [], range: NSRange(location: scan, length: loc - scan))
                if nl.location == NSNotFound { break }
                line += 1
                lastNewlineEnd = NSMaxRange(nl)
                scan = lastNewlineEnd
            }
            let column = (loc - lastNewlineEnd) + 1
            callback(line, column)
        }

        func textDidChange(_ notification: Notification) {
            guard !isSyncingFromModel,
                  let tv = notification.object as? EditorTextView,
                  !currentFile.isEmpty,
                  currentFile == parent.file else { return }
            let updated = tv.string
            isUpdatingFromView = true
            parent.text = updated
            parent.onTextChange(updated)
            isUpdatingFromView = false

            gutter?.updateWidthIfNeeded()
            gutter?.needsDisplay = true

            highlightTask?.cancel()
            let lang = currentLanguage
            let q = currentSearch
            let size = currentFontSize
            highlightTask = Task { @MainActor [weak self, weak tv] in
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard !Task.isCancelled, let self, let tv else { return }
                self.applyHighlighting(to: tv, language: lang, search: q, fontSize: size)
            }
        }

        private func applyBaseTypingAttributes(to textView: NSTextView, fontSize: CGFloat) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = 1.28
            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            textView.font = font
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes = [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ]
        }

        /// Applies syntax and search color attributes without mutating characters,
        /// so the native Undo/Redo stack remains completely intact.
        private func applyHighlighting(to textView: NSTextView, language: String, search: String, fontSize: CGFloat) {
            guard let storage = textView.textStorage else { return }
            let fullString = storage.string
            let nsString = fullString as NSString
            let fullLength = nsString.length
            guard fullLength > 0 else { return }

            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = 1.28

            let syntaxIndex = CodeSyntaxIndex.prepare(fullString, language: language)
            let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)

            // For large editable files (> 40 KB), only highlight the visible viewport
            // plus generous overscan so typing and scrolling remain 120fps smooth.
            let targetRange: NSRange
            if fullLength > 40_000,
               let scrollView,
               let layoutManager = textView.layoutManager,
               let textContainer = textView.textContainer {
                let visible = scrollView.contentView.bounds
                let padded = visible.insetBy(dx: 0, dy: -max(600, visible.height))
                let glyphRange = layoutManager.glyphRange(forBoundingRect: padded, in: textContainer)
                let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let clampedStart = max(0, min(charRange.location, fullLength))
                let clampedEnd = max(clampedStart, min(NSMaxRange(charRange), fullLength))
                targetRange = clampedEnd > clampedStart
                    ? nsString.lineRange(for: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
                    : NSRange(location: 0, length: min(fullLength, 40_000))
            } else {
                targetRange = NSRange(location: 0, length: fullLength)
            }

            textView.undoManager?.disableUndoRegistration()
            defer { textView.undoManager?.enableUndoRegistration() }

            storage.beginEditing()
            storage.addAttributes([
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ], range: targetRange)
            storage.removeAttribute(.backgroundColor, range: targetRange)

            var cursor = targetRange.location
            let endLimit = NSMaxRange(targetRange)
            while cursor < endLimit {
                let lineRange = nsString.lineRange(for: NSRange(location: cursor, length: 0))
                let lineText = nsString.substring(with: lineRange)
                let effectiveLanguage = syntaxIndex.sectionLanguage(at: lineRange.location) ?? language
                let tokens = syntaxIndex.tokens(in: lineRange)
                let styled = SyntaxHighlighter.attributed(lineText, language: effectiveLanguage, search: trimmedSearch, protectedTokens: tokens)
                styled.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
                    if let color = value as? NSColor, color != NSColor.labelColor {
                        storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: lineRange.location + range.location, length: range.length))
                    }
                }
                if !trimmedSearch.isEmpty {
                    styled.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
                        if let bg = value as? NSColor {
                            storage.addAttribute(.backgroundColor, value: bg, range: NSRange(location: lineRange.location + range.location, length: range.length))
                        }
                    }
                }
                cursor = NSMaxRange(lineRange)
            }
            storage.endEditing()
        }

        private func navigateSearch(in textView: NSTextView, query: String, direction: FileSearchNavigation.Direction) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let source = textView.string as NSString
            guard source.length > 0 else { return }
            let current = textView.selectedRange()
            let found: NSRange
            switch direction {
            case .next:
                let start = min(NSMaxRange(current), source.length)
                let forward = source.range(of: trimmed, options: [.caseInsensitive], range: NSRange(location: start, length: source.length - start))
                found = forward.location != NSNotFound
                    ? forward
                    : source.range(of: trimmed, options: [.caseInsensitive], range: NSRange(location: 0, length: source.length))
            case .previous:
                let end = min(current.location, source.length)
                let backward = source.range(of: trimmed, options: [.caseInsensitive, .backwards], range: NSRange(location: 0, length: end))
                found = backward.location != NSNotFound
                    ? backward
                    : source.range(of: trimmed, options: [.caseInsensitive, .backwards], range: NSRange(location: 0, length: source.length))
            }
            guard found.location != NSNotFound else { return }
            textView.setSelectedRange(found)
            textView.scrollRangeToVisible(found)
            textView.showFindIndicator(for: found)
        }
    }
}

final class CodeEditorContainer: NSView {
    let gutter: EditorGutterView
    let scroll: NSScrollView
    let textView: EditorTextView

    init(gutter: EditorGutterView, scroll: NSScrollView, textView: EditorTextView) {
        self.gutter = gutter
        self.scroll = scroll
        self.textView = textView
        super.init(frame: .zero)
        addSubview(gutter)
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let gutterWidth = gutter.preferredWidth
        gutter.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        scroll.frame = NSRect(x: gutterWidth, y: 0, width: max(0, bounds.width - gutterWidth), height: bounds.height)
        let contentSize = scroll.contentSize
        if contentSize.width > 0 && contentSize.height > 0 {
            textView.minSize = contentSize
            let targetWidth = max(textView.frame.width, contentSize.width)
            let targetHeight = max(textView.frame.height, contentSize.height)
            if abs(textView.frame.width - targetWidth) > 0.5 || abs(textView.frame.height - targetHeight) > 0.5 {
                textView.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
            }
        }
        gutter.needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        window?.makeFirstResponder(textView)
    }
}

final class EditorGutterView: NSView {
    private weak var textView: NSTextView?
    private weak var scrollView: NSScrollView?
    private(set) var preferredWidth: CGFloat = 46

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        self.scrollView = scrollView
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func updateWidthIfNeeded() {
        guard let text = textView?.string else { return }
        let lineCount = max(1, text.utf8.filter { $0 == 10 }.count + 1)
        let digits = max(3, String(lineCount).count)
        let newWidth = CGFloat(digits) * 7.5 + 22
        if abs(newWidth - preferredWidth) > 1 {
            preferredWidth = newWidth
            superview?.needsLayout = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        WorkbenchChrome.editorColor.setFill()
        bounds.fill()

        NSColor.separatorColor.withAlphaComponent(0.24).setFill()
        NSRect(x: bounds.width - 0.5, y: 0, width: 0.5, height: bounds.height).fill()

        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer, let scrollView else { return }
        let visibleRect = scrollView.contentView.bounds
        let textInset = textView.textContainerInset
        let glyphRange = layoutManager.glyphRange(forBoundingRect: NSRect(
            x: 0,
            y: max(0, visibleRect.minY - textInset.height),
            width: container.containerSize.width,
            height: visibleRect.height + textInset.height * 2
        ), in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let nsString = textView.string as NSString

        let fontSize = max(10, (textView.font?.pointSize ?? 13) - 2)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let activeLineLoc = min(textView.selectedRange().location, nsString.length)
        let activeLineRange = nsString.length > 0
            ? nsString.lineRange(for: NSRange(location: activeLineLoc, length: 0))
            : NSRange(location: 0, length: 0)

        // Count lines before the visible range once
        var lineNumber = 1
        var scan = 0
        while scan < charRange.location {
            let nl = nsString.range(of: "\n", options: [], range: NSRange(location: scan, length: charRange.location - scan))
            if nl.location == NSNotFound { break }
            lineNumber += 1
            scan = NSMaxRange(nl)
        }

        var index = charRange.location
        if nsString.length == 0 {
            drawLineNumber(1, y: textInset.height - visibleRect.minY, attrs: activeAttrs)
            return
        }
        while index < NSMaxRange(charRange) {
            let lineRange = nsString.lineRange(for: NSRange(location: index, length: 0))
            let lineGlyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: lineRange.location, length: max(1, min(1, lineRange.length))), actualCharacterRange: nil)
            if lineGlyphRange.location < layoutManager.numberOfGlyphs {
                let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lineGlyphRange.location, effectiveRange: nil)
                let y = lineRect.minY + textInset.height - visibleRect.minY + max(0, (lineRect.height - fontSize - 3) * 0.5)
                let isCurrentLine = lineRange.location == activeLineRange.location
                drawLineNumber(lineNumber, y: y, attrs: isCurrentLine ? activeAttrs : attrs)
            }
            lineNumber += 1
            index = NSMaxRange(lineRange)
        }
    }

    private var dragAnchorLineRange: NSRange?

    private func lineRange(at windowPoint: NSPoint) -> NSRange? {
        guard let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return nil }
        let localPoint = convert(windowPoint, from: nil)
        let visibleRect = scrollView?.contentView.bounds ?? .zero
        let textY = localPoint.y + visibleRect.minY - textView.textContainerInset.height
        let charIndex = layoutManager.characterIndex(
            for: NSPoint(x: 0, y: max(0, textY)),
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        let ns = textView.string as NSString
        guard ns.length > 0 else { return NSRange(location: 0, length: 0) }
        return ns.lineRange(for: NSRange(location: min(charIndex, ns.length - 1), length: 0))
    }

    override func mouseDown(with event: NSEvent) {
        guard let textView,
              let range = lineRange(at: event.locationInWindow) else {
            super.mouseDown(with: event)
            return
        }
        textView.window?.makeFirstResponder(textView)
        dragAnchorLineRange = range
        textView.setSelectedRange(range)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let textView,
              let anchor = dragAnchorLineRange,
              let current = lineRange(at: event.locationInWindow) else {
            super.mouseDragged(with: event)
            return
        }
        let start = min(anchor.location, current.location)
        let end = max(NSMaxRange(anchor), NSMaxRange(current))
        textView.setSelectedRange(NSRange(location: start, length: end - start))
    }

    override func mouseUp(with event: NSEvent) {
        dragAnchorLineRange = nil
        super.mouseUp(with: event)
    }

    private func drawLineNumber(_ number: Int, y: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let label = "\(number)" as NSString
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: y), withAttributes: attrs)
    }
}

final class EditorTextView: NSTextView {
    private static let wholeLinePasteboardType = NSPasteboard.PasteboardType("com.codeflight.wholeLineCopy")

    var onSave: (() -> Void)?
    var editorLanguage: String = ""
    var indentStyle: EditorIndentStyle = .spaces(4)

    /// Returns a clean single-line search seed from the active editor's current selection (for Cmd+F / Cmd+Shift+F).
    static func activeSelectedSearchSeed() -> String? {
        guard let tv = NSApp?.keyWindow?.firstResponder as? NSTextView else { return nil }
        let range = tv.selectedRange()
        guard range.length > 0, range.length <= 120 else { return nil }
        let selected = (tv.string as NSString).substring(with: range)
        guard !selected.contains("\n"), !selected.contains("\r") else { return nil }
        let trimmed = selected.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : selected
    }

    private let completionPopup = EditorCompletionPopup()
    private var completionReplaceRange: NSRange?
    private var completionTask: Task<Void, Never>?

    var isCompletionPopupVisible: Bool {
        completionPopup.isVisible
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard selectedRange().length == 0,
              let layoutManager else { return }
        let ns = string as NSString
        let loc = min(selectedRange().location, ns.length)
        let lineRect: NSRect
        if ns.length == 0 || (loc == ns.length && ns.hasSuffix("\n")) {
            lineRect = layoutManager.extraLineFragmentRect
        } else {
            let safeChar = min(loc, max(0, ns.length - 1))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: safeChar)
            guard glyphIndex < layoutManager.numberOfGlyphs else { return }
            lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        }
        guard lineRect.height > 0 else { return }
        let highlight = NSRect(
            x: rect.minX,
            y: lineRect.minY + textContainerOrigin.y,
            width: max(rect.width, bounds.width),
            height: lineRect.height
        )
        NSColor.labelColor.withAlphaComponent(0.032).setFill()
        highlight.fill()
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        completionPopup.onAccept = { [weak self] candidate in
            self?.acceptCompletion(candidate)
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        completionPopup.onAccept = { [weak self] candidate in
            self?.acceptCompletion(candidate)
        }
    }

    @discardableResult
    func applySmartEdit(_ edit: SmartEditResult, breakUndo: Bool = true) -> Bool {
        if edit.replaceRange.length == 0 && edit.replacement.isEmpty {
            setSelectedRange(edit.newSelection)
            scrollRangeToVisible(edit.newSelection)
            return true
        }
        if breakUndo {
            breakUndoCoalescing()
        }
        guard shouldChangeText(in: edit.replaceRange, replacementString: edit.replacement) else {
            return false
        }
        replaceCharacters(in: edit.replaceRange, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.newSelection)
        scrollRangeToVisible(edit.newSelection)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !hasMarkedText(), isEditable, flags == .shift, (event.keyCode == 36 || event.keyCode == 76) {
            openLineBelow()
            return
        }
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        if hasMarkedText() {
            super.insertNewline(sender)
            return
        }
        if completionPopup.isVisible, let chosen = completionPopup.selectedCandidate {
            acceptCompletion(chosen)
            return
        }
        dismissCompletion()
        let edit = EditorSmartEditing.smartNewline(in: string, selection: selectedRange(), indentStyle: indentStyle)
        applySmartEdit(edit)
    }

    override func insertTab(_ sender: Any?) {
        if hasMarkedText() {
            super.insertTab(sender)
            return
        }
        if completionPopup.isVisible, let chosen = completionPopup.selectedCandidate {
            acceptCompletion(chosen)
            return
        }
        dismissCompletion()
        let edit = EditorSmartEditing.smartTab(in: string, selection: selectedRange(), indentStyle: indentStyle)
        applySmartEdit(edit)
    }

    override func insertBacktab(_ sender: Any?) {
        if hasMarkedText() {
            super.insertBacktab(sender)
            return
        }
        dismissCompletion()
        if let edit = EditorSmartEditing.smartBacktab(in: string, selection: selectedRange(), indentStyle: indentStyle) {
            applySmartEdit(edit)
        }
    }

    override func deleteBackward(_ sender: Any?) {
        if hasMarkedText() {
            super.deleteBackward(sender)
            return
        }
        if let edit = EditorSmartEditing.smartBackspace(in: string, selection: selectedRange(), indentStyle: indentStyle) {
            applySmartEdit(edit)
        } else {
            super.deleteBackward(sender)
        }
        if completionPopup.isVisible {
            triggerCompletion(minPrefixLength: 2)
        }
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let plain = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        if !hasMarkedText(),
           replacementRange.location == NSNotFound,
           plain.count == 1,
           let edit = EditorSmartEditing.smartTyping(character: plain, in: string, selection: selectedRange(), indentStyle: indentStyle) {
            dismissCompletion()
            applySmartEdit(edit)
            return
        }

        super.insertText(insertString, replacementRange: replacementRange)

        guard !hasMarkedText() else {
            dismissCompletion()
            return
        }
        if plain.count == 1, let ch = plain.first, (ch.isLetter || ch.isNumber || ch == "_" || ch == "$" || ch == "-") {
            scheduleCompletionRefresh()
        } else {
            dismissCompletion()
        }
    }

    override func moveUp(_ sender: Any?) {
        if !hasMarkedText(), completionPopup.isVisible {
            completionPopup.moveSelection(delta: -1)
            return
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        if !hasMarkedText(), completionPopup.isVisible {
            completionPopup.moveSelection(delta: 1)
            return
        }
        super.moveDown(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if !hasMarkedText(), completionPopup.isVisible {
            dismissCompletion()
            return
        }
        super.cancelOperation(sender)
    }

    override func mouseDown(with event: NSEvent) {
        dismissCompletion()
        super.mouseDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        dismissCompletion()
        return super.resignFirstResponder()
    }

    override func copy(_ sender: Any?) {
        if selectedRange().length == 0 {
            let line = EditorSmartEditing.wholeLineCopyText(in: string, cursorUTF16: selectedRange().location)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(line, forType: .string)
            pb.setString("1", forType: Self.wholeLinePasteboardType)
            return
        }
        super.copy(sender)
    }

    override func cut(_ sender: Any?) {
        guard isEditable else { return }
        if selectedRange().length == 0 {
            let line = EditorSmartEditing.wholeLineCopyText(in: string, cursorUTF16: selectedRange().location)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(line, forType: .string)
            pb.setString("1", forType: Self.wholeLinePasteboardType)
            deleteCurrentLines()
            return
        }
        super.cut(sender)
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let pb = NSPasteboard.general
        if selectedRange().length == 0,
           pb.string(forType: Self.wholeLinePasteboardType) == "1",
           let line = pb.string(forType: .string), !line.isEmpty {
            dismissCompletion()
            let ns = string as NSString
            let safeLoc = min(selectedRange().location, ns.length)
            let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
            let insertion = line.hasSuffix("\n") ? line : (line + "\n")
            let edit = SmartEditResult(
                replaceRange: NSRange(location: lineRange.location, length: 0),
                replacement: insertion,
                newSelection: NSRange(location: safeLoc + insertion.utf16.count, length: 0)
            )
            applySmartEdit(edit)
            return
        }
        super.paste(sender)
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        if !hasMarkedText() {
            let target = EditorSmartEditing.smartHomeLocation(in: string, cursorUTF16: selectedRange().location)
            setSelectedRange(NSRange(location: target, length: 0))
            scrollRangeToVisible(NSRange(location: target, length: 0))
            return
        }
        super.moveToBeginningOfLine(sender)
    }

    override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToBeginningOfLine(sender)
    }

    @objc func toggleLineCommentAction(_ sender: Any?) { toggleLineComment() }
    @objc func duplicateLineAction(_ sender: Any?) { duplicateLineOrSelection() }
    @objc func deleteCurrentLinesAction(_ sender: Any?) { deleteCurrentLines() }
    @objc func openLineBelowAction(_ sender: Any?) { openLineBelow() }
    @objc func openLineAboveAction(_ sender: Any?) { openLineAbove() }
    @objc func moveLinesUpAction(_ sender: Any?) { moveSelectedLines(.up) }
    @objc func moveLinesDownAction(_ sender: Any?) { moveSelectedLines(.down) }

    func deleteCurrentLines() {
        guard isEditable else { return }
        dismissCompletion()
        let edit = EditorSmartEditing.deleteLines(in: string, selection: selectedRange())
        applySmartEdit(edit)
    }

    func openLineBelow() {
        guard isEditable else { return }
        dismissCompletion()
        let edit = EditorSmartEditing.openLineBelow(in: string, selection: selectedRange(), indentStyle: indentStyle)
        applySmartEdit(edit)
    }

    func openLineAbove() {
        guard isEditable else { return }
        dismissCompletion()
        let edit = EditorSmartEditing.openLineAbove(in: string, selection: selectedRange(), indentStyle: indentStyle)
        applySmartEdit(edit)
    }

    func toggleLineComment() {
        dismissCompletion()
        if let edit = EditorSmartEditing.toggleLineComment(in: string, selection: selectedRange(), language: editorLanguage) {
            applySmartEdit(edit)
        }
    }

    func duplicateLineOrSelection() {
        dismissCompletion()
        let edit = EditorSmartEditing.duplicateLineOrSelection(in: string, selection: selectedRange())
        applySmartEdit(edit)
    }

    func moveSelectedLines(_ direction: EditorSmartEditing.MoveDirection) {
        dismissCompletion()
        if let edit = EditorSmartEditing.moveLines(in: string, selection: selectedRange(), direction: direction) {
            applySmartEdit(edit)
        }
    }

    func triggerCompletion(minPrefixLength: Int = 2) {
        completionTask?.cancel()
        guard isEditable,
              !hasMarkedText(),
              selectedRange().length == 0,
              let window else {
            dismissCompletion()
            return
        }
        let cursor = selectedRange().location
        guard let result = EditorCompletionEngine.suggest(
            in: string,
            cursorUTF16: cursor,
            language: editorLanguage,
            minPrefixLength: minPrefixLength
        ) else {
            dismissCompletion()
            return
        }
        completionReplaceRange = result.range
        let anchorRect = firstRect(forCharacterRange: result.range, actualRange: nil)
        completionPopup.show(candidates: result.items, anchorRectInScreen: anchorRect, parentWindow: window)
    }

    func dismissCompletion() {
        completionTask?.cancel()
        completionReplaceRange = nil
        completionPopup.dismiss()
    }

    private func scheduleCompletionRefresh() {
        completionTask?.cancel()
        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 65_000_000)
            guard !Task.isCancelled, let self else { return }
            self.triggerCompletion(minPrefixLength: 2)
        }
    }

    private func acceptCompletion(_ candidate: CompletionCandidate) {
        guard let replaceRange = completionReplaceRange else {
            dismissCompletion()
            return
        }
        let nsLen = (string as NSString).length
        guard replaceRange.location >= 0 && NSMaxRange(replaceRange) <= nsLen else {
            dismissCompletion()
            return
        }
        let edit = SmartEditResult(
            replaceRange: replaceRange,
            replacement: candidate.text,
            newSelection: NSRange(location: replaceRange.location + candidate.text.utf16.count, length: 0)
        )
        dismissCompletion()
        applySmartEdit(edit)
    }

    @objc func undo(_ sender: Any?) {
        dismissCompletion()
        guard let undoManager, undoManager.canUndo else { return }
        undoManager.undo()
    }

    @objc func redo(_ sender: Any?) {
        dismissCompletion()
        guard let undoManager, undoManager.canRedo else { return }
        undoManager.redo()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) {
            return isEditable && (undoManager?.canUndo ?? false)
        }
        if item.action == #selector(redo(_:)) {
            return isEditable && (undoManager?.canRedo ?? false)
        }
        if item.action == #selector(copy(_:)) {
            return !string.isEmpty
        }
        if item.action == #selector(cut(_:)) {
            return isEditable && !string.isEmpty
        }
        if item.action == #selector(toggleLineCommentAction(_:))
            || item.action == #selector(duplicateLineAction(_:))
            || item.action == #selector(deleteCurrentLinesAction(_:))
            || item.action == #selector(openLineBelowAction(_:))
            || item.action == #selector(openLineAboveAction(_:))
            || item.action == #selector(moveLinesUpAction(_:))
            || item.action == #selector(moveLinesDownAction(_:)) {
            return isEditable
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "s" {
            onSave?()
            return true
        }
        if window?.firstResponder === self {
            if flags == .command, key == "c" {
                copy(nil)
                return true
            }
            if flags == .command, key == "x" {
                cut(nil)
                return true
            }
            if flags == .command, key == "v" {
                paste(nil)
                return true
            }
            if flags == .command, key == "z" {
                undo(nil)
                return true
            }
            if flags == [.command, .shift], key == "z" {
                redo(nil)
                return true
            }
            if flags == .command, key == "/" {
                toggleLineComment()
                return true
            }
            if flags == .command, key == "d" {
                duplicateLineOrSelection()
                return true
            }
            if (flags == .command && event.keyCode == 51) || (flags == [.command, .shift] && key == "k") {
                deleteCurrentLines()
                return true
            }
            if flags == .shift, (event.keyCode == 36 || event.keyCode == 76) {
                openLineBelow()
                return true
            }
            if flags == [.command, .option], (event.keyCode == 36 || event.keyCode == 76) {
                openLineAbove()
                return true
            }
            if flags == [.option, .shift], event.keyCode == 126 {
                moveSelectedLines(.up)
                return true
            }
            if flags == [.option, .shift], event.keyCode == 125 {
                moveSelectedLines(.down)
                return true
            }
            if flags == .control, event.charactersIgnoringModifiers == " " {
                triggerCompletion(minPrefixLength: 1)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
