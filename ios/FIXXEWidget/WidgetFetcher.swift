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

    /// codes — валюты, нужные виджету (свои + список приложения)
    static func refresh(_ s: WidgetSnapshot, codes: [String]) async -> WidgetSnapshot? {
        await withTaskGroup(of: WidgetSnapshot?.self) { g in
            g.addTask { await load(s, codes: codes) }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(budget * 1e9)); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
    }

    private static func load(_ s: WidgetSnapshot, codes: [String]) async -> WidgetSnapshot? {
        var n = s
        if s.sourceMode == RatesService.sources.count + 1 {
            guard let id = s.cbBank ?? s.cb?.id, let bank = banks.first(where: { $0.id == id }),
                  let list = try? await CbRates.load(bank,
                        fetch: { url, o in CbRates.decode(try await RatesService.loader(url), o["enc"] as? String) },
                        server: { id in CbRates.decode(try await RatesService.loader(cbServer + "\(id).json"), nil) })
            else { return nil }
            var r: [String: Double] = [bank.cur: 1]
            for c in list.rates.keys { if let v = CbRates.localPerOne(list, bank.cur, c) { r[c] = 1 / v } }
            var market: [String] = []
            if codes.contains(where: { r[$0] == nil }),
               let m = try? await RatesService.fetchRates(preferred: 0, codes: codes), let base = m.rates[bank.cur], base > 0 {
                for (c, v) in m.rates where r[c] == nil { r[c] = v / base; market.append(c) }
            }
            n.rates = r; n.source = "cb:" + bank.id
            n.cb = WidgetSnapshot.Cb(id: bank.id, short: s.cb?.id == bank.id ? s.cb!.short : bank.short, date: list.date,
                                     current: list.current, cur: bank.cur, inv: list.inv, raw: list.rates, market: market.sorted())
        } else {
            guard let r = try? await RatesService.fetchRates(preferred: s.sourceMode, codes: codes) else { return nil }
            n.rates = r.rates; n.source = r.source; n.cb = nil
        }
        n.at = Date().timeIntervalSince1970
        WidgetSnapshot.saveRates(from: n)
        return WidgetSnapshot.load() ?? n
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
