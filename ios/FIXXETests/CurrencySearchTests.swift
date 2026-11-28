import XCTest
@testable import FIXXE

/// Общие проверки поиска (tools/search/cases.json) — те же гоняют web и Android.
final class CurrencySearchTests: XCTestCase {
    private var cases: [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tools/search/cases.json")
        return (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    }
    private func pairs(_ key: String) -> [(String, String)] {
        ((cases[key] as? [[String]]) ?? []).map { ($0[0], $0[1]) }
    }

    func testNormalization() {
        XCTAssertFalse(pairs("fold").isEmpty, "не прочитан tools/search/cases.json")
        var bad: [String] = []
        for (a, b) in pairs("fold") where CurrencySearch.fold(a) != b { bad.append("fold «\(a)» → «\(CurrencySearch.fold(a))», ждали «\(b)»") }
        for (a, b) in pairs("skel") where CurrencySearch.skel(a) != b { bad.append("skel «\(a)» → «\(CurrencySearch.skel(a))», ждали «\(b)»") }
        for (a, b) in pairs("layout") where CurrencySearch.swapLayout(a) != b { bad.append("раскладка «\(a)» → «\(CurrencySearch.swapLayout(a))», ждали «\(b)»") }
        XCTAssert(bad.isEmpty, bad.joined(separator: "\n"))
    }

    func testQueries() throws {
        let search = try XCTUnwrap(CurrencySearch.shared, "нет search-data.json в приложении")
        let url = try XCTUnwrap(Bundle.main.url(forResource: "search-data", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let codes = ((root["c"] as? [String: Any]) ?? [:]).keys.sorted()
        let queries = (cases["queries"] as? [[String: Any]]) ?? []
        XCTAssertFalse(queries.isEmpty)
        var bad: [String] = []
        for c in queries {
            let q = c["q"] as! String, first = c["first"] as! String
            let r = search.search(q, codes: codes)
            let top = r.prefix(4).map { $0.code + ($0.hint.map { "(\($0))" } ?? "") }.joined(separator: " ")
            guard r.first?.code == first else { bad.append("«\(q)»: первым \(top.isEmpty ? "ничего" : top), ждали \(first)"); continue }
            if c.keys.contains("hint") {
                let want = c["hint"] as? String   // NSNull → nil
                if r[0].hint != want { bad.append("«\(q)»: подсказка «\(r[0].hint ?? "nil")», ждали «\(want ?? "nil")»") }
            }
            for h in (c["has"] as? [String]) ?? [] where !r.contains(where: { $0.code == h }) { bad.append("«\(q)»: не нашлась \(h)") }
        }
        XCTAssert(bad.isEmpty, bad.joined(separator: "\n"))
    }

    /// Поиск идёт на каждую букву. В отладочной сборке ~40 мс на запрос (в выпуске в разы быстрее); предел — с запасом
    func testSpeed() throws {
        let search = try XCTUnwrap(CurrencySearch.shared)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "search-data", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let codes = ((root["c"] as? [String: Any]) ?? [:]).keys.sorted()
        let queries = ["r", "ru", "rub", "rubl", "dinar", "bitcion", "Германия", "lbyfh", "$"]
        let t0 = Date()
        for q in queries { _ = search.search(q, codes: codes) }
        let ms = Date().timeIntervalSince(t0) * 1000 / Double(queries.count)
        print("CurrencySearch: \(Int(ms)) мс на запрос")
        XCTAssertLessThan(ms, 100, "поиск \(Int(ms)) мс на запрос")
    }
}
