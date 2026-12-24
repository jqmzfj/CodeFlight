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

        // Edit and save file B
        model.fileContent = "let b = 2"
        model.filePreviewDocument = FilePreviewDocument(text: "let b = 2", kind: .text)
        XCTAssertTrue(model.canEditCurrentFile)
        model.beginEditingCurrentFile()
        XCTAssertTrue(model.isEditingFile)
        XCTAssertFalse(model.hasUnsavedEdits)

        model.editorDraft = "let b = 42"
        XCTAssertTrue(model.hasUnsavedEdits)
        XCTAssertTrue(model.saveCurrentFile())
        XCTAssertFalse(model.hasUnsavedEdits)
        XCTAssertEqual(model.fileContent, "let b = 42")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 42")

        model.finishEditingCurrentFile()
        XCTAssertFalse(model.isEditingFile)

        // Close other tabs keeping B
        model.closeOtherOpenFiles(keeping: fileB.path)
        XCTAssertEqual(model.openFiles, [fileB.path])
    }
}
