import Foundation

/// Снимок для виджета. Приложение пишет его в общую группу после каждой загрузки
/// курсов и смены настроек; виджет читает и, если ему пора, обновляет курсы сам.
struct WidgetSnapshot: Codable, Equatable {
    var rates: [String: Double]
    var source: String
    var at: Double
    var cb: Cb?
    var currencies: [String]
    var decimals: Int
    var grouping: Int
    var roundUp: Bool
    /// язык приложения (resolved): у виджета своего выбора языка нет
    var lang: String
    var sourceMode: Int
    var cbBank: String?

    /// Курс ЦБ: банк, дата листа, подтверждён ли; market — валюты по рыночному курсу
    struct Cb: Codable, Equatable {
        var id: String, short: String, date: String, current: Bool, cur: String, inv: Bool
        var raw: [String: [Double]], market: [String]
    }

    static let group = "group.com.karpinity.fixxe"
    private static let key = "widget_snapshot"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }
    static func load() -> WidgetSnapshot? {
        store?.data(forKey: key).flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }
    func save() { Self.store?.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    /// Курсы, загруженные виджетом, — поверх актуального снимка: пока шла загрузка,
    /// приложение могло сменить язык или список; эти поля не откатываем
    static func saveRates(from fetched: WidgetSnapshot) {
        guard var s = load() else { fetched.save(); return }
        guard s.sourceMode == fetched.sourceMode, fetched.at > s.at else { return }
        s.rates = fetched.rates; s.source = fetched.source; s.cb = fetched.cb; s.at = fetched.at
        s.save()
    }
}

/// Загруженные курсы одного источника — у виджетов со своим источником они отдельно от снимка приложения
struct SourceRates: Codable, Equatable {
    var rates: [String: Double]
    var source: String
    var at: Double
    var cb: WidgetSnapshot.Cb?

    private static func key(_ source: String) -> String { "widget_rates_" + source }
    static func load(_ source: String) -> SourceRates? {
        WidgetSnapshot.store?.data(forKey: key(source)).flatMap { try? JSONDecoder().decode(SourceRates.self, from: $0) }
    }
    func save(_ source: String) { WidgetSnapshot.store?.set(try? JSONEncoder().encode(self), forKey: Self.key(source)) }
}

/// Источник курсов виджета: nil — как в приложении, auto — рыночный курс, «cb:<банк>» —
/// центробанк. Те же правила, что WidgetSource на Android.
enum WidgetSource {
    static let auto = "auto"
    static let cb = "cb:"

    static func bankId(_ key: String?) -> String? {
        guard let k = key, k.hasPrefix(cb) else { return nil }
        return String(k.dropFirst(cb.count))
    }

    /// Незнакомое значение или банк, которого в каталоге нет, — как в приложении
    static func normalize(_ key: String?, banks: [String]) -> String? {
        key.flatMap { k in k == auto || bankId(k).map(banks.contains) == true ? k : nil }
    }

    /// Что запрашивать: источник тот же, что в приложении, — обновляем общий снимок, а не второй такой же
    static func toFetch(_ key: String?, app: WidgetSnapshot, cbMode: Int) -> String? {
        if key == auto, app.sourceMode == 0 { return nil }
        if let id = bankId(key), app.sourceMode == cbMode, app.cbBank == id { return nil }
        return key
    }

    /// Снимок для виджета: курсы своего источника или приложения, если источник тот же, —
    /// что новее. Своих ещё нет — снимок без курсов: чужие под видом своих не показываем
    static func pick(_ key: String?, app: WidgetSnapshot, own: SourceRates?) -> WidgetSnapshot {
        guard let key = key else { return app }
        let same = !app.rates.isEmpty && (key == auto ? app.sourceMode == 0 && app.cb == nil : app.source == key)
        if same, app.at >= (own?.at ?? 0) { return app }
        var s = app
        s.rates = own?.rates ?? [:]; s.source = own?.source ?? ""; s.at = own?.at ?? 0; s.cb = own?.cb
        return s
    }
}

