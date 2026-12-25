import Foundation

enum FileTextEncoding: String, Equatable, Sendable {
    case utf8 = "UTF-8"
    case gb18030 = "GB18030"
    case utf16 = "UTF-16"
    case latin1 = "ISO-8859-1"
}

enum FilePreviewKind: Equatable, Sendable {
    case text
    case empty
    case image
    case pdf
    case quickLook
    case binary
    case unreadable(String)
}

struct FilePreviewDocument: Equatable, Sendable {
    typealias Kind = FilePreviewKind
    var text: String
    var kind: Kind = .text
    var truncated = false
    var encoding: FileTextEncoding = .utf8
}

/// Resolves canonical syntax language from both file extension and well-known
/// extensionless/dot filenames (Dockerfile, Makefile, .env, .gitignore, etc.).
enum FileLanguageResolver {
    static func resolve(path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()

        if name == "dockerfile" || name.hasPrefix("dockerfile.") { return "dockerfile" }
        if name == "makefile" || name == "gnumakefile" || name == "cmakelists.txt" { return "makefile" }
        if name == ".gitignore" || name == ".dockerignore" || name == ".npmignore" || name == ".eslintignore" { return "gitignore" }
        if name == ".env" || name.hasPrefix(".env.") { return "env" }
        if name == ".editorconfig" || name == "gitconfig" || name == ".gitconfig" { return "ini" }
        if name == "nginx.conf" || ext == "nginx" { return "conf" }
        if name == "podfile" || name == "gemfile" || name == "fastfile" || name == "vagrantfile" { return "rb" }
        if name == "jenkinsfile" { return "groovy" }
        if name == "procfile" { return "yaml" }

        if !ext.isEmpty { return ext }
        return ""
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "ico", "bmp", "tif", "tiff", "icns"]
    static let pdfExtensions: Set<String> = ["pdf"]
    static let quickLookExtensions: Set<String> = [
        "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "pages", "numbers", "key", "rtf", "rtfd",
        "mp4", "mov", "m4v", "mp3", "m4a", "wav", "aac", "flac",
        "ttf", "otf", "woff", "woff2", "usdz", "obj"
    ]
    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    static let tabularExtensions: Set<String> = ["csv", "tsv"]

    static func isMarkdown(path: String) -> Bool {
        markdownExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func isTabular(path: String) -> Bool {
        tabularExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func isSVG(path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension.lowercased() == "svg"
    }
}

/// Reads a bounded prefix, including for sparse or multi-gigabyte files.
/// Supports UTF-8 (primary), UTF-16 BOM, GB18030 (Chinese legacy files),
/// and ISO-8859-1 fallback, plus native detection for images, PDFs, and Quick Look media.
enum FilePreviewReader {
    static let byteLimit = 2 * 1024 * 1024
    static let fullReadLimit = 8 * 1024 * 1024
    static let streamChunkSize = 1024 * 1024
    static let streamLimit = 32 * 1024 * 1024
    static func readRange(path: String, offset: UInt64, count: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return Data() }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: offset); return try handle.read(upToCount: count) ?? Data() } catch { return Data() }
    }
    static func fileSize(path: String) -> UInt64 { (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0 }

    static func decodeText(_ data: Data) -> (text: String, encoding: FileTextEncoding) {
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, .utf8)
        }
        // Check UTF-16 BOM
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF),
               let utf16 = String(data: data, encoding: .utf16) {
                return (utf16, .utf16)
            }
        }
        // Fallback to GB18030 (superset of GBK / GB2312, very common in legacy Chinese code/SQL/CSV)
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbText = String(data: data, encoding: gbEncoding) {
            return (gbText, .gb18030)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return (latin1, .latin1)
        }
        return (String(decoding: data, as: UTF8.self), .utf8)
    }

    static func read(path: String) -> FilePreviewDocument {
        do {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard attributes.isRegularFile == true else { return FilePreviewDocument(text: "", kind: .binary) }

            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            if FileLanguageResolver.imageExtensions.contains(ext) {
                return FilePreviewDocument(text: "", kind: .image)
            }
            if FileLanguageResolver.pdfExtensions.contains(ext) {
                return FilePreviewDocument(text: "", kind: .pdf)
            }
            if FileLanguageResolver.quickLookExtensions.contains(ext) {
                return FilePreviewDocument(text: "", kind: .quickLook)
            }

            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            if size == 0 { return FilePreviewDocument(text: "", kind: .empty) }
            let readLimit = size <= UInt64(fullReadLimit) ? Int(size) : byteLimit
            let data = try handle.read(upToCount: readLimit + 1) ?? Data()

            // Allow UTF-16 BOM text files even though they contain 0x00 bytes
            let hasUTF16BOM = data.count >= 2 && (
                (data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xFE) ||
                (data[data.startIndex] == 0xFE && data[data.index(after: data.startIndex)] == 0xFF)
            )
            if !hasUTF16BOM && data.prefix(8192).contains(0) {
                return FilePreviewDocument(text: "", kind: .binary)
            }
            let truncated = data.count > readLimit
            let decoded = decodeText(Data(data.prefix(readLimit)))
            return FilePreviewDocument(text: decoded.text, kind: .text, truncated: truncated, encoding: decoded.encoding)
        } catch { return FilePreviewDocument(text: "", kind: .unreadable(error.localizedDescription)) }
    }
}

