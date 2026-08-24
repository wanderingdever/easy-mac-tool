import Foundation

/// Resolves UI strings from the per-language `.lproj` bundles shipped inside
/// `EasyMacTool.app/Contents/Resources/`.
///
/// The app has an in-app language picker, so we can't lean on
/// `NSLocalizedString` — that keys off the *system* locale. Instead we load the
/// `.lproj` bundle for the user's chosen `AppLanguage` explicitly and look keys
/// up there, which also lets language changes take effect live.
enum Localizer {
    /// Sentinel returned by `localizedString` when a key is absent — distinct
    /// from any real value so we can detect misses and fall back.
    private static let missing = "\u{0}EasyMacTool.l10n.missing\u{0}"

    /// (language, resolved bundle) — recomputed only when the language changes.
    ///
    /// P2: 锁保护——静态 var 无锁读写是数据竞争（后台路径调用
    /// Localizer.string 时）。NSLock 保证读写互斥，命中路径仅一次
    /// 加解锁，成本可忽略；Bundle 解析（首次含磁盘 IO）放锁外避免长持锁。
    private nonisolated(unsafe) static var cache: (lang: AppLanguage, bundle: Bundle)?
    private static let cacheLock = NSLock()

    private static func bundle(for lang: AppLanguage) -> Bundle {
        cacheLock.lock()
        let cached = cache
        cacheLock.unlock()
        if let cached, cached.lang == lang { return cached.bundle }

        let resolved: Bundle
        if let path = Bundle.main.path(forResource: lang.lprojName, ofType: "lproj"),
           let lproj = Bundle(path: path) {
            resolved = lproj
        } else if let sourceLproj = sourceTreeBundle(for: lang) {
            resolved = sourceLproj
        } else {
            // Running unbundled (e.g. `swift run`) — no .lproj on disk.
            resolved = .main
        }

        cacheLock.lock()
        cache = (lang, resolved)
        cacheLock.unlock()
        return resolved
    }

    private static func sourceTreeBundle(for lang: AppLanguage) -> Bundle? {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources")
            .appendingPathComponent("\(lang.lprojName).lproj")
        return Bundle(url: url)
    }

    /// The localized string for `key` in the current language. Falls back to
    /// English, then to the raw key, so a missing entry is visible rather than
    /// crashing or blanking the UI.
    static func string(_ key: String) -> String {
        // 优先使用内置简体中文翻译表（固定中文，不随系统语言变化）。
        if let chinese = LocalizedChinese.table[key] {
            return chinese
        }
        let lang = Defaults.language
        let value = bundle(for: lang).localizedString(forKey: key, value: missing, table: nil)
        if value != missing { return value }
        if lang != .en {
            let english = bundle(for: .en).localizedString(forKey: key, value: missing, table: nil)
            if english != missing { return english }
        }
        return key
    }
}