struct WidgetRow: Equatable {
    let code: String, flag: String, amount: String
    /// в режиме ЦБ валюты нет в листе банка — сумма по рыночному курсу
    let market: Bool
}

/// Что показать в строке статуса; тексты — у отрисовки, на языке приложения
enum WidgetStatus: Equatable {
    /// курсов ещё нет: приложение ни разу их не загрузило
    case noData
    case market(at: Double, source: String)
    /// кэшу больше суток — предупредить не только цветом
    case stale(at: Double, source: String)
    case cb(WidgetSnapshot.Cb, current: Bool)
}

struct WidgetContent: Equatable {
    var rows: [WidgetRow]
    /// «1 EUR = 117.17 RSD» и обратный
    var rate: String, inverse: String
    var status: WidgetStatus
    /// ExchangeRate-API требует своей подписи (условие бесплатного тарифа)
    var erApi: Bool
    /// сумма 1: прямой курс и так виден крупно — малому виду нужен обратный
    var unit: Bool
}

/// Снимок → содержимое виджета. Те же правила, что WidgetModelBuilder на Android.
enum WidgetContentBuilder {
    static let staleAge: Double = 24 * 60 * 60

    static func build(_ s: WidgetSnapshot?, codes own: [String]?, amount a: Double, now: Date,
                      cbCurrent: (WidgetSnapshot.Cb) -> Bool = { $0.current },
                      flag: (String) -> String = { _ in "" }) -> WidgetContent {
        guard let s = s, !s.rates.isEmpty, s.at > 0 else {
            return WidgetContent(rows: [], rate: "", inverse: "", status: .noData, erApi: false, unit: true)
        }
        // валюты без курса у этого источника пропускаем, как строки в приложении; своих меньше
        // двух (одну выбрали, другую удалили из приложения) — добираем из списка приложения
        let avail = { (c: String) in (s.rates[c] ?? 0) > 0 }
        var codes: [String] = []
        for c in (own ?? []) where avail(c) && !codes.contains(c) { codes.append(c) }
        if codes.count < 2 { for c in s.currencies where avail(c) && !codes.contains(c) { codes.append(c) } }
        // 0, отрицательная или бесконечная сумма из настройки — 1
        let amount = a > 0 && a < 1e12 ? a : 1
        var rows: [WidgetRow] = []
        if let base = codes.first, let b = s.rates[base] {
            for (i, c) in codes.enumerated() {
                let v = amount * s.rates[c]! / b
                // от суммы 1 пересчёт — это и есть курс: точность курса, а не округление сумм
                let text = amount == 1 && i > 0 ? SmartFormat.group(SmartFormat.rate(v), mode: s.grouping)
                    : SmartFormat.amount(v, decimals: s.decimals, grouping: s.grouping, roundUp: s.roundUp)
                rows.append(WidgetRow(code: c, flag: flag(c), amount: text, market: s.cb?.market.contains(c) ?? false))
            }
        }
        var rate = "", inverse = ""
        if codes.count > 1 {
            let x = codes[0], y = codes[1], rx = s.rates[x]!, ry = s.rates[y]!
            rate = "1 \(x) = \(SmartFormat.rate(ry / rx)) \(y)"
            inverse = "1 \(y) = \(SmartFormat.rate(rx / ry)) \(x)"
        }
        let status: WidgetStatus
        if let cb = s.cb { status = .cb(cb, current: cbCurrent(cb)) }
        else if now.timeIntervalSince1970 - s.at > staleAge { status = .stale(at: s.at, source: s.source) }
        else { status = .market(at: s.at, source: s.source) }
        return WidgetContent(rows: rows, rate: rate, inverse: inverse, status: status,
                             erApi: s.cb == nil && s.source == "ExchangeRate-API", unit: amount == 1)
    }

    /// Короткое имя источника, как в шапке приложения; дефис неразрывный
    static func shortSource(_ name: String) -> String {
        switch name {
        case "FXRatesAPI": return "FXR\u{2011}API"
        case "ExchangeRate-API": return "ER\u{2011}API"
        case "Frankfurter (ECB)": return "Fra.ECB"
        default: return name
        }
    }
}
