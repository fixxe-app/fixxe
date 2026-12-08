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
        for c in cases["urls"] as! [[String: Any]] {
            let b = bank(c["bank"] as! String)
            XCTAssertEqual(CbRates.fillUrl(spec(b.id, c["src"] as! String)["url"] as! String, b, date(c["now"] as! String)), c["url"] as? String)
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
                got = ["date": l.date, "src": l.src, "current": l.current ? "true" : "false"]
            } catch { got = ["error": "true"] }
            let want = (c["expect"] as! [String: Any]).mapValues { v -> String in
                if let b = v as? Bool { return b ? "true" : "false" }; return "\(v)" }
            XCTAssertEqual(got, want, c["name"] as! String)
        }
    }
}
