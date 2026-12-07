import XCTest
@testable import RemoteMac

/// 多语言:英文为源语言,简体中文须完整。防止新加的界面文字漏翻、或删掉的文字在目录里残留。
final class LocalizationTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func catalog(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repo.appendingPathComponent("Sources/App/\(name).xcstrings"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["strings"] as? [String: Any])
    }

    /// 源码里所有 `String(localized: "…")` 的键(插值 \(…) → %@,\n → 换行)。
    private func sourceKeys() throws -> Set<String> {
        let sources = Self.repo.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let pattern = try NSRegularExpression(pattern: #"String\(localized: "((?:[^"\\]|\\.)*)"\)"#)
        let interp = try NSRegularExpression(pattern: #"\\\((?:[^()]|\([^()]*\))*\)"#)
        var keys = Set<String>()
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                var key = String(text[Range(m.range(at: 1), in: text)!])
                key = interp.stringByReplacingMatches(in: key, range: NSRange(key.startIndex..., in: key), withTemplate: "%@")
                keys.insert(key.replacingOccurrences(of: "\\n", with: "\n"))
            }
        }
        return keys
    }

    func test_everyLocalizedStringHasChineseTranslation() throws {
        let strings = try catalog("Localizable")
        for key in try sourceKeys() {
            let entry = strings[key] as? [String: Any]
            let zh = ((entry?["localizations"] as? [String: Any])?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertNotNil(zh?["value"] as? String, "missing zh-Hans for: \(key)")
        }
    }

    func test_noStaleCatalogEntries() throws {
        let used = try sourceKeys()
        for key in try catalog("Localizable").keys {
            XCTAssertTrue(used.contains(key), "catalog entry not used in code: \(key)")
        }
    }

    func test_placeholdersMatchBetweenLanguages() throws {
        for (key, value) in try catalog("Localizable") {
            let zh = (((value as? [String: Any])?["localizations"] as? [String: Any])?["zh-Hans"] as? [String: Any])
                .flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String } ?? ""
            XCTAssertEqual(key.components(separatedBy: "%@").count, zh.components(separatedBy: "%@").count,
                           "placeholder count differs: \(key)")
        }
    }

    /// 构建产物里中文确实生效(String Catalog 已编译进 zh-Hans.lproj)。
    func test_builtBundleContainsChinese() throws {
        let app = Bundle(for: AppDelegate.self)
        let zhPath = try XCTUnwrap(app.path(forResource: "zh-Hans", ofType: "lproj"))
        let zh = try XCTUnwrap(Bundle(path: zhPath))
        XCTAssertEqual(zh.localizedString(forKey: "Connect", value: nil, table: nil), "连接")
        XCTAssertEqual(String(format: zh.localizedString(forKey: "Connecting to “%@”…", value: nil, table: nil), "Mac"),
                       "正在连接「Mac」…")
        XCTAssertEqual(zh.localizedString(forKey: "NSAppleEventsUsageDescription", value: nil, table: "InfoPlist"),
                       "被控端切换桌面/调度中心需通过「系统事件」代发快捷键")
    }
}
