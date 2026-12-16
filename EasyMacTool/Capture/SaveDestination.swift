import Darwin
import Foundation

nonisolated enum SaveDestination {
    static func displayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    static func stagingFile(for destination: URL) throws -> URL {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stagingDirectory = directory.appendingPathComponent(".EasyMacTool-\(UUID().uuidString)",
                                                                 isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: false)
        return stagingDirectory.appendingPathComponent(destination.lastPathComponent)
    }

    static func save(to destination: URL, replacing: Bool = false,
                     write: (URL) throws -> Void) throws -> URL {
        let staged = try stagingFile(for: destination)
        defer { discardStagingFile(staged) }
        try write(staged)
        return try commit(staged, to: destination, replacing: replacing)
    }

    static func discardStagingFile(_ staged: URL) {
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }

    static func removeSource(_ source: URL, afterSavingTo destination: URL) {
        var original = stat()
        var saved = stat()
        // A save panel can return the recovery file itself, including through
        // an alternate path or different casing on the same volume.
        guard stat(source.path, &original) == 0, stat(destination.path, &saved) == 0,
              original.st_dev != saved.st_dev || original.st_ino != saved.st_ino else { return }
        try? FileManager.default.removeItem(at: source)
    }

    static func commit(_ staged: URL, to destination: URL, replacing: Bool = false) throws -> URL {
        let directory = destination.deletingLastPathComponent()
        let (rawBase, fileExtension) = splitFileName(destination.lastPathComponent)
        let base = rawBase.isEmpty ? "EasyMacTool" : rawBase
        let extensionSuffix = fileExtension.isEmpty ? "" : ".\(fileExtension)"
        for index in 1...1000 {
            let candidate: URL
            switch index {
            case 1: candidate = destination
            case 1000: candidate = directory.appendingPathComponent("\(base)-\(UUID().uuidString)\(extensionSuffix)")
            default: candidate = directory.appendingPathComponent("\(base) \(index)\(extensionSuffix)")
            }
            let errorCode = staged.withUnsafeFileSystemRepresentation { source in
                candidate.withUnsafeFileSystemRepresentation { target in
                    guard let source, let target else { return EINVAL }
                    let result = replacing ? rename(source, target) : renamex_np(source, target, UInt32(RENAME_EXCL))
                    return result == 0 ? 0 : errno
                }
            }
            if errorCode == 0 { return candidate }
            if !replacing, errorCode == EEXIST, index < 1000 { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorCode),
                          userInfo: [NSFilePathErrorKey: candidate.path])
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func splitFileName(_ fileName: String) -> (base: String, fileExtension: String) {
        let compressedSuffix = ".compressed.png"
        if fileName.lowercased().hasSuffix(compressedSuffix) {
            let end = fileName.index(fileName.endIndex, offsetBy: -compressedSuffix.count)
            return (String(fileName[..<end]), "compressed.png")
        }

        let nsName = fileName as NSString
        return (nsName.deletingPathExtension, nsName.pathExtension)
    }
}
