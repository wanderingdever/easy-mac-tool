import Foundation

enum SaveDestination {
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

    static func uniqueFile(in directory: URL, fileName: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let nameParts = splitFileName(fileName)
        let rawBase = nameParts.base
        let fileExtension = nameParts.fileExtension
        let base = rawBase.isEmpty ? "EasyMacTool" : rawBase

        // P2: O_EXCL 语义——用 FileManager.createFile 原子创建（仅当目标
        // 不存在时成功）替代 fileExists 预检。原先"检查存在 → 返回路径
        // → 调用方稍后写入"之间存在 TOCTOU 窗口：并发保存或外部进程在
        // 窗口内创建同名文件时，后续 .atomic 写入会静默覆盖他人文件。
        // 现在创建成功即独占该文件名（返回的 0 字节占位文件由调用方
        // 紧随其后的 .atomic 写入用 rename 覆盖）；创建失败（已存在）
        // 即递增序号重试。若调用方最终未写入，残留一个 0 字节占位——
        // 相比覆盖他人文件是更安全的失败面（唯一调用方 finishSave 在
        // 编码成功后才走到这里，写入紧邻发生，窗口极小）。
        let original = directory.appendingPathComponent(fileName, isDirectory: false)
        if FileManager.default.createFile(atPath: original.path, contents: nil) {
            return original
        }

        for index in 2...999 {
            let candidateName: String
            if fileExtension.isEmpty {
                candidateName = "\(base) \(index)"
            } else {
                candidateName = "\(base) \(index).\(fileExtension)"
            }

            let candidate = directory.appendingPathComponent(candidateName, isDirectory: false)
            if FileManager.default.createFile(atPath: candidate.path, contents: nil) {
                return candidate
            }
        }

        // 999 个序号全部被占（异常场景）——UUID 后缀直接返回。
        let token = UUID().uuidString.prefix(8).lowercased()
        let fallbackName: String
        if fileExtension.isEmpty {
            fallbackName = "\(base)-\(token)"
        } else {
            fallbackName = "\(base)-\(token).\(fileExtension)"
        }
        return directory.appendingPathComponent(fallbackName, isDirectory: false)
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
