import XCTest
@testable import FIXXE

/// Источник курсов у каждого виджета свой — те же проверки, что WidgetSourceTest на Android
final class WidgetSourceTests: XCTestCase {
    let cbMode = 7
    let ecb = WidgetSnapshot.Cb(id: "ecb", short: "ECB", date: "2026-12-14", current: true, cur: "EUR", inv: true, raw: ["USD": [1.1, 1]], market: [])

    func app(_ source: String, at: Double, mode: Int, bank: String? = nil) -> WidgetSnapshot {
        WidgetSnapshot(rates: ["EUR": 1, "USD": 1.1], source: source, at: at, cb: source.hasPrefix("cb:") ? ecb : nil, currencies: ["EUR", "USD"],
                       decimals: 2, grouping: 1, roundUp: true, lang: "en", sourceMode: mode, cbBank: bank)
    }
    func own(_ source: String, at: Double) -> SourceRates { SourceRates(rates: ["EUR": 1, "USD": 1.2], source: source, at: at, cb: nil) }

    func testNoSource_followsApp() {
        let a = app("cb:nbs", at: 10, mode: cbMode)
        XCTAssertEqual(WidgetSource.pick(nil, app: a, own: own("Coinbase", at: 99)), a)
    }

    func testUnknownSourceOrBank_followsApp() {
        let banks = ["ecb", "nbs"]
        XCTAssertEqual(WidgetSource.normalize("cb:nbs", banks: banks), "cb:nbs")
        XCTAssertEqual(WidgetSource.normalize("auto", banks: banks), "auto")
        XCTAssertNil(WidgetSource.normalize("cb:gone", banks: banks))
        XCTAssertNil(WidgetSource.normalize("app", banks: banks))
        XCTAssertNil(WidgetSource.normalize(nil, banks: banks))
    }

    func testOwnSource_neverShowsAnotherSourceOfTheApp() {
        let cases: [(String, WidgetSnapshot)] = [
            ("cb:nbs", app("Coinbase", at: 99, mode: 0)), ("cb:nbs", app("cb:ecb", at: 99, mode: cbMode)),
            ("auto", app("cb:ecb", at: 99, mode: cbMode)),
            ("auto", app("cb:ecb", at: 99, mode: 0)),        // в приложении только что выбрали «Авто», в снимке ещё лист банка
            ("auto", app("FXRatesAPI", at: 99, mode: 2))]    // в приложении выбран один поставщик — это не «Авто» виджета
        for (key, a) in cases {
            let s = WidgetSource.pick(key, app: a, own: nil)
            XCTAssertTrue(s.rates.isEmpty, "\(key) ← \(a.source)")
            XCTAssertNil(s.cb)
            XCTAssertEqual(WidgetContentBuilder.build(s, codes: nil, amount: 1, now: Date()).status, .noData)
            XCTAssertEqual(WidgetSource.pick(key, app: a, own: own("свой", at: 5)).source, "свой")
        }
    }

    func testSameSourceInApp_newerWins() {
        XCTAssertEqual(WidgetSource.pick("cb:nbs", app: app("cb:nbs", at: 99, mode: cbMode), own: own("cb:nbs", at: 5)).at, 99)
        XCTAssertEqual(WidgetSource.pick("auto", app: app("Coinbase", at: 5, mode: 0), own: own("FXRatesAPI", at: 99)).at, 99)
    }

    func testSameSourceInApp_fetchedOnce() {
        let auto = app("Coinbase", at: 1, mode: 0, bank: "nbs"), cb = app("cb:nbs", at: 1, mode: cbMode, bank: "nbs")
        XCTAssertNil(WidgetSource.toFetch("auto", app: auto, cbMode: cbMode))
        XCTAssertNil(WidgetSource.toFetch("cb:nbs", app: cb, cbMode: cbMode))
        XCTAssertEqual(WidgetSource.toFetch("auto", app: cb, cbMode: cbMode), "auto")
        XCTAssertEqual(WidgetSource.toFetch("cb:nbs", app: auto, cbMode: cbMode), "cb:nbs")   // банк выбран, но не включён
        XCTAssertEqual(WidgetSource.toFetch("cb:ecb", app: cb, cbMode: cbMode), "cb:ecb")
        XCTAssertNil(WidgetSource.toFetch(nil, app: auto, cbMode: cbMode))
    }

    func testBankNames_orderAndVariants() {
        let was = L10n.override; defer { L10n.override = was }
        L10n.override = "en"
        let all = CbRates.Bank.byCountry(ConverterViewModel.cbBanks)
        XCTAssertEqual(all.count, ConverterViewModel.cbBanks.count)
        let ar = all.filter { $0.country == "AR" }
        XCTAssertEqual(ar.first?.id, "bcra")
        XCTAssertEqual(Set(ar.map(\.label)).count, ar.count)   // варианты различимы в одном списке
    }
}
