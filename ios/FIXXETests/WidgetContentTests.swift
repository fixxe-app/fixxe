import XCTest
@testable import FIXXE

/// Те же проверки, что WidgetModelTest на Android
final class WidgetContentTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_765_400_000)
    let rates: [String: Double] = ["EUR": 1, "USD": 1.165, "RSD": 117.17, "GBP": 0.874]

    func snap(rates r: [String: Double]? = nil, source: String = "Coinbase", age: Double = 60, cb: WidgetSnapshot.Cb? = nil,
              app: [String] = ["EUR", "USD", "RSD"]) -> WidgetSnapshot {
        WidgetSnapshot(rates: r ?? rates, source: source, at: now.timeIntervalSince1970 - age, cb: cb, currencies: app,
                       decimals: 2, grouping: 1, roundUp: true, lang: "en", sourceMode: 0, cbBank: nil)
    }
    func build(_ s: WidgetSnapshot?, codes: [String]? = nil, amount: Double = 1,
               cbCurrent: @escaping (WidgetSnapshot.Cb) -> Bool = { $0.current }) -> WidgetContent {
        WidgetContentBuilder.build(s, codes: codes, amount: amount, now: now, cbCurrent: cbCurrent)
    }

    func testNoRates_asksToOpenApp() {
        XCTAssertEqual(build(nil).status, .noData)
        XCTAssertEqual(build(snap(rates: [:])).status, .noData)
        XCTAssertTrue(build(nil).rows.isEmpty)
    }

    func testAppCurrencies_convertedFromFirst() {
        let c = build(snap(), amount: 100)
        XCTAssertEqual(c.rows.map(\.code), ["EUR", "USD", "RSD"])
        XCTAssertEqual(c.rows.map(\.amount), ["100.00", "116.50", "11\u{00A0}717.00"])
        XCTAssertEqual(c.rate, "1 EUR = 1.1650 USD")
        XCTAssertEqual(c.inverse, "1 USD = 0.858369 EUR")
        XCTAssertFalse(c.unit)
    }

    func testCurrencyWithoutRate_skipped_nextBecomesBase() {
        let c = build(snap(app: ["XYZ", "USD", "EUR"]))
        XCTAssertEqual(c.rows.map(\.code), ["USD", "EUR"])
        XCTAssertEqual(c.rate, "1 USD = 0.858369 EUR")
        XCTAssertTrue(c.unit)
    }

    func testOwnCurrencies_overrideAppList_unitShowsRatePrecision() {
        let c = build(snap(), codes: ["GBP", "RSD"])
        XCTAssertEqual(c.rows.map(\.code), ["GBP", "RSD"])
        XCTAssertEqual(c.rate, "1 GBP = 134.06 RSD")
        let u = build(snap(), codes: ["EUR", "USD"])
        XCTAssertEqual(u.rows[1].amount, "1.1650")   // округление сумм дало бы 1.17
        XCTAssertEqual(u.rows[0].amount, "1.00")
    }

    func testStaleAfterADay_notBefore() {
        if case .stale = build(snap(age: WidgetContentBuilder.staleAge + 1)).status {} else { XCTFail("ждали «устарело»") }
        if case .market = build(snap(age: WidgetContentBuilder.staleAge - 60)).status {} else { XCTFail("ждали рыночный") }
    }

    func testCentralBank_dateValidityAndMarketRows() {
        let cb = WidgetSnapshot.Cb(id: "nbs", short: "NBS", date: "2026-12-10", current: true, cur: "RSD", inv: false,
                                   raw: ["EUR": [117.17, 1]], market: ["GBP"])
        let s = snap(age: 3 * WidgetContentBuilder.staleAge, cb: cb, app: ["RSD", "EUR", "GBP"])
        // у курса ЦБ важна дата листа, а не возраст загрузки
        XCTAssertEqual(build(s).status, .cb(cb, current: true))
        XCTAssertEqual(build(s).rows.map(\.market), [false, false, true])
        XCTAssertEqual(build(s, cbCurrent: { _ in false }).status, .cb(cb, current: false))
    }

    func testExchangeRateApi_needsAttribution() {
        XCTAssertTrue(build(snap(source: "ExchangeRate-API")).erApi)
        XCTAssertFalse(build(snap()).erApi)
    }

    func testOneOwnCurrency_filledFromAppList() {
        let c = build(snap(), codes: ["RSD"])
        XCTAssertEqual(c.rows.map(\.code), ["RSD", "EUR", "USD"])
    }

    func testOwnCurrenciesGoneFromSource_fallBackToAppList() {
        XCTAssertEqual(build(snap(), codes: ["XYZ", "QQQ"]).rows.map(\.code), ["EUR", "USD", "RSD"])
    }

    func testBadAmount_treatedAsOne() {
        XCTAssertEqual(build(snap(), amount: 0).rows[1].amount, "1.1650")
        XCTAssertEqual(build(snap(), amount: .infinity).rows[1].amount, "1.1650")
        XCTAssertEqual(build(snap(), amount: 1e300).rows[1].amount, "1.1650")
    }

    /// Курсы, загруженные виджетом, не откатывают настройки приложения и не затирают более новые
    func testSaveRates_keepsAppSettings_neverGoesBack() {
        let store = WidgetSnapshot.store!
        defer { store.removeObject(forKey: "widget_snapshot") }
        var app = snap(age: 3600); app.lang = "ru"; app.currencies = ["RSD", "EUR"]
        app.save()
        var fetched = snap(rates: ["EUR": 1, "RSD": 118], age: 0); fetched.lang = "en"
        WidgetSnapshot.saveRates(from: fetched)
        XCTAssertEqual(WidgetSnapshot.load()?.lang, "ru")
        XCTAssertEqual(WidgetSnapshot.load()?.currencies, ["RSD", "EUR"])
        XCTAssertEqual(WidgetSnapshot.load()?.rates["RSD"], 118)
        WidgetSnapshot.saveRates(from: snap(rates: ["EUR": 1, "RSD": 99], age: 7200))
        XCTAssertEqual(WidgetSnapshot.load()?.rates["RSD"], 118)
    }
}