struct FileRevision: Equatable, Sendable {
    let modified: Date?
    let size: UInt64
    let inode: UInt64
    static func read(_ path: String) -> FileRevision? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return FileRevision(modified: attributes[.modificationDate] as? Date,
                            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }
}

actor PreviewCache {
    static let shared = PreviewCache()
    private let capacity = 64 * 1024 * 1024
    private var values: [String: (document: FilePreviewDocument, bytes: Int, revision: FileRevision)] = [:]
    private var order: [String] = []
    private var totalBytes = 0

    func value(for path: String) -> FilePreviewDocument? {
        guard let entry = values[path] else { return nil }
        guard FileRevision.read(path) == entry.revision else {
            values.removeValue(forKey: path)
            order.removeAll { $0 == path }
            totalBytes -= entry.bytes
            return nil
        }
        touch(path)
        return entry.document
    }

    func insert(_ document: FilePreviewDocument, for path: String, revision: FileRevision?) {
        if case .unreadable = document.kind { return }
        guard let revision, FileRevision.read(path) == revision else { return }
        let bytes = document.text.utf8.count
        guard bytes <= capacity else { return }
        if let old = values.removeValue(forKey: path) { totalBytes -= old.bytes }
        values[path] = (document, bytes, revision)
        totalBytes += bytes
        touch(path)
        while totalBytes > capacity || order.count > 32, let oldest = order.first {
            order.removeFirst()
            if let removed = values.removeValue(forKey: oldest) { totalBytes -= removed.bytes }
        }
    }

    func invalidate(path: String) {
        if let removed = values.removeValue(forKey: path) {
            totalBytes -= removed.bytes
        }
        order.removeAll { $0 == path }
    }

    private func touch(_ path: String) {
        order.removeAll { $0 == path }
        order.append(path)
    }
}

/// Presentation limits keep minified files from creating an enormous text
/// layout. The source file and the bounded raw preview remain unchanged.
enum PreviewLinePolicy {
    static let maximumLineBytes = 32 * 1024
    static let maximumLines = 100_000
    static let pageSize = 10_000
    static func lines(in text: String) -> [String] {
        let parts = text.split(separator: "\n", maxSplits: maximumLines, omittingEmptySubsequences: false)
        var lines: [String] = []
        lines.reserveCapacity(min(parts.count, maximumLines) + 1)
        for part in parts.prefix(maximumLines) {
            if Task.isCancelled { return [] }
            if part.utf8.count > maximumLineBytes {
                lines.append(String(decoding: part.utf8.prefix(maximumLineBytes), as: UTF8.self) + " … [本行过长，仅预览前 32 KB / Long line: first 32 KB]")
            } else { lines.append(String(part)) }
        }
        if parts.count > maximumLines { lines.append("// 行数过多，仅预览前 100,000 行 / Preview limited to 100,000 lines") }
        return lines
    }
}
