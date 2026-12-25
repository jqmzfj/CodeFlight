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
    func testMultiFileTabsAndEditSaveFlow() throws {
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

        // Edit in place (IDEA-style, no mode switch needed) and auto-save
        model.fileContent = "let b = 2"
        model.editorDraft = "let b = 2"
        model.filePreviewDocument = FilePreviewDocument(text: "let b = 2", kind: .text)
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
}
