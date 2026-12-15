import Foundation
import SwiftUI
import WidgetKit

@MainActor
final class ConverterViewModel: ObservableObject {
    // Настройки (персист в UserDefaults)
    @Published var currencies: [String] { didSet { UserDefaults.standard.set(currencies, forKey: "currencies") ; publishWidget() } }
    @Published var decimals: Int { didSet { UserDefaults.standard.set(decimals, forKey: "decimals") ; publishWidget() } }
    @Published var sourceMode: Int { didSet { UserDefaults.standard.set(sourceMode, forKey: "source") } }
    /// разделитель разрядов: 0 — нет, 1 — пробел, 2 — запятая
    @Published var grouping: Int { didSet { UserDefaults.standard.set(grouping, forKey: "grouping") ; publishWidget() } }
    /// округление сумм: true — вверх (показанной суммы точно хватит), false — к ближайшему
    @Published var roundUp: Bool { didSet { UserDefaults.standard.set(roundUp, forKey: "round_up") ; publishWidget() } }
    /// оформление: 0 — как в системе, 1 — светлое, 2 — тёмное
    @Published var theme: Int { didSet { UserDefaults.standard.set(theme, forKey: "theme") } }
    /// сколько помнить введённую сумму (см. AmountMemory); «не помнить» — и прежнюю не хранить
    @Published var amountMemory: Int {
        didSet {
            UserDefaults.standard.set(amountMemory, forKey: "amount_memory")
            if amountMemory == AmountMemory.session { forgetAmount() }
        }
    }

