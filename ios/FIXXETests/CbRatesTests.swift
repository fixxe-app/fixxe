import XCTest
@testable import FIXXE

/// Общие проверки курса центробанка (tools/cb/cases.json) — те же, что у веба и Android.
final class CbRatesTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../tools/cb")
    private lazy var cases = try! JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("cases.json"))) as! [String: Any]
    private lazy var catData = try! Data(contentsOf: root.appendingPathComponent("banks.json"))
    private lazy var banks = CbRates.catalog(catData)
    private func bank(_ id: String) -> CbRates.Bank { banks.first { $0.id == id }! }
    private func spec(_ b: String, _ s: String) -> [String: Any] {
        let all = (try! JSONSerialization.jsonObject(with: catData) as! [String: Any])["banks"] as! [[String: Any]]
        let o = all.first { $0["id"] as? String == b }!
        return (((o["src"] as? [[String: Any]]) ?? []) + ((o["srv"] as? [[String: Any]]) ?? [])).first { $0["id"] as? String == s }!
    }
    private func text(_ f: String, _ enc: String?) -> String {
        CbRates.decode(try! Data(contentsOf: root.appendingPathComponent("fixtures/" + f)), enc)
    }
    private func date(_ iso: String) -> Date { ISO8601DateFormatter.cb.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)! }

    func testExtract() throws {
        for c in cases["extract"] as! [[String: Any]] {
            let b = c["bank"] as! String, s = c["src"] as! String
            let sp = spec(b, s)
            let list = try CbRates.extract(sp, text(c["file"] as! String, sp["enc"] as? String))
            XCTAssertEqual(list.date, c["date"] as? String, "\(b)/\(s): дата")
            XCTAssertEqual(list.rates.count, c["count"] as? Int, "\(b)/\(s): валют")
            for (code, v) in c["check"] as! [String: Double] {
                let got = CbRates.localPerOne(list, bank(b).cur, code)!
                XCTAssertLessThan(abs(got / v - 1), 1e-12, "\(b)/\(s) \(code): \(got) ≠ \(v)")
            }
        }
    }

    func testDatesAndUrls() {
        for c in cases["dates"] as! [[String: Any]] {
            let b = bank(c["bank"] as! String), now = date(c["now"] as! String)
            XCTAssertEqual(CbRates.zoned(now, b.tz).date, c["today"] as? String, "\(b.id) \(c["now"]!): сегодня")
            XCTAssertEqual(CbRates.expectedMin(b, now), c["expectedMin"] as? String, "\(b.id) \(c["now"]!): действующий не раньше")
        }
        for c in cases["valid"] as! [[String: Any]] {
            let b = bank(c["bank"] as! String), d = c["date"] as! String
            if c.keys.contains("to") { XCTAssertEqual(CbRates.validTo(b, d), c["to"] as? String, "срок \(b.id) \(d)") }
            if let cur = c["current"] as? Bool {
                XCTAssertEqual(CbRates.isCurrent(b, CbRates.CbList(date: d, rates: [:], inv: false), date(c["now"] as! String)), cur, "срок \(b.id) \(d) на \(c["now"]!)")
            }
        }
        for c in cases["urls"] as! [[String: Any]] {
            let b = bank(c["bank"] as! String)
            XCTAssertEqual(CbRates.fillUrl(spec(b.id, c["src"] as! String)["url"] as! String, b, date(c["now"] as! String)), c["url"] as? String)
        }
    }

    func testBankSearch() throws {
        let url = root.appendingPathComponent("../../ios/FIXXE/Resources/cb-search.json")
        let data = try Data(contentsOf: url)
        let idx = try XCTUnwrap(CurrencySearch(data: data))
        let keys = ((try JSONSerialization.jsonObject(with: data) as! [String: Any])["c"] as! [String: Any]).keys.sorted {
            Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
        for c in cases["search"] as! [[String: Any]] {
            let q = c["q"] as! String
            let r = idx.search(q, codes: keys).first
            XCTAssertEqual(r?.code, c["first"] as? String, "поиск «\(q)»")
            XCTAssertEqual(r?.hint, c["hint"] as? String, "поиск «\(q)»: подсказка")
        }
    }

    func testChain() async {
        for c in cases["load"] as! [[String: Any]] {
            let responses = c["responses"] as! [String: String]
            let server = c["server"] as? String
            var got: [String: String]
            do {
                let l = try await CbRates.load(bank(c["bank"] as! String),
                    fetch: { url, s in
                        guard let f = responses[url] else { throw CbRates.Bad(what: "нет ответа") }
                        return self.text(f, s["enc"] as? String) },
                    server: { _ in
                        guard let f = server else { throw CbRates.Bad(what: "нет сервера") }
                        return self.text(f, nil) },
                    now: date(c["now"] as! String))
                got = ["date": l.date, "src": l.src, "current": l.current ? "true" : "false", "n": "\(l.rates.count)"]
            } catch { got = ["error": "true"] }
            let want = (c["expect"] as! [String: Any]).mapValues { v -> String in
                if let b = v as? Bool { return b ? "true" : "false" }; return "\(v)" }
            XCTAssertEqual(got, want, c["name"] as! String)
        }
    }

    /// Лист из кэша прошлой версии ещё без проверки строк: [1.2] и нули дают «нет курса», а не падение
    func testBadCachedRowsDoNotCrash() {
        let l = CbRates.CbList(date: "2026-12-08", rates: ["USD": [1.2], "EUR": [0, 1], "GBP": [.infinity, 1], "CHF": [2, 1]], inv: false)
        for code in ["USD", "EUR", "GBP"] { XCTAssertNil(CbRates.localPerOne(l, "TRY", code), code) }
        XCTAssertEqual(CbRates.localPerOne(l, "TRY", "CHF"), 2)
        XCTAssertThrowsError(try CbRates.fromServer(#"{"date":"8.12.2026","rates":{"USD":[1,1]}}"#), "дата не yyyy-MM-dd")
        XCTAssertThrowsError(try CbRates.fromServer(#"{"date":"2026-12-08","rates":{"USD":[true,1]}}"#), "true — не число")
    }
}
