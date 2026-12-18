import AppKit
import SwiftUI

/// Durable application-owned files. User exports and macOS-managed state
/// (TCC, window restoration, login items) remain under their existing owners.
nonisolated enum AppData {
    static let root: URL = {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        // A test host or standalone preview must not migrate the installed app.
        guard Bundle.main.bundleIdentifier == "com.easy.EasyMacTool",
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return fm.temporaryDirectory.appendingPathComponent("EasyMacTool-tests-\(getpid())", isDirectory: true)
        }
        return support.appendingPathComponent("EasyMacTool", isDirectory: true)
    }()
    static let clipboard = root.appendingPathComponent("Clipboard", isDirectory: true)
    static let input = root.appendingPathComponent("MouseKeyboard", isDirectory: true)
    static let recovery = root.appendingPathComponent("Recording Recovery", isDirectory: true)

    static func create(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}

nonisolated protocol SettingsBacking {
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
}
extension UserDefaults: SettingsBacking {}

/// One atomic property list per module. Access from the HID worker and the
/// main thread is serialized. No reads or writes occur in the event tap.
nonisolated final class ModuleStore: SettingsBacking, @unchecked Sendable {
    static let shared: ModuleStore = {
        let domain = Bundle.main.bundleIdentifier
        let production = domain == "com.easy.EasyMacTool"
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        return ModuleStore(root: AppData.root, legacy: production ? .standard : nil,
                           domain: production ? domain : nil)
    }()

    private let root: URL
    private let lock = NSLock()
    private var values = [String: [String: Any]]()
    private var unreadable = Set<String>()
    private let fm = FileManager.default
    private(set) var migrationError: String?

    private static func module(_ key: String) -> String {
        if key.hasPrefix("input.") || key.hasPrefix("mouse.") { return "MouseKeyboard" }
        if key.hasPrefix("appSettings.") { return "Settings" }
        if key.hasPrefix("emt.") { return "Permissions" }
        return "Capture"
    }

    private static func owned(_ key: String) -> Bool {
        if module(key) != "Capture" { return true }
        return ["appLanguage", "askSaveLocation", "autoRevealSavedFiles", "beautify", "clipboard",
                "colorPicker", "countdownSeconds", "doubleTapInterval", "editor.", "fileSave", "filename",
                "history", "imageFilename", "imageMerge", "last", "magnifierLens", "mosaic", "nextHistory",
                "penColor", "penWidth", "pin", "previousHistory", "recentEmojis", "recording", "saveHotkey",
                "screenshot", "selectionAspect", "showMenuBar", "windowShadow"].contains { key.hasPrefix($0) }
    }

    init(root: URL, legacy: UserDefaults? = nil, domain: String? = nil) {
        self.root = root
        for module in ["Settings", "MouseKeyboard", "Capture", "Permissions"] {
            let url = file(module)
            guard fm.fileExists(atPath: url.path) else { continue }
            do {
                let data = try Data(contentsOf: url)
                guard let loaded = try PropertyListSerialization.propertyList(from: data, format: nil)
                        as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                values[module] = loaded
            } catch {
                unreadable.insert(module)
                migrationError = "无法读取 \(url.path)，已保留原文件。"
            }
        }
        guard let legacy, let domain else { return }
        let old = (legacy.persistentDomain(forName: domain) ?? [:]).filter { Self.owned($0.key) }
        for (key, value) in old where values[Self.module(key)]?[key] == nil {
            values[Self.module(key), default: [:]][key] = value
        }
        guard unreadable.isEmpty else { return }
        do {
            let backup = root.appendingPathComponent("Backups/Pre-1.2.2", isDirectory: true)
            if !old.isEmpty {
                try Self.save(old, at: backup.appendingPathComponent("preferences.plist"), preserve: true)
                for module in Set(old.keys.map(Self.module)) {
                    try Self.save(values[module] ?? [:], at: file(module))
                }
            }
            // Preserve both files even when the old defaults and mirror disagree.
            for name in ["input.json", "input.previous.json"] {
                let original = root.appendingPathComponent(name)
                guard fm.fileExists(atPath: original.path) else { continue }
                let bytes = try Data(contentsOf: original)
                let destination = root.appendingPathComponent("MouseKeyboard/\(name)")
                try AppData.create(destination.deletingLastPathComponent())
                if !fm.fileExists(atPath: destination.path) {
                    try bytes.write(to: destination, options: .atomic)
                    guard try Data(contentsOf: destination) == bytes else { throw CocoaError(.fileWriteUnknown) }
                }
                try AppData.create(backup)
                let saved = backup.appendingPathComponent(name)
                try fm.moveItem(at: original, to: fm.fileExists(atPath: saved.path)
                                ? backup.appendingPathComponent(UUID().uuidString + "-" + name) : saved)
            }
            // Only retire app-owned preferences after the backup and every
            // destination have been read back successfully.
            for key in old.keys { legacy.removeObject(forKey: key) }
        } catch {
            migrationError = "数据迁移未完成，旧配置已保留。\(error.localizedDescription)"
            NSLog("%@", migrationError ?? "")
        }
    }

    private func file(_ module: String) -> URL {
        root.appendingPathComponent(module).appendingPathComponent("preferences.plist")
    }

    private static func save(_ dict: [String: Any], at url: URL, preserve: Bool = false) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try AppData.create(url.deletingLastPathComponent())
        var target = url
        if preserve && FileManager.default.fileExists(atPath: url.path) {
            if try Data(contentsOf: url) == data { return }
            target = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".plist")
        }
        try data.write(to: target, options: .atomic)
        guard try Data(contentsOf: target) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    func object(forKey key: String) -> Any? { lock.withLock { values[Self.module(key)]?[key] } }
    func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    func removeObject(forKey key: String) { set(nil, forKey: key) }

    func set(_ value: Any?, forKey key: String) {
        lock.withLock {
            let module = Self.module(key)
            guard !unreadable.contains(module) else { return }
            var dict = values[module] ?? [:]
            dict[key] = value
            do {
                try Self.save(dict, at: file(module))
                values[module] = dict
            } catch { NSLog("Cannot save %@ settings: %@", module, error.localizedDescription) }
        }
    }
}

struct StoragePathRow: View {
    let title: String
    let url: URL
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(title, systemImage: "folder").font(.headline)
                Spacer()
                Button("在访达中打开") {
                    do {
                        try AppData.create(url)
                        guard NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadNoPermission) }
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }
            }
            Text(url.path).font(.system(size: 12, design: .monospaced))
                .foregroundStyle(DesignTokens.Aurora.muted).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(DesignTokens.Colors.error) }
        }
    }
}
