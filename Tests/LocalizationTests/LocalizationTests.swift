import XCTest
@testable import Localization

final class LocalizationTests: XCTestCase {
    /// 每种语言文案表 key 齐全、无空译、占位符一致。
    func testAllTablesComplete() {
        let reference = AppLanguage.en.table
        XCTAssertFalse(reference.isEmpty)
        for language in AppLanguage.allCases where language != .zhHans {
            let table = language.table
            XCTAssertEqual(Set(table.keys), Set(reference.keys),
                           "\(language.rawValue) key 与英文表不一致")
            for (key, value) in table {
                XCTAssertFalse(value.trimmingCharacters(in: .whitespaces).isEmpty,
                               "\(language.rawValue) 空译: \(key)")
                XCTAssertEqual(placeholders(in: key), placeholders(in: value),
                               "\(language.rawValue) 占位符不一致: \(key)")
            }
        }
    }

    func testSystemDefaultMapping() {
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["zh-Hans-CN"]), .zhHans)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["zh-Hant-TW"]), .zhHant)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["zh-HK"]), .zhHant)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["ja-JP"]), .ja)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["ar-SA"]), .ar)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["xx-YY"]), .en)
    }

    func testTranslateAndFormat() {
        XCTAssertEqual(L10n.translate("取消", language: .en), "Cancel")
        XCTAssertEqual(L10n.translate("取消", language: .zhHans), "取消")
        let dynamic = L10n.translateDynamic("[Hekate USB] 已删除 3 项。", language: .en)
        XCTAssertFalse(dynamic.contains("已删除"))
        XCTAssertTrue(dynamic.contains("3"))
    }

    /// 参数含 {1} 字样不许被顺序替换二次污染：
    /// translateDynamic 与 trf 同走单次扫描。
    func testDynamicSubstitutionDoesNotRescanArguments() {
        // arg0 本身就是 "{1}"，arg1 是 99：顺序替换会把
        // arg0 里的 {1} 也换成 99，单次扫描必须原样保留。
        let dynamic = L10n.translateDynamic(
            "MTP 容器太短：{1} 字节（需要 99 字节）", language: .en)
        XCTAssertEqual(
            dynamic,
            "MTP container too short: {1} bytes (need 99 bytes)")
        XCTAssertEqual(
            L10n.substitute(template: "{0} / {1} / {2} / {x} / {",
                            args: ["{1}", "b"]),
            "{1} / b / {2} / {x} / {",
            "越界/非数字占位符原样保留，参数不回扫")
    }

    // L-27 regression: lazy adjacent placeholders, dotMatchesLineSeparators trailing newline,
    // and strict \z anchor on templates ending with a literal.
    func testMatchTemplateAdjacentPlaceholdersAndStrictAnchors() {
        XCTAssertEqual(L10n.matchTemplate("{0}{1}", "ab"), ["", "ab"])
        XCTAssertEqual(L10n.matchTemplate("ok {0}", "ok x\n"), ["x\n"])
        XCTAssertNil(L10n.matchTemplate("ok {0}!", "ok x!\n"))
        XCTAssertEqual(
            L10n.translateDynamic("MTP 容器太短：12 字节（需要 34 字节）", language: .en),
            "MTP container too short: 12 bytes (need 34 bytes)")
    }

    private func placeholders(in text: String) -> Set<String> {
        var result: Set<String> = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "{"),
              let close = rest[open...].firstIndex(of: "}") {
            result.insert(String(rest[open...close]))
            rest = rest[rest.index(after: close)...]
        }
        return result
    }
}
