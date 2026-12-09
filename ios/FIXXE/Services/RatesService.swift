import Foundation

/// Источник курсов: та же цепочка, что в Android и веб-версии. База у всех — EUR.
struct RateSource {
    let name: String
    let short: String            // подпись на чипе в списке валют
    let colorHex: String
    let site: String             // куда ведёт подпись в подвале
    var urls: [String] = []
    /// Только по ручному выбору в настройках: ни в «Авто», ни в резерв не
    /// попадает, в списке валют не показывается. Так подключён Wise — его
    /// адрес недокументирован и может исчезнуть без предупреждения.
    var manualOnly = false
    var parse: (Data) throws -> [String: Double] = { _ in [:] }
    /// Свой способ загрузки вместо «адрес + разбор»: получает коды валют,
    /// которые сейчас на экране, и возвращает курсы только для них.
    var fetch: (([String]) async -> [String: Double]?)? = nil

    /// Название в настройках
    var title: String { manualOnly ? name + " (beta)" : name }
}

enum RatesError: Error { case allFailed }

enum RatesService {
    /// Порядок = приоритет в режиме «Авто». Первые два — живые: обновляются
    /// раз в минуту и идут вплотную к среднерыночному курсу. Следующие три
    /// обновляются раз в сутки и остаются запасными. Номер источника + 1 —
    /// значение настройки `source`, поэтому новые добавлять только в конец
    /// (или переносить сохранённый выбор, см. `migrateSource`).
    static let sources: [RateSource] = [
        RateSource(name: "Coinbase", short: "Coinbase", colorHex: "5E35B1",
                   site: "https://www.coinbase.com",
                   urls: ["https://api.coinbase.com/v2/exchange-rates?currency=EUR"],
                   parse: { data in
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = o["data"] as? [String: Any],
                  let rates = d["rates"] as? [String: Any] else { throw RatesError.allFailed }
            return numRates(rates)
        }),
        RateSource(name: "FXRatesAPI", short: "FXRates", colorHex: "00796B",
                   site: "https://fxratesapi.com",
                   urls: ["https://api.fxratesapi.com/latest?base=EUR"],
                   parse: { data in
            // отказ (лимит, сбой) приходит с кодом 200 и success=false —
            // это ошибка источника, а не пустой набор курсов
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (o["success"] as? Bool) == true,
                  let rates = o["rates"] as? [String: Any] else { throw RatesError.allFailed }
            return numRates(rates)
        }),
        RateSource(name: "ExchangeRate-API", short: "er-api", colorHex: "1565C0",
                   site: "https://www.exchangerate-api.com",
                   urls: ["https://open.er-api.com/v6/latest/EUR"],
                   parse: { data in
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (o["result"] as? String) == "success",
                  let rates = o["rates"] as? [String: Any] else { throw RatesError.allFailed }
            return numRates(rates)
        }),
        RateSource(name: "F.A.", short: "F.A.", colorHex: "43A047",
                   site: "https://github.com/fawazahmed0/exchange-api",
                   urls: ["https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/eur.json",
                          "https://latest.currency-api.pages.dev/v1/currencies/eur.json"],
                   parse: { data in
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eur = o["eur"] as? [String: Any] else { throw RatesError.allFailed }
            return numRates(eur)
        }),
        RateSource(name: "Frankfurter (ECB)", short: "ECB", colorHex: "FB8C00",
                   site: "https://frankfurter.dev",
                   // v2, курс ЕЦБ: [{date, base, quote, rate}]; v1 у Frankfurter устарел
                   urls: ["https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR"],
                   parse: { data in try frankfurterV2(data) }),
        RateSource(name: "Wise", short: "Wise", colorHex: "546E7A",
                   site: "https://wise.com",
                   manualOnly: true,
                   fetch: { codes in await wiseRates(codes) }),
    ]

    /// Один фильтр для всех источников: Coinbase и FXRatesAPI отдают курсы строками
    /// вперемешку с мусором («0.8899» → число), у других бывают нули и 1e999 (∞).
    /// Нули, отрицательные, бесконечные и нечисловые значения отбрасываем.
    static func numRates(_ o: [String: Any]) -> [String: Double] {
        var out: [String: Double] = [:]
        for (k, v) in o {
            let n = (v as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }
            let d = n ?? (v as? String).flatMap(Double.init)
            if let d = d, d > 0, d.isFinite { out[k.uppercased()] = d }
        }
        return out
    }

