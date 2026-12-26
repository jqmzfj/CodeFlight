import XCTest
@testable import CodeFlightApp

final class ProjectTextSearchAndReplaceTests: XCTestCase {
    func testParseLineColumnHandlesLineAndLineColumnFormats() {
        let single = EditorReplaceEngine.parseLineColumn("42")
        XCTAssertEqual(single?.line, 42)
        XCTAssertNil(single?.column)

        let colon = EditorReplaceEngine.parseLineColumn("128:15")
        XCTAssertEqual(colon?.line, 128)
        XCTAssertEqual(colon?.column, 15)

        let comma = EditorReplaceEngine.parseLineColumn(" 7, 3 ")
        XCTAssertEqual(comma?.line, 7)
        XCTAssertEqual(comma?.column, 3)

        XCTAssertNil(EditorReplaceEngine.parseLineColumn(""))
        XCTAssertNil(EditorReplaceEngine.parseLineColumn("0"))
        XCTAssertNil(EditorReplaceEngine.parseLineColumn("abc"))
    }

    func testReplaceNextAndReplaceAllPreventInfiniteExpansionAndRespectCase() {
        let source = "foo Bar FOO bar"
        let nextInsensitive = EditorReplaceEngine.replaceNext(in: source, query: "FOO", replacement: "baz", caseSensitive: false)
        XCTAssertTrue(nextInsensitive.replaced)
        XCTAssertEqual(nextInsensitive.updated, "baz Bar FOO bar")

        let nextSensitive = EditorReplaceEngine.replaceNext(in: source, query: "FOO", replacement: "baz", caseSensitive: true)
        XCTAssertTrue(nextSensitive.replaced)
        XCTAssertEqual(nextSensitive.updated, "foo Bar baz bar")

        // Replacing "a" with "aa" must terminate after replacing each original occurrence once.
        let expanded = EditorReplaceEngine.replaceAll(in: "aba", query: "a", replacement: "aa", caseSensitive: true)
        XCTAssertEqual(expanded.count, 2)
        XCTAssertEqual(expanded.updated, "aabaa")

        let allInsensitive = EditorReplaceEngine.replaceAll(in: source, query: "bar", replacement: "qux", caseSensitive: false)
        XCTAssertEqual(allInsensitive.count, 2)
        XCTAssertEqual(allInsensitive.updated, "foo qux FOO qux")
    }

    func testParseGitGrepOutputHandlesColonsInCodeSnippets() {
        let sample = """
        Sources/App.swift:12:9:let url = "https://example.com:8080/api"
        web/App.vue:4:3:<div :class="active">hello</div>
        """
        let matches = ProjectTextSearchService.parseGitGrepOutput(sample, projectPath: "/repo")
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches[0].relativePath, "Sources/App.swift")
        XCTAssertEqual(matches[0].line, 12)
        XCTAssertEqual(matches[0].column, 9)
        XCTAssertEqual(matches[0].snippet, "let url = \"https://example.com:8080/api\"")
        XCTAssertEqual(matches[1].relativePath, "web/App.vue")
        XCTAssertEqual(matches[1].line, 4)
        XCTAssertEqual(matches[1].column, 3)
    }

    func testProjectSearchWorksInGitRepoWithGlobAndRegexAndInPlainDirectory() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".project-text-search-test-" + UUID().uuidString)
        let gitRepo = root.appendingPathComponent("git-proj")
        let plainDir = root.appendingPathComponent("plain-proj")
        let skippedNodeModules = plainDir.appendingPathComponent("node_modules/pkg")
        try FileManager.default.createDirectory(at: gitRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skippedNodeModules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Seed Git repo
        try Data("func fetchOrderList() {\n    let endpoint = \"/api/orders\"\n}\n".utf8).write(to: gitRepo.appendingPathComponent("OrderService.swift"))
        try Data("<template><div>{{ fetchOrderList }}</div></template>\n".utf8).write(to: gitRepo.appendingPathComponent("Orders.vue"))
        let initRes = await CommandRunner.run(command: "git init -q -b main && git config user.name Test && git config user.email test@example.com && git add . && git commit -qm init", cwd: gitRepo.path)
        XCTAssertEqual(initRes.status, 0, initRes.output)

        // Literal search across both files
        let allMatches = await ProjectTextSearchService.search(query: "fetchOrderList", in: gitRepo.path)
        XCTAssertEqual(allMatches.count, 2)

        // Glob-filtered search (*.vue only)
        let vueOnly = await ProjectTextSearchService.search(query: "fetchOrderList", in: gitRepo.path, fileGlob: "*.vue")
        XCTAssertEqual(vueOnly.count, 1)
        XCTAssertEqual(vueOnly.first?.relativePath, "Orders.vue")

        // Regex search
        let regexMatches = await ProjectTextSearchService.search(query: "/api/[a-z]+", in: gitRepo.path, isRegex: true)
        XCTAssertEqual(regexMatches.count, 1)
        XCTAssertEqual(regexMatches.first?.line, 2)

        // Plain non-git directory search must skip node_modules
        try Data("const targetToken = 123;\n".utf8).write(to: plainDir.appendingPathComponent("index.js"))
        try Data("const targetToken = 999;\n".utf8).write(to: skippedNodeModules.appendingPathComponent("lib.js"))
        let plainMatches = await ProjectTextSearchService.search(query: "targetToken", in: plainDir.path)
        XCTAssertEqual(plainMatches.count, 1)
        XCTAssertEqual(plainMatches.first?.relativePath, "index.js")
    }
}
