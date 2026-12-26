import AppKit
import SwiftUI
import XCTest
@testable import CodeFlightApp

final class FileManagementAndEditorTests: XCTestCase {
    func testFileManagementCreateRenameAndTrashValidation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-fm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Reject invalid names
        XCTAssertThrowsError(try FileManagementService.createFile(named: "", inDirectory: dir))
        XCTAssertThrowsError(try FileManagementService.createFile(named: "../escape.txt", inDirectory: dir))
        XCTAssertThrowsError(try FileManagementService.createFile(named: "sub/file.txt", inDirectory: dir))

        // Create file and reject duplicate
        let file = try FileManagementService.createFile(named: "notes.txt", inDirectory: dir, initialContent: "hello")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "hello")
        XCTAssertThrowsError(try FileManagementService.createFile(named: "notes.txt", inDirectory: dir))

        // Create folder
        let folder = try FileManagementService.createFolder(named: "docs", inDirectory: dir)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue)

        // Rename file
        let renamed = try FileManagementService.renameItem(at: file, toNewName: "readme.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "hello")

        // Write updated text atomically
        try FileManagementService.writeText("updated content", to: renamed.path)
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "updated content")

        // Trash file safely
        let trashed = try FileManagementService.trashItem(at: renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        if let trashed { try? FileManager.default.removeItem(at: trashed) }
    }

    @MainActor
    func testMultiFileTabsAndEditSaveFlow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = try FileManagementService.createFile(named: "A.swift", inDirectory: dir, initialContent: "let a = 1")
        let fileB = try FileManagementService.createFile(named: "B.swift", inDirectory: dir, initialContent: "let b = 2")
        let fileC = try FileManagementService.createFile(named: "C.swift", inDirectory: dir, initialContent: "let c = 3")

        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "demo", path: dir.path)
        model.projects = [project]
        model.selectedProjectID = project.id

        model.openFilePath(fileA.path)
        model.openFilePath(fileB.path)
        model.openFilePath(fileC.path)
        XCTAssertEqual(model.openFiles, [fileA.path, fileB.path, fileC.path])
        XCTAssertEqual(model.selectedFile, fileC.path)

        // Closing active tab C activates adjacent tab B
        model.closeOpenFile(fileC.path)
        XCTAssertEqual(model.openFiles, [fileA.path, fileB.path])
        XCTAssertEqual(model.selectedFile, fileB.path)

        // Wait for fileB to load through real async openFilePath so loadedFileGeneration & revision are set
        for _ in 0..<100 {
            if model.filePreviewDocument != nil && model.fileContent == "let b = 2" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.shouldUseInlineEditor)
        XCTAssertFalse(model.hasUnsavedEdits)

        model.updateEditorDraft("let b = 42", debounceNanoseconds: 50_000_000)
        XCTAssertTrue(model.hasUnsavedEdits)
        XCTAssertTrue(model.flushAutoSave(forceOverwrite: false, scheduleGitRefresh: false))
        XCTAssertFalse(model.hasUnsavedEdits)
        XCTAssertEqual(model.fileContent, "let b = 42")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 42")

        // Large / truncated files automatically stay on read-only sparse preview
        model.filePreviewDocument = FilePreviewDocument(text: "big", kind: .text, truncated: true)
        XCTAssertFalse(model.shouldUseInlineEditor)

        // Restore normal doc and verify external-edit conflict protection
        model.filePreviewDocument = FilePreviewDocument(text: "let b = 42", kind: .text)
        model.updateEditorDraft("let b = 99", debounceNanoseconds: 5_000_000_000)
        // Simulate an external AI tool modifying fileB on disk before auto-save fires
        try FileManagementService.writeText("let b = 777 // external AI edit", to: fileB.path)
        XCTAssertFalse(model.flushAutoSave(forceOverwrite: false, scheduleGitRefresh: false))
        XCTAssertEqual(model.externalConflictPath, fileB.path)
        // Disk must NOT be overwritten when conflict is detected
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 777 // external AI edit")

        // Explicit overwrite succeeds and clears conflict
        XCTAssertTrue(model.flushAutoSave(forceOverwrite: true, scheduleGitRefresh: false))
        XCTAssertNil(model.externalConflictPath)
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 99")

        // Close other tabs keeping B
        model.closeOtherOpenFiles(keeping: fileB.path)
        XCTAssertEqual(model.openFiles, [fileB.path])
    }

    @MainActor
    func testRealAppKitWindowOpenFileLoadsDraftAcceptsTypingAndAutoSavesToDisk() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-real-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = try FileManagementService.createFile(named: "Demo.swift", inDirectory: dir, initialContent: "let value = 1\n")

        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "demo", path: dir.path)
        model.projects = [project]
        model.selectedProjectID = project.id

        // Open file asynchronously through the real production code path
        model.openFilePath(file.path)
        for _ in 0..<100 {
            if model.filePreviewDocument != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Verify Bug 1 is fixed: editorDraft MUST be populated with file contents
        XCTAssertTrue(model.shouldUseInlineEditor)
        XCTAssertEqual(model.fileContent, "let value = 1\n")
        XCTAssertEqual(model.editorDraft, "let value = 1\n")
        XCTAssertFalse(model.hasUnsavedEdits)

        // Mount real CodeEditorSurface in an NSWindow and simulate real user typing
        let surface = CodeEditorSurface(
            file: model.selectedFile,
            text: Binding(
                get: { model.editorDraft },
                set: { model.updateEditorDraft($0, debounceNanoseconds: 80_000_000) }
            ),
            fontSize: 13,
            language: "swift",
            search: "",
            navigation: nil,
            onTextChange: { _ in },
            onSave: { _ = model.flushAutoSave(scheduleGitRefresh: false) }
        )
        let host = NSHostingView(rootView: surface)
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> EditorTextView? {
            if let tv = view as? EditorTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = try XCTUnwrap(findTextView(in: host))
        XCTAssertTrue(textView.isEditable)
        XCTAssertGreaterThanOrEqual(textView.frame.width, 600)
        XCTAssertGreaterThanOrEqual(textView.frame.height, 400)
        XCTAssertEqual(textView.string, "let value = 1\n")

        // Focus and type real text via NSTextView.insertText
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("let added = 2\n", replacementRange: textView.selectedRange())

        XCTAssertEqual(model.editorDraft, "let value = 1\nlet added = 2\n")

        // Wait for debounced auto-save to flush to disk
        for _ in 0..<50 {
            if (try? String(contentsOf: file, encoding: .utf8)) == "let value = 1\nlet added = 2\n" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let value = 1\nlet added = 2\n")
        XCTAssertFalse(model.hasUnsavedEdits)

        // Wait past the 90ms syntax highlighting pass so we verify highlighting does not break undo
        try await Task.sleep(nanoseconds: 140_000_000)

        // Undo via Cmd+Z key equivalent
        let undoEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ))
        XCTAssertTrue(textView.performKeyEquivalent(with: undoEvent))
        XCTAssertEqual(textView.string, "let value = 1\n")
        XCTAssertEqual(model.editorDraft, "let value = 1\n")

        // Auto-save should also sync the undone text back to disk
        for _ in 0..<50 {
            if (try? String(contentsOf: file, encoding: .utf8)) == "let value = 1\n" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let value = 1\n")

        // Redo via Cmd+Shift+Z key equivalent
        let redoEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "Z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ))
        XCTAssertTrue(textView.performKeyEquivalent(with: redoEvent))
        XCTAssertEqual(textView.string, "let value = 1\nlet added = 2\n")
        XCTAssertEqual(model.editorDraft, "let value = 1\nlet added = 2\n")

        // Menu bar Undo action (undo:) must also work
        XCTAssertTrue(textView.responds(to: #selector(EditorTextView.undo(_:))))
        textView.undo(nil)
        XCTAssertEqual(textView.string, "let value = 1\n")
        XCTAssertEqual(model.editorDraft, "let value = 1\n")
    }

    func testSmartEditingIndentDetectionNewlineMultiLineTabAndLineActions() {
        // 1. Auto-detect indent style
        let twoSpaceTS = "function f() {\n  const x = 1\n  if (x) {\n    return x\n  }\n}\n"
        XCTAssertEqual(EditorIndentStyle.detect(text: twoSpaceTS, language: "ts"), .spaces(2))
        let fourSpaceSwift = "func f() {\n    let x = 1\n}\n"
        XCTAssertEqual(EditorIndentStyle.detect(text: fourSpaceSwift, language: "swift"), .spaces(4))
        let tabGo = "func f() {\n\treturn\n}\n"
        XCTAssertEqual(EditorIndentStyle.detect(text: tabGo, language: "go"), .tabs(4))

        // 2. IDEA 3-line split inside `{|}`
        let braceSource = "    func demo() {}"
        let cursorInsideBrace = (braceSource as NSString).length - 1
        let split = EditorSmartEditing.smartNewline(
            in: braceSource,
            selection: NSRange(location: cursorInsideBrace, length: 0),
            indentStyle: .spaces(4)
        )
        let afterSplit = (braceSource as NSString).replacingCharacters(in: split.replaceRange, with: split.replacement)
        XCTAssertEqual(afterSplit, "    func demo() {\n        \n    }")
        XCTAssertEqual(split.newSelection.location, (braceSource as NSString).length - 1 + 1 + 8)

        // 3. Multi-line Tab & Shift+Tab
        let multi = "let a = 1\nlet b = 2\n"
        let tabEdit = EditorSmartEditing.smartTab(
            in: multi,
            selection: NSRange(location: 0, length: (multi as NSString).length),
            indentStyle: .spaces(2)
        )
        let indented = (multi as NSString).replacingCharacters(in: tabEdit.replaceRange, with: tabEdit.replacement)
        XCTAssertEqual(indented, "  let a = 1\n  let b = 2\n")

        let backtabEdit = EditorSmartEditing.smartBacktab(
            in: indented,
            selection: tabEdit.newSelection,
            indentStyle: .spaces(2)
        )
        XCTAssertNotNil(backtabEdit)
        let dedented = (indented as NSString).replacingCharacters(in: backtabEdit!.replaceRange, with: backtabEdit!.replacement)
        XCTAssertEqual(dedented, multi)

        // 4. Smart Backspace on leading spaces and empty pair
        let leading = "        "
        let bsSpaces = EditorSmartEditing.smartBackspace(in: leading, selection: NSRange(location: 8, length: 0), indentStyle: .spaces(4))
        XCTAssertEqual(bsSpaces?.replaceRange, NSRange(location: 4, length: 4))
        let emptyPair = "foo()"
        let bsPair = EditorSmartEditing.smartBackspace(in: emptyPair, selection: NSRange(location: 4, length: 0), indentStyle: .spaces(4))
        XCTAssertEqual(bsPair?.replaceRange, NSRange(location: 3, length: 2))

        // 5. Closing bracket auto-dedent
        let dedentSrc = "    func f() {\n        "
        let dedentBrace = EditorSmartEditing.smartTyping(
            character: "}",
            in: dedentSrc,
            selection: NSRange(location: (dedentSrc as NSString).length, length: 0),
            indentStyle: .spaces(4)
        )
        XCTAssertNotNil(dedentBrace)
        let afterDedent = (dedentSrc as NSString).replacingCharacters(in: dedentBrace!.replaceRange, with: dedentBrace!.replacement)
        XCTAssertEqual(afterDedent, "    func f() {\n    }")

        // 6. Toggle line comment (Cmd+/)
        let commentEdit = EditorSmartEditing.toggleLineComment(in: multi, selection: NSRange(location: 0, length: (multi as NSString).length), language: "swift")
        let commented = (multi as NSString).replacingCharacters(in: commentEdit!.replaceRange, with: commentEdit!.replacement)
        XCTAssertEqual(commented, "// let a = 1\n// let b = 2\n")
        let uncommentEdit = EditorSmartEditing.toggleLineComment(in: commented, selection: commentEdit!.newSelection, language: "swift")
        let uncommented = (commented as NSString).replacingCharacters(in: uncommentEdit!.replaceRange, with: uncommentEdit!.replacement)
        XCTAssertEqual(uncommented, multi)

        // 7. Duplicate line (Cmd+D) & Move lines (Opt+Shift+Up/Down)
        let dup = EditorSmartEditing.duplicateLineOrSelection(in: "let a = 1\nlet b = 2", selection: NSRange(location: 4, length: 0))
        let afterDup = ("let a = 1\nlet b = 2" as NSString).replacingCharacters(in: dup.replaceRange, with: dup.replacement)
        XCTAssertEqual(afterDup, "let a = 1\nlet a = 1\nlet b = 2")

        let moveDown = EditorSmartEditing.moveLines(in: "line1\nline2\nline3", selection: NSRange(location: 0, length: 0), direction: .down)
        XCTAssertEqual(("line1\nline2\nline3" as NSString).replacingCharacters(in: moveDown!.replaceRange, with: moveDown!.replacement), "line2\nline1\nline3")
    }

    func testCompletionEngineSuggestsNearbyIdentifiersAndKeywords() {
        let code = """
        func calculateTotalAmount(orderItems: [Int]) -> Int {
            let totalDiscount = 10
            let calc
        }
        """
        let cursor = (code as NSString).range(of: "let calc").location + 8
        let suggestion = EditorCompletionEngine.suggest(in: code, cursorUTF16: cursor, language: "swift")
        XCTAssertNotNil(suggestion)
        XCTAssertEqual(suggestion?.items.first?.text, "calculateTotalAmount")
        XCTAssertEqual(suggestion?.items.first?.kind, .identifier)

        // Keyword completion
        let kwCode = "ret"
        let kwSuggestion = EditorCompletionEngine.suggest(in: kwCode, cursorUTF16: 3, language: "swift")
        XCTAssertTrue(kwSuggestion?.items.contains(where: { $0.text == "return" && $0.kind == .keyword }) == true)
    }

    @MainActor
    func testRealAppKitWindowSmartEnterCompletionPopupAndUndo() throws {
        _ = NSApplication.shared

        var text = "func calculateTotal() "
        let surface = CodeEditorSurface(
            file: "/tmp/SmartDemo.swift",
            text: Binding(get: { text }, set: { text = $0 }),
            fontSize: 13,
            language: "swift",
            search: "",
            navigation: nil,
            onTextChange: { _ in },
            onSave: {}
        )
        let host = NSHostingView(rootView: surface)
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> EditorTextView? {
            if let tv = view as? EditorTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let tv = try XCTUnwrap(findTextView(in: host))
        XCTAssertTrue(window.makeFirstResponder(tv))
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))

        // Type `{` -> auto-closes to `{}` with cursor inside
        tv.insertText("{", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(tv.string, "func calculateTotal() {}")

        // Press Enter inside `{|}` -> IDEA 3-line split with 4-space indent
        tv.insertNewline(nil)
        XCTAssertEqual(tv.string, "func calculateTotal() {\n    \n}")

        // Type `calc` and trigger completion -> popup appears and Tab accepts `calculateTotal`
        tv.insertText("calc", replacementRange: NSRange(location: NSNotFound, length: 0))
        // Close the current run-loop undo group just like separate user keypresses do
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        tv.triggerCompletion(minPrefixLength: 2)
        XCTAssertTrue(tv.isCompletionPopupVisible)

        tv.insertTab(nil)
        XCTAssertFalse(tv.isCompletionPopupVisible)
        XCTAssertEqual(tv.string, "func calculateTotal() {\n    calculateTotal\n}")

        // Undo completion in one step
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        tv.undo(nil)
        XCTAssertEqual(tv.string, "func calculateTotal() {\n    calc\n}")
    }

    @MainActor
    func testFileLanguageResolverEncodingMarkdownAndTabularParsers() throws {
        // 1. Extensionless & dotfile language resolution
        XCTAssertEqual(FileLanguageResolver.resolve(path: "/repo/Dockerfile"), "dockerfile")
        XCTAssertEqual(FileLanguageResolver.resolve(path: "/repo/Dockerfile.prod"), "dockerfile")
        XCTAssertEqual(FileLanguageResolver.resolve(path: "/repo/Makefile"), "makefile")
        XCTAssertEqual(FileLanguageResolver.resolve(path: "/repo/.env.local"), "env")
        XCTAssertEqual(FileLanguageResolver.resolve(path: "/repo/.gitignore"), "gitignore")
        XCTAssertTrue(FileLanguageResolver.isMarkdown(path: "/repo/README.md"))
        XCTAssertTrue(FileLanguageResolver.isTabular(path: "/repo/data.csv"))
        XCTAssertTrue(FileLanguageResolver.isSVG(path: "/repo/logo.svg"))

        // 2. GB18030 legacy Chinese decoding
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let gbData = try XCTUnwrap("中文编码测试".data(using: gbEncoding))
        let decoded = FilePreviewReader.decodeText(gbData)
        XCTAssertEqual(decoded.encoding, .gb18030)
        XCTAssertEqual(decoded.text, "中文编码测试")

        // 3. Markdown block parser
        let md = """
        # 标题
        > 引用内容
        - [x] 已完成
        ```swift
        let x = 1
        ```
        | 列A | 列B |
        | --- | --- |
        | 1 | 2 |
        ---
        """
        let blocks = MarkdownBlockParser.parse(md)
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(blocks[0], .heading(level: 1, text: "标题"))
        XCTAssertEqual(blocks[1], .blockquote("引用内容"))
        XCTAssertEqual(blocks[2], .listItem(marker: "☑", text: "已完成", indent: 0))
        XCTAssertEqual(blocks[3], .codeBlock(language: "swift", code: "let x = 1"))
        XCTAssertEqual(blocks[4], .table(headers: ["列A", "列B"], rows: [["1", "2"]]))
        XCTAssertEqual(blocks[5], .divider)

        // 4. CSV parser with quoted commas
        let csv = "name,note\n\"Alice\",\"hello, world\"\nBob,ok\n"
        let table = TabularDataParser.parse(csv, delimiter: ",")
        XCTAssertEqual(table.headers, ["name", "note"])
        XCTAssertEqual(table.rows.count, 2)
        XCTAssertEqual(table.rows[0], ["Alice", "hello, world"])

        // 5. Lowercase SQL highlighting
        let sqlStyled = SyntaxHighlighter.attributed("select id from users where id = 1", language: "sql")
        let selectColor = sqlStyled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(selectColor, SyntaxPalette.keyword)
    }

    @MainActor
    func testJetBrainsCoreLanguageSyntaxHighlighting() {
        // Vue SFC section detection (<template> -> html, <script> -> ts, <style> -> css)
        let vueCode = """
        <template>
          <div @click="handleClick">{{ title }}</div>
        </template>
        <script setup lang="ts">
        const title = "hello"
        </script>
        <style scoped>
        .box { color: #ff0000; }
        </style>
        """
        let vueIndex = CodeSyntaxIndex.prepare(vueCode, language: "vue")
        let nsVue = vueCode as NSString
        XCTAssertEqual(vueIndex.sectionLanguage(at: nsVue.range(of: "<div").location), "html")
        XCTAssertEqual(vueIndex.sectionLanguage(at: nsVue.range(of: "const title").location), "ts")
        XCTAssertEqual(vueIndex.sectionLanguage(at: nsVue.range(of: "color:").location), "css")

        // React TSX: keyword + JSX tag + string
        let tsx = SyntaxHighlighter.attributed("const view = <Button label=\"ok\" />", language: "tsx")
        XCTAssertEqual(tsx.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, SyntaxPalette.keyword)
        let tagPos = ("const view = <Button label=\"ok\" />" as NSString).range(of: "<Button").location
        XCTAssertEqual(tsx.attribute(.foregroundColor, at: tagPos, effectiveRange: nil) as? NSColor, SyntaxPalette.tag)

        // Java: @Service annotation + public keyword + method call
        let javaLine = "@Service public void saveOrder() {}"
        let javaStyled = SyntaxHighlighter.attributed(javaLine, language: "java")
        XCTAssertEqual(javaStyled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, SyntaxPalette.annotation)
        let pubPos = (javaLine as NSString).range(of: "public").location
        XCTAssertEqual(javaStyled.attribute(.foregroundColor, at: pubPos, effectiveRange: nil) as? NSColor, SyntaxPalette.keyword)
        let methodPos = (javaLine as NSString).range(of: "saveOrder").location
        XCTAssertEqual(javaStyled.attribute(.foregroundColor, at: methodPos, effectiveRange: nil) as? NSColor, SyntaxPalette.function)

        // PHP: $user variable (property purple) + #[Route] attribute + keyword
        let phpLine = "#[Route] public function show($user) { return $user; }"
        let phpStyled = SyntaxHighlighter.attributed(phpLine, language: "php")
        XCTAssertEqual(phpStyled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, SyntaxPalette.annotation)
        let varPos = (phpLine as NSString).range(of: "$user").location
        XCTAssertEqual(phpStyled.attribute(.foregroundColor, at: varPos, effectiveRange: nil) as? NSColor, SyntaxPalette.property)

        // Go: defer keyword + function call
        let goLine = "defer file.Close()"
        let goStyled = SyntaxHighlighter.attributed(goLine, language: "go")
        XCTAssertEqual(goStyled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, SyntaxPalette.keyword)
        let closePos = (goLine as NSString).range(of: "Close").location
        XCTAssertEqual(goStyled.attribute(.foregroundColor, at: closePos, effectiveRange: nil) as? NSColor, SyntaxPalette.function)

        // JSON: key (property purple) vs string value (string green)
        let jsonLine = "  \"name\": \"codeflight\""
        let jsonStyled = SyntaxHighlighter.attributed(jsonLine, language: "json")
        let keyPos = (jsonLine as NSString).range(of: "\"name\"").location
        let valPos = (jsonLine as NSString).range(of: "\"codeflight\"").location
        XCTAssertEqual(jsonStyled.attribute(.foregroundColor, at: keyPos, effectiveRange: nil) as? NSColor, SyntaxPalette.property)
        XCTAssertEqual(jsonStyled.attribute(.foregroundColor, at: valPos, effectiveRange: nil) as? NSColor, SyntaxPalette.string)
    }

    @MainActor
    func testRapidProjectSwitchingNeverWipesOrCorruptsFilesOnDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-safety-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("projA")
        let dirB = root.appendingPathComponent("projB")
        let dirC = root.appendingPathComponent("projC")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let contentA = "<?php\nclass OrderService {\n    public function run() { return 1; }\n}\n"
        let contentB = "<template><div>Hello Vue</div></template>\n<script setup>\nconst x = 42\n</script>\n"
        let contentC = "package main\nfunc main() { println(\"safe\") }\n"

        let fileA = try FileManagementService.createFile(named: "OrderService.php", inDirectory: dirA, initialContent: contentA)
        let fileB = try FileManagementService.createFile(named: "App.vue", inDirectory: dirB, initialContent: contentB)
        let fileC = try FileManagementService.createFile(named: "main.go", inDirectory: dirC, initialContent: contentC)

        let model = WorkbenchModel()
        let projA = Project(name: "projA", path: dirA.path)
        let projB = Project(name: "projB", path: dirB.path)
        let projC = Project(name: "projC", path: dirC.path)
        model.projects = [projA, projB, projC]
        model.selectedProjectID = projA.id
        model.openFilePath(fileA.path)

        // Rapidly switch back and forth 15 times before/during async file loads,
        // including simulated stale cross-file updates and spurious flushAutoSave calls.
        let sequence = [projB, projC, projA, projB, projA, projC, projB, projA, projC, projA, projB, projC, projA, projB, projA]
        for target in sequence {
            model.selectProject(target)
            // Simulate a stale empty update from another file path
            model.updateEditorDraft("", forFile: "/nonexistent/stale.php", debounceNanoseconds: 5_000_000)
            // Simulate a spurious editorDraft divergence without user edit
            model.editorDraft = ""
            XCTAssertFalse(model.hasUnsavedEdits)
            _ = model.flushAutoSave(forceOverwrite: false, scheduleGitRefresh: false)
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Wait past any pending async tasks / debounces
        try await Task.sleep(nanoseconds: 250_000_000)

        // CRITICAL INVARIANT: Every single file on disk MUST retain 100% of its original content!
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), contentA)
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), contentB)
        XCTAssertEqual(try String(contentsOf: fileC, encoding: .utf8), contentC)
    }

    @MainActor
    func testExternalEditWhileInAnotherProjectCloseProjectFlushAndGB18030Preservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-safety2-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("projA")
        let dirB = root.appendingPathComponent("projB")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = try FileManagementService.createFile(named: "service.go", inDirectory: dirA, initialContent: "package main\n// v1\n")
        _ = try FileManagementService.createFile(named: "index.ts", inDirectory: dirB, initialContent: "export const ok = true\n")

        let model = WorkbenchModel()
        let projA = Project(name: "projA", path: dirA.path)
        let projB = Project(name: "projB", path: dirB.path)
        model.projects = [projA, projB]
        model.selectedProjectID = projA.id
        model.openFilePath(fileA.path)
        for _ in 0..<100 {
            if model.filePreviewDocument != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.fileContent, "package main\n// v1\n")

        // Switch to projB (snapshots projA with v1 + v1 revision)
        model.selectProject(projB)

        // While user is in projB, external AI tool updates projA/service.go to v2
        try await Task.sleep(nanoseconds: 50_000_000)
        try FileManagementService.writeText("package main\n// v2 from AI\n", to: fileA.path)

        // Switch back to projA -> MUST detect stale snapshot and reload v2 from disk (never keep v1!)
        model.selectProject(projA)
        for _ in 0..<100 {
            if model.fileContent == "package main\n// v2 from AI\n" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.fileContent, "package main\n// v2 from AI\n")
        XCTAssertEqual(model.editorDraft, "package main\n// v2 from AI\n")

        // Edit in projA with long debounce and immediately closeProject -> MUST flush to disk!
        model.updateEditorDraft("package main\n// v3 user edit\n", forFile: fileA.path, debounceNanoseconds: 10_000_000_000)
        XCTAssertTrue(model.hasUnsavedEdits)
        model.closeProject(projA.id)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "package main\n// v3 user edit\n")

        // Legacy GB18030 file edited and saved MUST stay GB18030
        let gbFile = dirB.appendingPathComponent("legacy.sql")
        try FileManagementService.writeText("select '中文原样'", to: gbFile.path, encoding: .gb18030)
        let gbData = try Data(contentsOf: gbFile)
        XCTAssertNil(String(data: gbData, encoding: .utf8))
        let decoded = FilePreviewReader.decodeText(gbData)
        XCTAssertEqual(decoded.encoding, .gb18030)
        XCTAssertEqual(decoded.text, "select '中文原样'")

        // Executable script (+x, 0755) MUST preserve POSIX permissions after atomic write
        let scriptFile = try FileManagementService.createFile(named: "deploy.sh", inDirectory: dirB, initialContent: "#!/bin/sh\necho v1\n")
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: scriptFile.path)
        try FileManagementService.writeText("#!/bin/sh\necho v2\n", to: scriptFile.path)
        let perms = (try FileManager.default.attributesOfItem(atPath: scriptFile.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o755)

        // Writing through a symlink MUST update the target and keep the symlink intact
        let linkURL = dirB.appendingPathComponent("deploy-link.sh")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: scriptFile)
        try FileManagementService.writeText("#!/bin/sh\necho v3\n", to: linkURL.path)
        let linkAttrs = try FileManager.default.attributesOfItem(atPath: linkURL.path)
        XCTAssertEqual(linkAttrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(try String(contentsOf: scriptFile, encoding: .utf8), "#!/bin/sh\necho v3\n")
    }
}