    /// Не больше 2 МБ на ответ: курсы любого источника занимают десятки КБ.
    static let maxBytes = 2 << 20
    /// 8 с тишины или 15 с на весь ответ вместе с телом: сервер, отдающий по
    /// байту, иначе держал бы обновление сколько угодно.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.timeoutIntervalForResource = 15
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    static func get(_ url: String) async throws -> Data {
        guard let u = URL(string: url) else { throw RatesError.allFailed }
        var req = URLRequest(url: u)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (bytes, resp) = try await session.bytes(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, resp.expectedContentLength <= maxBytes else {
            bytes.task.cancel(); throw RatesError.allFailed
        }
        var out = Data()
        out.reserveCapacity(Int(min(max(resp.expectedContentLength, 0), Int64(maxBytes))))
        for try await b in bytes {
            out.append(b)
            if out.count > maxBytes { bytes.task.cancel(); throw RatesError.allFailed }
        }
        return out
    }

    /// Загрузка по адресу. Подменяется в тестах: источники проверяются без сети.
    static var loader: (String) async throws -> Data = { try await get($0) }

    /// В каком порядке пробовать источники. preferred: 0 — «Авто», 1…N —
    /// этот первым, остальные резервом. Источники «только вручную» в резерв
    /// не идут: они участвуют, лишь когда выбраны сами.
    static func order(preferred: Int) -> [RateSource] {
        let auto = sources.filter { !$0.manualOnly }
        guard preferred >= 1 && preferred <= sources.count else { return auto }
        let p = sources[preferred - 1]
        return [p] + auto.filter { $0.name != p.name }
    }

    /// До 1.65 источников было три: 1 — ExchangeRate-API, 2 — F.A., 3 —
    /// Frankfurter. Теперь перед ними встали Coinbase и FXRatesAPI, и
    /// сохранённый выбор сдвигается на два — один раз, иначе у выбравшего
    /// «F.A.» молча включился бы FXRatesAPI.
    static func migrateSource(_ mode: Int, version: Int) -> Int {
        (version < 2 && (1...3).contains(mode)) ? mode + 2 : mode
    }

    /// Пробует источники по очереди. codes — валюты на экране (нужны
    /// источникам, которые отдают курсы по одной паре).
    /// Frankfurter v2: [{"quote":"USD","rate":1.0865,...}] → курсы к EUR, с самой EUR=1
    static func frankfurterV2(_ data: Data) throws -> [String: Double] {
        guard let a = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw RatesError.allFailed }
        var o: [String: Any] = [:]
        for x in a { if let q = x["quote"] as? String, let r = x["rate"] { o[q] = r } }
        return numRates(o).merging(["EUR": 1]) { _, eur in eur }
    }

    static func fetchRates(preferred: Int, codes: [String]) async throws -> (rates: [String: Double], source: String) {
        for src in order(preferred: preferred) {
            if let fetch = src.fetch {
                if let rates = await fetch(codes), rates.count >= 2 { return (rates, src.name) }
                continue
            }
            for url in src.urls {
                if let data = try? await loader(url),
                   let rates = try? src.parse(data), rates.count >= 2 {
                    return (rates, src.name)
                }
            }
        }
        throw RatesError.allFailed
    }

    /// Курс Wise по валюте помним 5 минут: повторное обновление и добавление
    /// валюты не спрашивают заново те, что уже спрошены.
    final class Memo {
        private let lock = NSLock()
        private var m: [String: (v: Double, at: Date)] = [:]
        func get(_ c: String, keep: TimeInterval) -> Double? {
            lock.lock(); defer { lock.unlock() }
            return m[c].flatMap { Date().timeIntervalSince($0.at) < keep ? $0.v : nil }
        }
        func put(_ c: String, _ v: Double) { lock.lock(); m[c] = (v, Date()); lock.unlock() }
        func clear() { lock.lock(); m = [:]; lock.unlock() }
    }
    static let wiseMemo = Memo()
    static let wiseKeep: TimeInterval = 5 * 60
    /// Не больше 4 запросов к Wise одновременно: список из 20 валют иначе
    /// уходил бы 20 запросами разом.
    static let wiseParallel = 4

    /// Wise отдаёт одну пару за запрос — спрашиваем только валюты на экране.
    static func wiseRates(_ codes: [String]) async -> [String: Double]? {
        var out: [String: Double] = ["EUR": 1]
        var need: [String] = []
        for c in Set(codes.filter { $0 != "EUR" && $0.allSatisfy { $0.isLetter || $0.isNumber } }).sorted() {
            if let v = wiseMemo.get(c, keep: wiseKeep) { out[c] = v } else { need.append(c) }
        }
        await withTaskGroup(of: (String, Double?).self) { group in
            var rest = need.makeIterator()
            func ask(_ c: String) {
                group.addTask {
                    let d = try? await loader("https://wise.com/rates/live?source=EUR&target=\(c)")
                    return (c, d.flatMap(wiseValue))
                }
            }
            for _ in 0..<wiseParallel { if let c = rest.next() { ask(c) } }
            for await (c, v) in group {
                if let v = v { out[c] = v; wiseMemo.put(c, v) }
                if let n = rest.next() { ask(n) }
            }
        }
        return out.count >= 2 ? out : nil
    }

    static func wiseValue(_ data: Data) -> Double? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = (o["value"] as? NSNumber)?.doubleValue, v > 0, v.isFinite else { return nil }
        return v
    }

    /// Какая валюта в каком источнике есть (для значков в поиске)
    static func fetchSourceCodes() async -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        if let d = try? await loader("https://open.er-api.com/v6/latest/EUR"),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           (o["result"] as? String) == "success", let r = o["rates"] as? [String: Any] {
            out["ExchangeRate-API"] = Set(r.keys)
        }
        for u in ["https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies.json",
                  "https://latest.currency-api.pages.dev/v1/currencies.json"] {
            if let d = try? await loader(u),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                out["F.A."] = Set(o.keys.map { $0.uppercased() }); break
            }
        }
        if let d = try? await loader("https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR"), let r = try? frankfurterV2(d) {
            out["Frankfurter (ECB)"] = Set(r.keys)
        }
        // Coinbase отдаёт 600+ кодов, большей частью мелкие крипто-токены. В
        // списке «Добавить валюту» от живых источников остаётся только то,
        // что знают справочные три: список не разбухает втрое.
        let known = out.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        for src in sources.prefix(2) {
            guard let url = src.urls.first, let d = try? await loader(url),
                  let rates = try? src.parse(d), !rates.isEmpty else { continue }
            let codes = Set(rates.keys)
            out[src.name] = known.isEmpty ? codes : codes.intersection(known)
        }
        return out
    }
}