    /// nil — отдаём решение системе
    var colorScheme: ColorScheme? {
        switch theme {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }
    @Published var langVersion = 0   // инкремент → перерисовка при смене языка

    // Состояние курсов
    @Published var rates: [String: Double] = [:]
    @Published var currentSource = ""
    @Published var lastUpdated = ""
    @Published var isLoading = false
    @Published var errorText: String?
    /// данные показаны из кэша (сеть недоступна)
    @Published var fromCache = false
    /// кэшу больше суток — курсы могли устареть
    @Published var stale = false
    /// Показан курс центробанка: какой банк, на какую дату, действует ли сейчас.
    /// raw — курсы как их публикует банк; market — валюты, взятые по рыночному курсу.
    struct CbUi: Codable, Equatable {
        var id: String, short: String, name: String, date: String, current: Bool
        var cur: String, inv: Bool, raw: [String: [Double]], market: [String]
    }
    @Published var cb: CbUi?

    // Активная валюта и ввод
    @Published var activeCode: String
    /// Стартовая сумма — не 1: единица читается как надпись «курс», а не как поле для ввода.
    static let startAmount: Double = 42
    @Published var activeAmount: Double = startAmount
    @Published var inputText: String = "42"
    /// Базовая строка — та, в которой последний раз ввели число. Её сумма
    /// (`activeAmount`) ровно введённая, все остальные считаются от неё.
    /// Без поправки база и строка с курсором (`activeCode`) — одно и то же.
    /// С поправкой переход на другую строку базу не меняет: иначе процент
    /// прибавлялся бы при каждом переходе и числа уползали бы сами.
    @Published private(set) var baseCode: String = "EUR"

    // Поправка к курсу (см. RateAdjust)
    @Published private(set) var adjustPct: Double = 0
    /// «Действует постоянно»: иначе сбрасывается после 4 часов без использования
    @Published var adjustKeep: Bool = false { didSet { UserDefaults.standard.set(adjustKeep, forKey: "adjust_keep") } }
    /// Поправку только что сбросили автоматически: прежний процент — для «Вернуть»
    @Published var adjustResetFrom: Double?
    var adjusted: Bool { adjustPct != 0 }
    /// Сумма и курс этой строки пересчитаны с поправкой (все, кроме базовой)
    func isAdjusted(_ code: String) -> Bool { adjusted && code != baseCode }

    // Доступность валют по источникам
    @Published var sourceCodes: [String: Set<String>] = [:]

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: "currencies")
        // для съёмки кадров магазина состав списка и источник задаются аргументами
        var list = ScreenshotArgs.currencies.isEmpty ? (saved ?? CurrencyData.defaults)
                                                     : ScreenshotArgs.currencies
        var seen = Set<String>(); list = list.filter { seen.insert($0).inserted }   // дедуп
        currencies = list
        decimals = UserDefaults.standard.integer(forKey: "decimals")
        grouping = UserDefaults.standard.integer(forKey: "grouping")
        roundUp = UserDefaults.standard.object(forKey: "round_up") as? Bool ?? true
        theme = ScreenshotArgs.theme >= 0 ? ScreenshotArgs.theme
                                         : UserDefaults.standard.integer(forKey: "theme")
        // сохранённый выбор источника — один раз переносим на новую нумерацию
        var storedSource = UserDefaults.standard.integer(forKey: "source")
        let sourceVersion = UserDefaults.standard.integer(forKey: "source_v")   // 0 — до 1.65
        if sourceVersion < 2 {
            storedSource = RatesService.migrateSource(storedSource, version: sourceVersion)
            UserDefaults.standard.set(storedSource, forKey: "source")
            UserDefaults.standard.set(2, forKey: "source_v")
        }
        sourceMode = ScreenshotArgs.sourceMode >= 0 ? ScreenshotArgs.sourceMode : storedSource
        let d = UserDefaults.standard   // integer(forKey:) понимает и число, и строку из параметров запуска
        amountMemory = min(max(d.object(forKey: "amount_memory") == nil ? AmountMemory.defaultMode
                                                                         : d.integer(forKey: "amount_memory"), 0), 3)
        activeCode = list.first ?? "EUR"
        baseCode = activeCode
        // запуски для тестов и кадров начинают с 1, если не попросили иначе
        if ScreenshotArgs.currencies.isEmpty || ScreenshotArgs.keepAmount { restoreAmount() }
        adjustKeep = UserDefaults.standard.bool(forKey: "adjust_keep")
        adjustPct = ScreenshotArgs.adjust ?? RateAdjust.clamp(UserDefaults.standard.double(forKey: "adjust_pct"))
        resetAdjustIfExpired()   // давно не открывали — курсы снова рыночные
        if ScreenshotArgs.staleCache {
            UserDefaults.standard.set(Date().timeIntervalSince1970 - 3 * 24 * 60 * 60, forKey: "cached_at")
        }
        showCached()   // мгновенный старт с последними известными курсами
        publishWidget()   // язык или настройки могли смениться, пока виджет спал
    }

    // MARK: кэш курсов
    //
    // Без сети приложение всё равно считает по последним известным курсам,
    // а если кэшу больше суток — интерфейс об этом предупреждает.

    private static let cacheAge: TimeInterval = 24 * 60 * 60

    /// Снимок для виджета в общую группу и перерисовка виджетов: курсы, список,
    /// вид чисел или язык поменялись. Поправку курса виджет не берёт — курс чистый.
    func publishWidget() {
        guard !rates.isEmpty, case let at = UserDefaults.standard.double(forKey: "cached_at"), at > 0 else { return }
        let c = cb.map { WidgetSnapshot.Cb(id: $0.id, short: $0.short, date: $0.date, current: $0.current,
                                           cur: $0.cur, inv: $0.inv, raw: $0.raw, market: $0.market) }
        var s = WidgetSnapshot(rates: rates, source: currentSource, at: at, cb: c, currencies: currencies,
                               decimals: decimals, grouping: grouping, roundUp: roundUp, lang: L10n.resolved(),
                               sourceMode: sourceMode, cbBank: cbBank?.id)
        let old = WidgetSnapshot.load()
        // виджет сам загрузил курсы позже, чем приложение, — их не затираем, меняем только настройки
        if let o = old, o.at > at, o.sourceMode == sourceMode { s.rates = o.rates; s.source = o.source; s.cb = o.cb; s.at = o.at }
        guard s != old else { return }
        s.save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func cache(_ rates: [String: Double], source: String) {
        defer { publishWidget() }
        let d = UserDefaults.standard
        d.set(rates, forKey: "cached_rates")
        d.set(source, forKey: "cached_source")
        d.set(cb.flatMap { try? JSONEncoder().encode($0) }, forKey: "cached_cb")
        d.set(Date().timeIntervalSince1970, forKey: "cached_at")
    }

    private func showCached() {
        let d = UserDefaults.standard
        guard let cached = d.dictionary(forKey: "cached_rates") as? [String: Double],
              !cached.isEmpty else { return }
        let at = d.double(forKey: "cached_at")
        guard at > 0 else { return }
        rates = cached
        currentSource = d.string(forKey: "cached_source") ?? ""
        cb = currentSource.hasPrefix("cb:") ? d.data(forKey: "cached_cb").flatMap { try? JSONDecoder().decode(CbUi.self, from: $0) } : nil
        lastUpdated = Self.format(Date(timeIntervalSince1970: at))
        fromCache = true
        stale = Date().timeIntervalSince1970 - at > Self.cacheAge
    }

    /// Время курса для строки вверху: сегодня — только часы и минуты, иначе ещё
    /// день и месяц. Год не нужен: курсам старше суток строка всё равно говорит,
    /// что они устарели.
    private static func format(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale.current
        df.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm"
            : (DateFormatter.dateFormat(fromTemplate: "dMMM", options: 0, locale: Locale.current) ?? "d MMM") + " HH:mm"
        return df.string(from: date)
    }

    // MARK: курсы

    /// Момент последнего запроса — чтобы частые нажатия «обновить» не
    /// превращались в поток обращений к источникам.
    private var lastFetchAt = Date.distantPast
    /// Курсы обновляются раз в сутки, чаще раза в 10 секунд дёргать API незачем.
    private static let minFetchInterval: TimeInterval = 10

    /// Пока шёл запрос, попросили принудительный (сменили источник) —
    /// выполним сразу после, иначе галочка новая, а курсы от старого.
    private var pendingForce = false
    /// Принудительный (смена источника или банка) — тоже не чаще раза в 2 с:
    /// перебор источников в настройках иначе слал запрос на каждое касание.
    private static let forceGap: TimeInterval = 2
    private var forceTask: Task<Void, Never>?
    /// Сколько запросов к источникам реально ушло. Видно UI-тестам через
    /// accessibilityValue кнопки «обновить» — по нему они проверяют, что
    /// нажатие действительно что-то делает.
    @Published private(set) var fetchCount = 0

    func refresh(force: Bool = false) async {
        if ScreenshotArgs.staleCache { return }   // проверяем именно состояние «кэш устарел»
        if isLoading { if force { pendingForce = true }; return }   // запрос уже идёт
        let since = Date().timeIntervalSince(lastFetchAt)
        if !force, since < Self.minFetchInterval { return }
        if force, since < Self.forceGap {   // последний из частых догонит, остальные отменяются
            forceTask?.cancel()
            forceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((Self.forceGap - since) * 1e9))
                guard !Task.isCancelled else { return }
                self?.forceTask = nil          // дальше отмена оборвала бы уже сам запрос
                await self?.refresh(force: true)
            }
            return
        }
        lastFetchAt = Date()
        isLoading = true; errorText = nil
        fetchCount += 1
        defer {
            isLoading = false
            if pendingForce { pendingForce = false; Task { await refresh(force: true) } }
        }
        do {
            let r: (rates: [String: Double], source: String)
            if sourceMode == Self.cbMode { let x = try await cbRates(); r = (x.0, x.1); cb = x.2 }
            else { r = try await RatesService.fetchRates(preferred: sourceMode, codes: currencies); cb = nil }
            rates = r.rates; currentSource = r.source
            lastUpdated = Self.format(Date())
            fromCache = false; stale = false
            cache(r.rates, source: r.source)
        } catch {
            // сеть недоступна — остаёмся на кэше, а не показываем пустоту
            showCached()
            if rates.isEmpty { errorText = L10n.t("network_error") }
        }
    }

    // MARK: курс центробанка — пункт после всех источников

    static var cbMode: Int { RatesService.sources.count + 1 }
    // rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
    // script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
    static let cbServer = "https://rates.fixxe.app/cb/"
    static let cbBanks: [CbRates.Bank] = {
        guard let u = Bundle.main.url(forResource: "cb-banks", withExtension: "json"), let d = try? Data(contentsOf: u) else { return [] }
        return CbRates.catalog(d)
    }()
    /// Поиск банка тем же движком, что поиск валют: страна на любом языке, код страны,
    /// местные названия, опечатки, раскладка (словарь — tools/cb/sync.mjs)
    static let cbSearch: CurrencySearch? = {
        guard let u = Bundle.main.url(forResource: "cb-search", withExtension: "json"), let d = try? Data(contentsOf: u) else { return nil }
        return CurrencySearch(data: d)
    }()

    /// Выбранный банк; не выбран — страны устройства, иначе ЕЦБ
    var cbBank: CbRates.Bank? {
        if let id = UserDefaults.standard.string(forKey: "cb_bank"), let b = Self.cbBanks.first(where: { $0.id == id }) { return b }
        let region = Locale.current.regionCode?.uppercased() ?? ""
        // у банка на несколько стран (BCEAO, ECCB) — список countries
        let here = { (b: CbRates.Bank) in b.country == region || ((b.o["countries"] as? [String])?.contains(region) ?? false) }
        return Self.cbBanks.first { here($0) && $0.variant != "buying" && !($0.variant ?? "").hasPrefix("informal") } ?? Self.cbBanks.first { $0.id == "ecb" }
    }
    func selectCbBank(_ id: String) {
        UserDefaults.standard.set(id, forKey: "cb_bank")
        sourceMode = Self.cbMode
        Task { await refresh(force: true) }
    }
    private static func cbGet(_ url: String, _ enc: String?) async throws -> String {
        CbRates.decode(try await RatesService.loader(url), enc)
    }

    /// Курс ЦБ меняется раз в день: пока запомненный лист действует, источники
    /// не трогаем вовсе. Новый запрос — когда по расписанию банка пора выйти
    /// следующему листу, или запомненному больше 12 часов; после неудачи — пауза.
    private struct CbCache: Codable { var list: CbRates.CbList; var at: Double }
    private static let cbBackoff: [Double] = [2, 5, 15, 30].map { $0 * 60 }
    /// Сколько ждать с прошлой попытки: после n неудач подряд — растущая пауза;
    /// без неудач — минута, если есть что показать, иначе можно сразу.
    static func cbWait(fails n: Int, hasCache: Bool) -> TimeInterval {
        n > 0 ? cbBackoff[min(n, cbBackoff.count) - 1] : (hasCache ? 60 : 0)
    }
    /// Счётчик неудач хранится по банку на диске (cb_try_<id>, как в вебе):
    /// перезапуск его не сбрасывает, и без кэша каждый запуск не бьёт в лежащий источник.
    func cbList(_ bank: CbRates.Bank, now: Date = Date()) async throws -> CbRates.CbList {
        let d = UserDefaults.standard, key = "cb_cache_" + bank.id, tryKey = "cb_try_" + bank.id
        let t = now.timeIntervalSince1970
        let c = d.data(forKey: key).flatMap { try? JSONDecoder().decode(CbCache.self, from: $0) }
        let age = c.map { t - $0.at } ?? .infinity
        if let c = c, age < 12 * 3600, CbRates.isCurrent(bank, c.list, now) || (c.list.current && age < 3600) { return c.list }
        // обновить не вышло — запомненный лист, но «действует» считаем заново: отметка при нём с прошлой
        // загрузки. Подтверждённый недавно действует и без расписания (праздник)
        let kept = c.map { c -> CbRates.CbList in
            var l = c.list
            l.current = CbRates.isCurrent(bank, l, now) || (l.current && age < 3 * 3600)
            return l
        }
        let tr = d.dictionary(forKey: tryKey)
        let n = (tr?["n"] as? Int) ?? 0, at = (tr?["at"] as? Double) ?? 0
        if t - at < Self.cbWait(fails: n, hasCache: c != nil) {   // не чаще, чем можно
            if let l = kept { return l }
            throw CbRates.Bad(what: "backoff")
        }
        // попытку отмечаем до запроса: выгрузили посреди него — пауза всё равно считается
        d.set(["n": n, "at": t], forKey: tryKey)
        do {
            let list = try await CbRates.load(bank, fetch: { url, s in try await Self.cbGet(url, s["enc"] as? String) },
                                              server: { id in try await Self.cbGet(Self.cbServer + "\(id).json", nil) }, now: now)
            d.set(["n": list.current ? 0 : n + 1, "at": t], forKey: tryKey)
            let at = (list.current || c == nil) ? t : c!.at
            d.set(try? JSONEncoder().encode(CbCache(list: list, at: at)), forKey: key)
            return list
        } catch {
            d.set(["n": n + 1, "at": t], forKey: tryKey)
            if let l = kept { return l }
            throw error
        }
    }

    /// Курсы ЦБ как у остальных источников (единиц валюты за единицу местной);
    /// валют не из листа — по рыночному курсу (цепочка «Авто»), с пометкой.
    private func cbRates() async throws -> ([String: Double], String, CbUi) {
        guard let bank = cbBank else { throw CbRates.Bad(what: "no bank") }
        let list = try await cbList(bank)
        var r: [String: Double] = [bank.cur: 1]
        for c in list.rates.keys { if let v = CbRates.localPerOne(list, bank.cur, c) { r[c] = 1 / v } }
        var market: [String] = []
        if currencies.contains(where: { r[$0] == nil }),
           let m = try? await RatesService.fetchRates(preferred: 0, codes: currencies), let base = m.rates[bank.cur], base > 0 {
            for (c, v) in m.rates where r[c] == nil { r[c] = v / base; market.append(c) }
        }
        return (r, "cb:" + bank.id, CbUi(id: bank.id, short: bank.label, name: bank.name, date: list.date,
                                         current: list.current, cur: bank.cur, inv: list.inv, raw: list.rates, market: market.sorted()))
    }

    /// Курс ЦБ: валюты нет ни в листе банка, ни на рынке — строка без суммы
    func cbUnlisted(_ code: String) -> Bool { cb != nil && rates[code] == nil }
    /// Курс в строке не банка — помечается
    func cbForeign(_ code: String) -> Bool { cb.map { $0.market.contains(code) || rates[code] == nil } ?? false }

    /// Число как его публикует банк: 117.646, 1, 51.7822
    private static func plain(_ v: Double) -> String {
        var s = String(format: "%.10f", v)
        while s.contains(".") && (s.hasSuffix("0") || s.hasSuffix(".")) { s.removeLast() }
        return s
    }

    // Списки кодов меняются редко: держим их сутки на диске, грузим одним запросом
    // на всех желающих (главный экран, «Добавить валюту», смена языка), после
    // неудачи снова — не раньше чем через 10 минут. Без этого — 5–6 загрузок на запуск.
    private static let codesKeep: TimeInterval = 24 * 3600, codesRetry: TimeInterval = 10 * 60
    static let codesNames = ["Coinbase", "FXRatesAPI", "ExchangeRate-API", "F.A.", "Frankfurter (ECB)"]
    private var codesTask: Task<[String: Set<String>], Never>?
    private var codesAt = 0.0, codesTriedAt = 0.0
    /// Подменяются в тестах
    var codesFetch: () async -> [String: Set<String>] = { await RatesService.fetchSourceCodes() }
    var codesStore = UserDefaults.standard

    func loadSourceCodes() async {
        let now = Date().timeIntervalSince1970
        if now - codesAt < Self.codesKeep { return }
        if let s = codesStore.dictionary(forKey: "source_codes"), let at = s["at"] as? Double, now - at < Self.codesKeep,
           let codes = s["codes"] as? [String: [String]] {
            sourceCodes = codes.mapValues(Set.init); codesAt = at; return
        }
        if let t = codesTask { _ = await t.value; return }
        guard now - codesTriedAt >= Self.codesRetry else { return }
        codesTriedAt = now
        let fetch = codesFetch
        let t = Task { await fetch() }
        codesTask = t
        let got = await t.value
        codesTask = nil
        if !got.isEmpty { sourceCodes = got }
        // F.A. — справочный список; без него набор не запоминаем. Если не ответил
        // другой источник, набор живёт 10 минут, а не сутки: иначе его фильтр пуст весь день
        if got["F.A."] != nil {
            let full = Set(Self.codesNames).isSubset(of: got.keys)
            let at = full ? now : now - Self.codesKeep + Self.codesRetry
            codesAt = at
            codesStore.set(["at": at, "codes": got.mapValues { Array($0).sorted() }], forKey: "source_codes")
        }
    }

    // MARK: расчёты (кросс-курс через EUR, динамическая база)

    var amountInEur: Double {
        let r = rates[baseCode] ?? 1
        return r != 0 ? activeAmount / r : 0
    }

    /// Сумма в строке: у базовой — ровно введённая, у остальных — пересчёт
    /// по курсу, умноженный на поправку.
    func converted(_ code: String) -> Double {
        if code == baseCode { return activeAmount }
        return amountInEur * (rates[code] ?? 0) * RateAdjust.factor(adjustPct)
    }

    var pivot: String { rates[baseCode] != nil ? baseCode : "EUR" }

    func rateLine(_ code: String) -> String {
        // курс ЦБ показываем так, как его публикует банк: к местной валюте, его единицами и знаками
        if let cb = cb, !adjusted {
            if code == cb.cur { return "" }
            if let r = cb.raw[code], r.count == 2 {
                return cb.inv ? "1 \(cb.cur) = \(Self.plain(r[0])) \(code)" : "\(Self.plain(r[1])) \(code) = \(Self.plain(r[0])) \(cb.cur)"
            }
            guard let x = rates[code], let l = rates[cb.cur], x > 0 else { return L10n.t("cb_not_listed", cb.short) }
            return "1 \(code) = \(SmartFormat.rate(l / x)) \(cb.cur) · " + L10n.t("cb_market_note", cb.short)
        }
        // У активной строки подписи нет: курс валюты к себе самой равен
        // единице и ничего не сообщает, а что в ней вводят — видно по рамке.
        if code == pivot { return "" }
        guard let r = rates[code], let p = rates[pivot], p != 0 else { return "" }
        return "1 \(pivot) = \(SmartFormat.rate(r / p * RateAdjust.factor(adjustPct))) \(code)"
    }

    // MARK: действия

    func setActive(_ code: String) {
        guard code != activeCode, !cbUnlisted(code) else { return }
        let shown = converted(code)
        activeCode = code
        // Без поправки строка с курсором сразу становится базой — как было
        // всегда. С поправкой база остаётся прежней, пока в новой строке не
        // наберут число: суммы при переходах не меняются.
        if !adjusted { activeAmount = shown; baseCode = code }
        inputText = SmartFormat.amount(shown, decimals: decimals, roundUp: roundUp)   // в поле ввода без группировки
    }

    func inputChanged(_ text: String) {
        // TextField сообщает об изменении и тогда, когда текст подставили мы
        // сами — при переключении строки. На Mac это происходит всегда, и если
        // принять такой «ввод» за настоящий, точная сумма заменится показанной,
        // округлённой: 1,1239 станет 1,13. Переключился туда-обратно пару раз —
        // и числа уползли, хотя ничего не вводили.
        guard text != inputText else { return }
        inputText = text
        baseCode = activeCode             // настоящий ввод: эта строка теперь база
        activeAmount = SmartFormat.parse(text, grouping: grouping)
        ReviewAsk.amountTyped()           // давно и часто пользуется — попросить оценку (Support/ReviewAsk)
    }

    func clearAll() {
        baseCode = activeCode
        activeAmount = 0
        inputText = "0"
    }

    // MARK: поправка к курсу

    func setAdjust(_ pct: Double) {
        let v = RateAdjust.clamp(pct)
        adjustResetFrom = nil
        guard v != adjustPct else { return }
        returnCursorToBase()
        adjustPct = v
        UserDefaults.standard.set(v, forKey: "adjust_pct")
        markUsed()        // 4 часа считаются от последнего использования, включая саму настройку
    }

    /// Курсор — на базовую строку: её число не пересчитано, и смена процента
    /// не должна менять то, что человек сейчас редактирует.
    private func returnCursorToBase() {
        guard activeCode != baseCode else { return }
        activeCode = baseCode
        inputText = SmartFormat.amount(activeAmount, decimals: decimals, roundUp: roundUp)
    }

    /// Приложение ушло с экрана (или им только что пользовались) — отсюда считаются
    /// сроки поправки и суммы. Здесь же записывается сумма: выгрузить могут в любой момент.
    func markUsed() {
        let d = UserDefaults.standard
        d.set(Date().timeIntervalSince1970, forKey: "adjust_left_at")
        // сумма как есть, без округления: 1,1239 должна вернуться 1,1239, а не 1,13
        if amountMemory != AmountMemory.session, activeAmount > 0 {
            d.set(baseCode, forKey: "saved_code")
            d.set(activeAmount, forKey: "saved_amount")
        } else { forgetAmount() }
    }

    private func forgetAmount() {
        UserDefaults.standard.removeObject(forKey: "saved_code")
        UserDefaults.standard.removeObject(forKey: "saved_amount")
    }

    /// Холодный запуск: вернуть сумму, если она ещё в сроке и её валюта в списке.
    private func restoreAmount() {
        let d = UserDefaults.standard
        guard AmountMemory.restoreOnLaunch(mode: amountMemory, leftAt: d.double(forKey: "adjust_left_at"),
                                           now: Date().timeIntervalSince1970),
              let code = d.string(forKey: "saved_code"), currencies.contains(code) else { return }
        let amount = d.double(forKey: "saved_amount")
        guard amount > 0, amount.isFinite else { return }
        baseCode = code
        activeCode = code
        activeAmount = amount
        inputText = SmartFormat.amount(amount, decimals: decimals, roundUp: roundUp)
    }

    /// Возврат на экран после перерыва дольше срока — снова стартовая сумма в первой
    /// валюте, как при первом запуске.
    func resetAmountIfExpired(now: TimeInterval = Date().timeIntervalSince1970) {
        guard AmountMemory.expired(mode: amountMemory, leftAt: UserDefaults.standard.double(forKey: "adjust_left_at"), now: now),
              let first = currencies.first,
              !(baseCode == first && activeCode == first && activeAmount == Self.startAmount) else { return }
        baseCode = first
        activeCode = first
        activeAmount = Self.startAmount
        inputText = SmartFormat.amount(Self.startAmount, decimals: decimals, roundUp: roundUp)
    }

    /// Вызывается при запуске и при возврате на экран
    func resetAdjustIfExpired(now: TimeInterval = Date().timeIntervalSince1970) {
        // поправка, заданная параметром запуска (тесты, кадры), отметки времени не имеет
        guard ScreenshotArgs.adjust == nil else { return }
        let left = UserDefaults.standard.double(forKey: "adjust_left_at")
        guard RateAdjust.shouldReset(pct: adjustPct, keep: adjustKeep, leftAt: left, now: now) else { return }
        let old = adjustPct
        returnCursorToBase()
        adjustPct = 0
        UserDefaults.standard.set(0.0, forKey: "adjust_pct")
        adjustResetFrom = old             // сброс не молчаливый: сообщение с «Вернуть»
    }

    /// Выбран источник, который отдаёт курсы только для валют на экране (Wise).
    private var activeIsOnDemand: Bool {
        (1...RatesService.sources.count).contains(sourceMode) && RatesService.sources[sourceMode - 1].fetch != nil
    }

    /// Можно ли добавить валюту, не меняя источник. У источника «по запросу»
    /// курса новой валюты ещё нет — он появится после добавления; такие
    /// источники знают обычные валюты (список — как у ExchangeRate-API).
    func isAvailableNow(_ code: String) -> Bool {
        rates[code] != nil || (activeIsOnDemand && (sourceCodes["ExchangeRate-API"]?.contains(code) ?? false))
    }

    func add(_ code: String) {
        guard !currencies.contains(code) else { return }
        currencies.append(code)
        // источник «по запросу» курса этой валюты ещё не спрашивал
        if activeIsOnDemand, rates[code] == nil { Task { await fetchAdded(code) } }
    }

    /// Источник «по запросу» спрашиваем только про новую валюту: полный повтор
    /// стоил бы запроса на каждую валюту на экране.
    func fetchAdded(_ code: String) async {
        guard activeIsOnDemand else { return }
        let src = RatesService.sources[sourceMode - 1]
        // на экране курсы резервного источника — смешивать нельзя, обновляем целиком
        guard currentSource == src.name, let fetch = src.fetch else { await refresh(force: true); return }
        guard let v = await fetch([code])?[code], currentSource == src.name, currencies.contains(code) else { return }
        rates[code] = v
        UserDefaults.standard.set(rates, forKey: "cached_rates")
    }

    func remove(_ code: String) {
        guard currencies.count > 2 else { return }
        currencies.removeAll { $0 == code }
        if baseCode == code, let f = currencies.first {
            // Удалили базовую строку: базой становится первая — с той суммой,
            // что в ней показана. Сначала перевод, потом смена базы:
            // converted() считает от baseCode, и в обратном порядке пересчёт
            // превращался в пустой — 100 USD после удаления USD становились 100 EUR.
            let amount = converted(f)
            baseCode = f
            activeCode = f
            activeAmount = amount
            inputText = SmartFormat.amount(amount, decimals: decimals, roundUp: roundUp)
        } else if activeCode == code {
            // удалили строку с курсором, база цела — курсор возвращается на неё
            returnCursorToBase()
        }
    }

    func move(from: IndexSet, to: Int) { currencies.move(fromOffsets: from, toOffset: to) }

    /// Перестановка перетаскиванием: код `dragged` встаёт на место кода `target`.
    func move(_ dragged: String, before target: String) {
        guard dragged != target,
              let from = currencies.firstIndex(of: dragged),
              let to = currencies.firstIndex(of: target) else { return }
        withAnimation {
            currencies.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    // Какие источники (номера в RatesService.sources) содержат код.
    // Источники «только вручную» сюда не входят: ни значка, ни предложения
    // переключиться на них в списке валют нет.
    func sourcesWith(_ code: String) -> [Int] {
        RatesService.sources.enumerated().compactMap { i, s in
            (!s.manualOnly && (sourceCodes[s.name]?.contains(code) ?? false)) ? i : nil
        }
    }

    /// Что можно добавить. Курсы живых источников содержат сотни кодов сверх
    /// списков (Coinbase — 600+ крипто-токенов), поэтому в перечень идут сами
    /// списки; пока они не загрузились — то, что есть в текущих курсах.
    var allCodesUnion: [String] {
        if sourceCodes.isEmpty { return rates.keys.sorted() }
        return sourceCodes.values.reduce(into: Set<String>()) { $0.formUnion($1) }.sorted()
    }

    func switchSourceAndAdd(_ code: String, sourceIdx: Int) async {
        sourceMode = sourceIdx + 1
        add(code)
        await refresh(force: true)
    }
}
