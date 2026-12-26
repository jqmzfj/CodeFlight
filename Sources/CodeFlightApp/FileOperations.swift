import Foundation

enum FileManagementError: LocalizedError, Equatable {
    case invalidName
    case alreadyExists(String)
    case notFound(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidName:
            return "名称无效，不能包含路径分隔符或相对路径。 / Invalid name."
        case .alreadyExists(let name):
            return "“\(name)”已存在。 / ‘\(name)’ already exists."
        case .notFound(let name):
            return "找不到“\(name)”。 / ‘\(name)’ was not found."
        case .operationFailed(let detail):
            return detail
        }
    }
}

/// Safe, validated file management operations for the project navigator.
/// Deletions always move items to the macOS Trash rather than unlinking permanently.
enum FileManagementService {
    static func validateName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else { return nil }
        return trimmed
    }

    static func createFile(named rawName: String, inDirectory directory: URL, initialContent: String = "") throws -> URL {
        guard let name = validateName(rawName) else { throw FileManagementError.invalidName }
        let destination = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw FileManagementError.alreadyExists(name)
        }
        do {
            try Data(initialContent.utf8).write(to: destination, options: .atomic)
            return destination
        } catch {
            throw FileManagementError.operationFailed(error.localizedDescription)
        }
    }

    static func createFolder(named rawName: String, inDirectory directory: URL) throws -> URL {
        guard let name = validateName(rawName) else { throw FileManagementError.invalidName }
        let destination = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw FileManagementError.alreadyExists(name)
        }
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            return destination
        } catch {
            throw FileManagementError.operationFailed(error.localizedDescription)
        }
    }

    static func renameItem(at source: URL, toNewName rawName: String) throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw FileManagementError.notFound(source.lastPathComponent)
        }
        guard let name = validateName(rawName) else { throw FileManagementError.invalidName }
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        if destination.standardizedFileURL == source.standardizedFileURL {
            return source
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw FileManagementError.alreadyExists(name)
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        } catch {
            throw FileManagementError.operationFailed(error.localizedDescription)
        }
    }

    @discardableResult
    static func trashItem(at url: URL) throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FileManagementError.notFound(url.lastPathComponent)
        }
        do {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            return trashed as URL?
        } catch {
            throw FileManagementError.operationFailed(error.localizedDescription)
        }
    }

    static func writeText(_ content: String, to path: String, encoding: FileTextEncoding = .utf8) throws {
        // Resolve symlinks so atomic writes update the target file instead of
        // replacing a symlink with a regular file, and preserve POSIX permissions (e.g. +x scripts).
        let rawURL = URL(fileURLWithPath: path)
        let targetURL = rawURL.resolvingSymlinksInPath()
        let existingPermissions = (try? FileManager.default.attributesOfItem(atPath: targetURL.path)[.posixPermissions]) as? NSNumber

        let data: Data
        switch encoding {
        case .utf8:
            data = Data(content.utf8)
        case .utf16:
            data = content.data(using: .utf16) ?? Data(content.utf8)
        case .gb18030:
            let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            data = content.data(using: gb) ?? Data(content.utf8)
        case .latin1:
            data = content.data(using: .isoLatin1) ?? Data(content.utf8)
        }
        do {
            try data.write(to: targetURL, options: .atomic)
            if let existingPermissions {
                try? FileManager.default.setAttributes([.posixPermissions: existingPermissions], ofItemAtPath: targetURL.path)
            }
        } catch {
            throw FileManagementError.operationFailed(error.localizedDescription)
        }
    }
}
