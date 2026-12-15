import Foundation

/// Обновление курсов самим виджетом (раз в 4 часа) — тем же порядком источников,
/// что приложение. Курс ЦБ — лист выбранного банка; валюты не из листа — по рынку.
enum WidgetFetcher {
    static let banks: [CbRates.Bank] = {
        guard let u = Bundle.main.url(forResource: "cb-banks", withExtension: "json"),
              let d = try? Data(contentsOf: u) else { return [] }
        return CbRates.catalog(d)
    }()
    // rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
    // script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
    static let cbServer = "https://rates.fixxe.app/cb/"

    /// Общий срок загрузки: система не ждёт расширение долго, лучше показать прежние курсы
    static let budget: TimeInterval = 20

    static var cbMode: Int { RatesService.sources.count + 1 }

    /// Источник из настройки виджета: nil — как в приложении
    static func source(_ id: String?) -> String? { WidgetSource.normalize(id, banks: banks.map(\.id)) }

    /// Снимок с курсами источника этого виджета
    static func current(_ key: String?) -> WidgetSnapshot? {
        WidgetSnapshot.load().map { WidgetSource.pick(key, app: $0, own: key.flatMap(SourceRates.load)) }
    }

    /// Загрузить курсы источника key; codes — валюты, нужные виджету (свои + список приложения)
    static func refresh(_ app: WidgetSnapshot, source key: String?, codes: [String]) async -> Bool {
        await withTaskGroup(of: Bool.self) { g in
            g.addTask { await load(app, source: WidgetSource.toFetch(key, app: app, cbMode: cbMode), codes: codes) }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(budget * 1e9)); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
    }

    private static func load(_ app: WidgetSnapshot, source key: String?, codes: [String]) async -> Bool {
        let n: SourceRates
        let bankId = key == nil ? (app.sourceMode == cbMode ? app.cbBank ?? app.cb?.id ?? "" : nil) : WidgetSource.bankId(key)
        if let id = bankId {
            guard let bank = banks.first(where: { $0.id == id }),
                  let list = try? await CbRates.load(bank,
                        fetch: { url, o in CbRates.decode(try await RatesService.loader(url), o["enc"] as? String) },
                        server: { id in CbRates.decode(try await RatesService.loader(cbServer + "\(id).json"), nil) })
            else { return false }
            var r: [String: Double] = [bank.cur: 1]
            for c in list.rates.keys { if let v = CbRates.localPerOne(list, bank.cur, c) { r[c] = 1 / v } }
            var market: [String] = []
            if codes.contains(where: { r[$0] == nil }),
               let m = try? await RatesService.fetchRates(preferred: 0, codes: codes), let base = m.rates[bank.cur], base > 0 {
                for (c, v) in m.rates where r[c] == nil { r[c] = v / base; market.append(c) }
            }
            n = SourceRates(rates: r, source: WidgetSource.cb + bank.id, at: Date().timeIntervalSince1970,
                            cb: WidgetSnapshot.Cb(id: bank.id, short: bank.label, date: list.date, current: list.current,
                                                  cur: bank.cur, inv: list.inv, raw: list.rates, market: market.sorted()))
        } else {
            guard let r = try? await RatesService.fetchRates(preferred: key == nil ? app.sourceMode : 0, codes: codes) else { return false }
            n = SourceRates(rates: r.rates, source: r.source, at: Date().timeIntervalSince1970, cb: nil)
        }
        if let key = key { n.save(key); return true }
        var s = app
        s.rates = n.rates; s.source = n.source; s.at = n.at; s.cb = n.cb
        WidgetSnapshot.saveRates(from: s)
        return true
    }

    /// Лист ЦБ действует сейчас: подтверждён при загрузке и по расписанию банка следующий ещё
    /// не вышел, либо сервер подтвердил его меньше 3 часов назад (праздник — нового не будет)
    static func cbCurrent(_ cb: WidgetSnapshot.Cb, at: Double, _ now: Date) -> Bool {
        guard cb.current else { return false }
        if now.timeIntervalSince1970 - at < 3 * 3600 { return true }
        guard let bank = banks.first(where: { $0.id == cb.id }) else { return true }
        return CbRates.isCurrent(bank, CbRates.CbList(date: cb.date, rates: cb.raw, inv: cb.inv), now)
    }

    /// «8 дек.» у дневного курса, «1 дек. – 31 дек.» у курса на срок
    static func cbPeriod(_ cb: WidgetSnapshot.Cb) -> String {
        guard let b = banks.first(where: { $0.id == cb.id }), let to = CbRates.validTo(b, cb.date) else { return day(cb.date) }
        return "\(day(cb.date)) – \(day(to))"
    }
    static func day(_ iso: String) -> String {
        let p = DateFormatter(); p.dateFormat = "yyyy-MM-dd"; p.timeZone = TimeZone(identifier: "UTC")
        guard let d = p.date(from: iso) else { return iso }
        let loc = Locale(identifier: L10n.resolved())
        let f = DateFormatter(); f.locale = loc; f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = DateFormatter.dateFormat(fromTemplate: "dMMM", options: 0, locale: loc) ?? "d MMM"
        return f.string(from: d)
    }
}
