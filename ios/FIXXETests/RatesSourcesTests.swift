import XCTest
@testable import FIXXE

/// Источники курсов: разбор ответов, порядок, резерв, перенос сохранённого
/// выбора. Сеть подменяется — тест не зависит от того, какой источник жив.
final class RatesSourcesTests: XCTestCase {

    private var savedLoader: ((String) async throws -> Data)!
    override func setUp() { savedLoader = RatesService.loader; RatesService.wiseMemo.clear() }
    override func tearDown() { RatesService.loader = savedLoader }

    /// запросы уходят параллельно — запись под замком
    private final class Asked {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ u: String) { lock.lock(); list.append(u); lock.unlock() }
        var urls: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }
    private func json(_ s: String) -> Data { Data(s.utf8) }
    private var wise: Int { RatesService.sources.firstIndex { $0.name == "Wise" }! + 1 }

    func testFrankfurterV2IsParsed() throws {
        let json = #"[{"date":"2026-12-07","base":"EUR","quote":"USD","rate":1.0865},{"date":"2026-12-07","base":"EUR","quote":"JPY","rate":174.2}]"#
        XCTAssertEqual(try RatesService.frankfurterV2(Data(json.utf8)), ["EUR": 1, "USD": 1.0865, "JPY": 174.2])
    }

    func testLiveSourcesParseStringRates() throws {
        XCTAssertEqual(RatesService.numRates(["EUR": "1", "rsd": "117.6", "BAD": "x", "ZERO": "0",
                                              "NEG": "-2", "INF": "inf", "NUM": 3.5]),
                       ["EUR": 1, "RSD": 117.6, "NUM": 3.5])
        let cb = try RatesService.sources[0].parse(json(
            #"{"data":{"currency":"EUR","rates":{"EUR":"1","USD":"1.1237","BTC":"0.0000098"}}}"#))
        XCTAssertEqual(RatesService.sources[0].name, "Coinbase")
        XCTAssertEqual(cb, ["EUR": 1, "USD": 1.1237, "BTC": 0.0000098])
        let fx = try RatesService.sources[1].parse(json(#"{"success":true,"base":"EUR","rates":{"EUR":1,"USD":1.1237}}"#))
        XCTAssertEqual(RatesService.sources[1].name, "FXRatesAPI")
        XCTAssertEqual(fx, ["EUR": 1, "USD": 1.1237])
        XCTAssertThrowsError(try RatesService.sources[1].parse(json(#"{"success":false,"error":"limit"}"#)),
                             "отказ FXRatesAPI (success=false) принят за успешный ответ")
        // отказ решает именно поле success, даже если в ответе что-то похожее на курсы
        XCTAssertThrowsError(try RatesService.sources[1].parse(json(#"{"success":false,"rates":{"EUR":1,"USD":9}}"#)),
                             "FXRatesAPI: success=false с курсами принят за успешный ответ")
    }

    /// Один фильтр у всех источников: у ExchangeRate-API его не было вовсе
    func testEverySourceDropsBadNumbers() throws {
        XCTAssertEqual(RatesService.numRates(["INF": Double.infinity, "NAN": Double.nan, "T": true, "OK": 2]), ["OK": 2])
        let er = try RatesService.sources[2].parse(json(
            #"{"result":"success","rates":{"EUR":1,"USD":1.1,"ZER":0,"NEG":-1,"BAD":"x","NUL":null}}"#))
        XCTAssertEqual(RatesService.sources[2].name, "ExchangeRate-API")
        XCTAssertEqual(er, ["EUR": 1, "USD": 1.1])
        let fa = try RatesService.sources[3].parse(json(#"{"eur":{"eur":1,"usd":1.1,"zer":0,"neg":-3,"bad":"x"}}"#))
        XCTAssertEqual(fa, ["EUR": 1, "USD": 1.1])
        XCTAssertEqual(try RatesService.frankfurterV2(json(
            #"[{"quote":"USD","rate":1.1},{"quote":"JPY","rate":0},{"quote":"GBP","rate":-1},{"quote":"CHF","rate":"x"}]"#)),
                       ["EUR": 1, "USD": 1.1])
    }

    /// счётчик одновременных запросов (идут из группы задач — под замком)
    private final class InFlight {
        private let lock = NSLock(); private var now = 0, top = 0, list: [String] = []
        func enter(_ u: String) { lock.lock(); now += 1; top = max(top, now); list.append(u); lock.unlock() }
        func leave() { lock.lock(); now -= 1; lock.unlock() }
        func reset() { lock.lock(); top = 0; list = []; lock.unlock() }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return top }
        var urls: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }

    func testWiseAsksAtMostFourAtOnceAndOnlyNewCodes() async {
        let f = InFlight()
        RatesService.loader = { url in
            guard url.contains("wise.com") else { throw RatesError.allFailed }
            f.enter(url); defer { f.leave() }
            try await Task.sleep(nanoseconds: 50_000_000)
            return Data(#"{"value":2.5}"#.utf8)
        }
        let codes = ["EUR", "USD", "GBP", "CHF", "JPY", "RSD", "PLN", "CZK", "HUF", "SEK", "NOK", "DKK"]
        let r = await RatesService.wiseRates(codes)
        XCTAssertEqual(r?.count, 12)
        XCTAssertEqual(f.urls.count, 11, "по запросу на валюту, кроме EUR")
        XCTAssertLessThanOrEqual(f.peak, 4, "одновременно больше 4 запросов к Wise")
        // добавили валюту: остальные курсы свежие (5 минут) — спрашиваем только её
        f.reset()
        let r2 = await RatesService.wiseRates(codes + ["TRY"])
        XCTAssertEqual(r2?.count, 13)
        XCTAssertEqual(f.urls, ["https://wise.com/rates/live?source=EUR&target=TRY"])
    }

    func testAutoOrderIsLiveFirstAndSkipsManualOnly() {
        XCTAssertEqual(RatesService.order(preferred: 0).map(\.name),
                       ["Coinbase", "FXRatesAPI", "ExchangeRate-API", "F.A.", "Frankfurter (ECB)"])
        XCTAssertEqual(RatesService.order(preferred: 4).map(\.name),
                       ["F.A.", "Coinbase", "FXRatesAPI", "ExchangeRate-API", "Frankfurter (ECB)"],
                       "выбранный источник — первым, Wise в резерв не попадает")
        XCTAssertEqual(RatesService.order(preferred: wise).map(\.name),
                       ["Wise", "Coinbase", "FXRatesAPI", "ExchangeRate-API", "F.A.", "Frankfurter (ECB)"])
        XCTAssertEqual(RatesService.order(preferred: 99).map(\.name).count, 5, "неизвестный номер = «Авто»")
    }

    /// Запросы этого теста: приложение-хозяин при старте ходит за курсами через тот же loader
    @TaskLocal static var mine = false

    func testFallsBackWhenCoinbaseIsDownAndNeverAsksWise() async throws {
        let asked = Asked()
        RatesService.loader = { url in
            if Self.mine { asked.add(url) }
            if url.contains("api.fxratesapi.com") { return Data(#"{"success":true,"rates":{"EUR":1,"USD":1.5}}"#.utf8) }
            throw RatesError.allFailed          // Coinbase недоступен
        }
        let r = try await Self.$mine.withValue(true) { try await RatesService.fetchRates(preferred: 0, codes: ["EUR", "USD"]) }
        XCTAssertEqual(r.source, "FXRatesAPI")
        XCTAssertEqual(r.rates["USD"], 1.5)
        XCTAssertEqual(asked.urls.count, 2, "после успешного ответа дальше не спрашиваем: \(asked.urls)")
        XCTAssertTrue(asked.urls[0].contains("api.coinbase.com"), "первым идёт Coinbase")
        XCTAssertFalse(asked.urls.contains { $0.contains("wise.com") }, "в «Авто» Wise не участвует")
    }

    func testWiseAsksOnlyShownCurrencies() async throws {
        let asked = Asked()
        RatesService.loader = { url in
            if Self.mine { asked.add(url) }
            guard url.contains("wise.com") else { throw RatesError.allFailed }
            return Data(#"{"source":"EUR","target":"X","value":117.6,"time":1}"#.utf8)
        }
        let r = try await Self.$mine.withValue(true) { try await RatesService.fetchRates(preferred: wise, codes: ["EUR", "RSD", "USD", "RSD"]) }
        XCTAssertEqual(r.source, "Wise")
        XCTAssertEqual(r.rates, ["EUR": 1, "RSD": 117.6, "USD": 117.6])
        XCTAssertEqual(Set(asked.urls), ["https://wise.com/rates/live?source=EUR&target=RSD",
                                         "https://wise.com/rates/live?source=EUR&target=USD"])
    }

    func testSavedSourceChoiceMovesToNewNumbering() {
        // до 1.65: 1 — ExchangeRate-API, 2 — F.A., 3 — Frankfurter
        XCTAssertEqual([0, 1, 2, 3].map { RatesService.migrateSource($0, version: 0) }, [0, 3, 4, 5])
        XCTAssertEqual(RatesService.sources[3 - 1].name, "ExchangeRate-API")
        XCTAssertEqual(RatesService.sources[4 - 1].name, "F.A.")
        XCTAssertEqual(RatesService.sources[5 - 1].name, "Frankfurter (ECB)")
        XCTAssertEqual([1, 2, 3, 6].map { RatesService.migrateSource($0, version: 2) }, [1, 2, 3, 6],
                       "повторный перенос ничего не сдвигает")
    }
}

/// Защита от потока запросов на уровне модели: пауза ЦБ после неудач,
/// списки кодов, добавление валюты у Wise, частые принудительные обновления.
/// Сеть подменяется; учитываются только свои адреса — приложение-хозяин
/// тестов в это время может ходить в сеть само.
@MainActor
final class RatesFloodTests: XCTestCase {
    private var savedDefaults: [String: Any]?
    private var savedLoader: ((String) async throws -> Data)!
    private let domain = Bundle.main.bundleIdentifier ?? "com.karpinity.fixxe"

    override func setUp() {
        super.setUp()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: domain)
        savedLoader = RatesService.loader
        RatesService.wiseMemo.clear()
    }
    override func tearDown() {
        RatesService.loader = savedLoader
        if let saved = savedDefaults { UserDefaults.standard.setPersistentDomain(saved, forName: domain) }
        else { UserDefaults.standard.removePersistentDomain(forName: domain) }
        super.tearDown()
    }

    private final class Asked {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ u: String) { lock.lock(); list.append(u); lock.unlock() }
        var urls: [String] { lock.lock(); defer { lock.unlock() }; return list }
        func reset() { lock.lock(); list = []; lock.unlock() }
    }
    private func model() -> ConverterViewModel {
        UserDefaults.standard.removeObject(forKey: "saved_code")
        return ConverterViewModel()
    }

    /// Пауза после неудач переживает перезапуск: без кэша, пока она не истекла,
    /// источник не трогаем вовсе (раньше счётчик жил в памяти и сбрасывался)
    func testCbBackoffIsKeptOnDiskPerBank() async {
        let bank = CbRates.Bank(o: ["id": "zz", "country": "ZZ", "cur": "EUR", "name": "Z", "short": "Z", "tz": "UTC",
            "src": [["id": "a", "app": true, "url": "https://zz.test/a", "json": ["rows": "r", "code": "c", "value": "v"]]]])
        let asked = Asked()
        RatesService.loader = { url in
            if url.contains("zz") { asked.add(url) }
            throw RatesError.allFailed
        }
        let d = UserDefaults.standard
        d.removeObject(forKey: "cb_cache_zz"); d.removeObject(forKey: "cb_try_zz")
        _ = try? await model().cbList(bank)
        XCTAssertFalse(asked.urls.isEmpty, "без прошлых неудач банк запрашивается")
        XCTAssertEqual(d.dictionary(forKey: "cb_try_zz")?["n"] as? Int, 1, "неудача записана на диск")

        asked.reset()
        d.set(["n": 2, "at": Date().timeIntervalSince1970], forKey: "cb_try_zz")
        do { _ = try await model().cbList(bank); XCTFail("во время паузы без кэша — ошибка") }
        catch { XCTAssertEqual((error as? CbRates.Bad)?.what, "backoff") }
        XCTAssertEqual(asked.urls, [], "во время паузы ни одного запроса")

        d.set(["n": 2, "at": Date().timeIntervalSince1970 - 6 * 60], forKey: "cb_try_zz")
        _ = try? await model().cbList(bank)
        XCTAssertFalse(asked.urls.isEmpty, "пауза 5 мин прошла — снова запрос")

        XCTAssertEqual([0, 1, 2, 3, 4, 9].map { ConverterViewModel.cbWait(fails: $0, hasCache: false) }, [0, 120, 300, 900, 1800, 1800])
        XCTAssertEqual(ConverterViewModel.cbWait(fails: 0, hasCache: true), 60)
        d.removeObject(forKey: "cb_try_zz")
    }

    /// Сеть подвела: старый лист показываем, но отметку «действует» с прошлой загрузки не повторяем
    func testCbFailedRefresh_oldSheetIsNotCurrent() async throws {
        let bank = CbRates.Bank(o: ["id": "zz", "country": "ZZ", "cur": "EUR", "name": "Z", "short": "Z", "tz": "UTC", "src": [[String: Any]]()])
        RatesService.loader = { _ in throw RatesError.allFailed }
        let d = UserDefaults.standard
        defer { d.removeObject(forKey: "cb_cache_zz"); d.removeObject(forKey: "cb_try_zz") }
        func after(hours: Double) async throws -> Bool {
            let at = Date().timeIntervalSince1970 - hours * 3600
            d.set(Data(#"{"list":{"date":"2020-01-01","rates":{"USD":[1.1,1]},"inv":false,"src":"","current":true},"at":\#(at)}"#.utf8), forKey: "cb_cache_zz")
            d.removeObject(forKey: "cb_try_zz")
            let l = try await model().cbList(bank)
            XCTAssertEqual(l.date, "2020-01-01")
            let paused = try await model().cbList(bank)          // второй раз — уже во время паузы
            XCTAssertEqual(paused.current, l.current)
            return l.current
        }
        let holiday = try await after(hours: 2), old = try await after(hours: 96)
        XCTAssertTrue(holiday, "подтверждён два часа назад — праздник, ещё действует")
        XCTAssertFalse(old, "четыре дня без связи")
    }

    private final class Count { private let lock = NSLock(); private var n = 0
        func hit() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n } }

    /// Списки кодов: один запрос на всех одновременно желающих, сутки с диска,
    /// после неудачи 10 минут без повторов
    func testSourceCodesLoadOnceAndAreKept() async {
        let store = UserDefaults(suiteName: "fixxe-test-codes")!
        store.removePersistentDomain(forName: "fixxe-test-codes")
        let calls = Count()
        let codes: [String: Set<String>] = ["F.A.": ["EUR", "USD"], "Coinbase": ["EUR"]]
        let fetch: () async -> [String: Set<String>] = {
            calls.hit(); try? await Task.sleep(nanoseconds: 50_000_000); return codes }

        let vm = model(); vm.codesStore = store; vm.codesFetch = fetch
        async let a: Void = vm.loadSourceCodes()
        async let b: Void = vm.loadSourceCodes()
        _ = await (a, b)
        await vm.loadSourceCodes()
        XCTAssertEqual(calls.value, 1, "главный экран и «Добавить валюту» грузят списки одним запросом")
        XCTAssertEqual(vm.sourceCodes, codes)

        let vm2 = model(); vm2.codesStore = store; vm2.codesFetch = fetch
        await vm2.loadSourceCodes()
        XCTAssertEqual(calls.value, 1, "после перезапуска списки берутся с диска")
        XCTAssertEqual(vm2.sourceCodes, codes)

        store.removePersistentDomain(forName: "fixxe-test-codes")
        let failed = Count()
        let vm3 = model(); vm3.codesStore = store; vm3.codesFetch = { failed.hit(); return [:] }
        await vm3.loadSourceCodes(); await vm3.loadSourceCodes()
        XCTAssertEqual(failed.value, 1, "после неудачи повтор не раньше чем через 10 минут")
        store.removePersistentDomain(forName: "fixxe-test-codes")
    }

    /// Один источник не ответил — набор хранится 10 минут, а не сутки (иначе фильтр пуст весь день)
    func testPartialCodesKeptBriefly() async {
        let store = UserDefaults(suiteName: "fixxe-test-codes2")!
        store.removePersistentDomain(forName: "fixxe-test-codes2")
        let full = Dictionary(uniqueKeysWithValues: ConverterViewModel.codesNames.map { ($0, Set(["EUR", "USD"])) })
        let at = { (store.dictionary(forKey: "source_codes")?["at"] as? Double) ?? 0 }
        let now = Date().timeIntervalSince1970

        var partial = full; partial["FXRatesAPI"] = nil
        let vm = model(); vm.codesStore = store; vm.codesFetch = { partial }
        await vm.loadSourceCodes()
        XCTAssertEqual(vm.sourceCodes, partial)
        XCTAssertLessThan(at(), now - 23 * 3600, "неполный набор не живёт сутки")
        XCTAssertGreaterThan(at(), now - 24 * 3600 + 9 * 60, "но 9 минут живёт")

        store.removePersistentDomain(forName: "fixxe-test-codes2")
        let vm2 = model(); vm2.codesStore = store; vm2.codesFetch = { full }
        await vm2.loadSourceCodes()
        XCTAssertGreaterThan(at(), now - 60, "полный набор — на сутки")
        store.removePersistentDomain(forName: "fixxe-test-codes2")
    }

    /// Добавили валюту при Wise — спрашиваем только её, а не все на экране
    func testWiseAddAsksOnlyNewCode() async {
        let asked = Asked()
        RatesService.loader = { url in
            guard url.contains("wise.com") else { throw RatesError.allFailed }
            asked.add(url); return Data(#"{"value":117.6}"#.utf8)
        }
        let vm = model()
        vm.sourceMode = RatesService.sources.firstIndex { $0.name == "Wise" }! + 1
        vm.currentSource = "Wise"
        vm.rates = ["EUR": 1, "USD": 1.1, "GBP": 0.85]
        vm.currencies = ["EUR", "USD", "GBP", "RSD"]
        await vm.fetchAdded("RSD")
        XCTAssertEqual(asked.urls, ["https://wise.com/rates/live?source=EUR&target=RSD"])
        XCTAssertEqual(vm.rates["RSD"], 117.6)
        XCTAssertEqual(vm.rates["USD"], 1.1)
    }

    /// Частые принудительные обновления (перебор источников) — не чаще раза
    /// в 2 с, и последнее не теряется
    func testForcedRefreshesAreCoalesced() async throws {
        RatesService.loader = { _ in Data(#"{"data":{"currency":"EUR","rates":{"EUR":"1","USD":"1.1"}}}"#.utf8) }
        let vm = model()
        vm.sourceMode = 1   // Coinbase
        await vm.refresh(force: true)
        XCTAssertEqual(vm.fetchCount, 1)
        await vm.refresh(force: true)
        await vm.refresh(force: true)
        XCTAssertEqual(vm.fetchCount, 1, "три принудительных подряд ушли сразу")
        try await Task.sleep(nanoseconds: 2_600_000_000)
        XCTAssertEqual(vm.fetchCount, 2, "отложенный принудительный должен уйти один раз")
    }
}
