import WidgetKit
import SwiftUI
import AppIntents

// MARK: настройка — источник курсов, валюты из списка приложения и сумма первой

struct CurrencyEntity: AppEntity {
    let id: String
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Currency"
    static var defaultQuery = CurrencyQuery()
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(CurrencyData.flagOrNil(id) ?? "") \(id)",
                              subtitle: "\(CurrencyData.displayName(id) ?? "")")
    }
}

struct CurrencyQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [CurrencyEntity] { identifiers.map(CurrencyEntity.init) }
    /// свои валюты — из списка приложения, в его порядке
    func suggestedEntities() async throws -> [CurrencyEntity] {
        (WidgetSnapshot.load()?.currencies ?? ["EUR", "USD"]).map(CurrencyEntity.init)
    }
}

/// Источник курсов виджета: «Как в приложении», рыночный или центробанк (см. WidgetSource)
struct SourceEntity: AppEntity {
    let id: String
    static let app = SourceEntity(id: "app")
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Source"
    static var defaultQuery = SourceQuery()
    var displayRepresentation: DisplayRepresentation {
        if let b = WidgetFetcher.banks.first(where: { $0.id == WidgetSource.bankId(id) }) {
            return DisplayRepresentation(title: "\(CurrencyData.flagOrNil(b.cur) ?? "") \(b.countryName) · \(b.label)", subtitle: "\(b.name)")
        }
        return DisplayRepresentation(title: "\(L10n.t(id == WidgetSource.auto ? "market_rate" : "widget_source_app"))")
    }
}

struct SourceQuery: EntityStringQuery {
    private static let fixed = [SourceEntity.app, SourceEntity(id: WidgetSource.auto)]
    /// подписи — на языке приложения, как и сам виджет
    private func useAppLanguage() { if let lang = WidgetSnapshot.load()?.lang { L10n.override = lang } }

    func entities(for identifiers: [String]) async throws -> [SourceEntity] {
        useAppLanguage()
        return identifiers.map { SourceEntity(id: WidgetFetcher.source($0) ?? SourceEntity.app.id) }
    }
    func suggestedEntities() async throws -> [SourceEntity] {
        useAppLanguage()
        return Self.fixed + CbRates.Bank.byCountry(WidgetFetcher.banks).map { SourceEntity(id: WidgetSource.cb + $0.id) }
    }
    /// Поиск тем же движком, что в приложении: страна на любом языке, город, опечатки
    func entities(matching string: String) async throws -> [SourceEntity] {
        useAppLanguage()
        guard let u = Bundle.main.url(forResource: "cb-search", withExtension: "json"), let d = try? Data(contentsOf: u),
              let idx = CurrencySearch(data: d) else { return [] }
        let byKey = Dictionary(uniqueKeysWithValues: WidgetFetcher.banks.map { ($0.searchKey, $0.id) })
        return idx.search(string, codes: Array(byKey.keys)).compactMap { h in byKey[h.code].map { SourceEntity(id: WidgetSource.cb + $0) } }
    }
    func defaultResult() async -> SourceEntity? { useAppLanguage(); return .app }
}

struct RatesIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "FIXXE"
    /// пусто (виджеты до 1.79) — как в приложении
    @Parameter(title: "Source") var source: SourceEntity?
    /// пусто — первые валюты из списка приложения
    @Parameter(title: "Currencies") var currencies: [CurrencyEntity]?
    @Parameter(title: "Amount", default: 1) var amount: Double
}

// MARK: таймлайн

struct RatesEntry: TimelineEntry {
    let date: Date
    let content: WidgetContent
}

struct Provider: AppIntentTimelineProvider {
    /// фоновое обновление курсов — раз в 4 часа (решение владельца)
    static let period: TimeInterval = 4 * 3600

    func placeholder(in context: Context) -> RatesEntry { RatesEntry(date: Date(), content: Self.sample) }

    func snapshot(for config: RatesIntent, in context: Context) async -> RatesEntry {
        let s = WidgetFetcher.current(WidgetFetcher.source(config.source?.id))
        return RatesEntry(date: Date(), content: s == nil && context.isPreview ? Self.sample : Self.content(s, config, Date()))
    }

    func timeline(for config: RatesIntent, in context: Context) async -> Timeline<RatesEntry> {
        let key = WidgetFetcher.source(config.source?.id)
        var s = WidgetFetcher.current(key)
        var failed = false
        if let app = WidgetSnapshot.load(), Date().timeIntervalSince1970 - (s?.at ?? 0) >= Self.period {
            // свои валюты виджета тоже нужны источникам «по запросу» (Wise) и рынку в режиме ЦБ
            let codes = (config.currencies?.map(\.id) ?? []) + app.currencies
            if await WidgetFetcher.refresh(app, source: key, codes: codes) { s = WidgetFetcher.current(key) } else { failed = true }
        }
        let now = Date()
        var entries = [RatesEntry(date: now, content: Self.content(s, config, now))]
        // в момент, когда кэшу исполнятся сутки, — запись с «⚠ устарело», без сети и бюджета обновлений
        if let s = s, s.cb == nil, !s.rates.isEmpty {
            let staleAt = Date(timeIntervalSince1970: s.at + WidgetContentBuilder.staleAge + 60)
            if staleAt > now { entries.append(RatesEntry(date: staleAt, content: Self.content(s, config, staleAt))) }
        }
        // следующий раз — когда курсам исполнится 4 часа, а не через 4 часа от «сейчас»;
        // не вышло загрузить — снова через полчаса
        let due = s.map { Date(timeIntervalSince1970: $0.at + Self.period) } ?? now.addingTimeInterval(Self.period)
        let next = failed ? now.addingTimeInterval(30 * 60) : max(now.addingTimeInterval(15 * 60), min(due, now.addingTimeInterval(Self.period)))
        return Timeline(entries: entries, policy: .after(next))
    }

    static func content(_ s: WidgetSnapshot?, _ c: RatesIntent, _ now: Date) -> WidgetContent {
        if let s = s { L10n.override = s.lang }
        return WidgetContentBuilder.build(s, codes: c.currencies?.map(\.id), amount: c.amount, now: now,
                                          cbCurrent: { WidgetFetcher.cbCurrent($0, at: s?.at ?? 0, now) },
                                          flag: { CurrencyData.flagOrNil($0) ?? "" })
    }

    /// вид в галерее виджетов — пример, не настоящие курсы
    static let sample = WidgetContentBuilder.build(
        WidgetSnapshot(rates: ["EUR": 1, "USD": 1.165, "GBP": 0.874, "JPY": 181.2], source: "Coinbase",
                       at: Date().timeIntervalSince1970, cb: nil, currencies: ["EUR", "USD", "GBP", "JPY"],
                       decimals: 2, grouping: 1, roundUp: true, lang: L10n.resolved(), sourceMode: 0, cbBank: nil),
        codes: nil, amount: 1, now: Date(), flag: { CurrencyData.flagOrNil($0) ?? "" })
}

// MARK: вид

struct RatesWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: RatesEntry
    var c: WidgetContent { entry.content }

    var body: some View {
        content.environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder var content: some View {
        switch family {
        case .accessoryInline:
            // одна строка: курс и время (источник не помещается); устаревшее — со знаком ⚠
            if c.rows.count > 1, let at = statusAt {
                Text("\(warn ? "⚠ " : "")\(c.rate) · \(Self.time(at, entry.date))")
            } else { Text(statusShort) }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                if c.rows.count > 1 {
                    Text(c.rate).font(.headline).minimumScaleFactor(0.6).lineLimit(1)
                    Text(c.inverse).font(.caption).minimumScaleFactor(0.6).lineLimit(1)
                }
                Text(statusShort).font(.caption2).lineLimit(2).minimumScaleFactor(0.7)
                if c.erApi { attribution }
            }
            .accessibilityElement(children: .combine)
        case .systemSmall: small
        default: list(max: family == .systemLarge ? 8 : 4)
        }
    }

    /// время курса для короткой строки; у ЦБ — дата листа в статусе, времени нет
    var statusAt: Double? {
        switch c.status { case .market(let at, _), .stale(let at, _): return at; default: return nil }
    }

    var small: some View {
        VStack(alignment: .leading, spacing: 2) {
            if c.rows.count > 1 {
                let a = c.rows[0], b = c.rows[1]
                Text("\(a.flag) \(a.amount) \(a.code)").font(.footnote).foregroundStyle(.secondary)
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("\(b.amount) \(b.code)\(b.market ? " *" : "")").font(.title2.bold())
                    .minimumScaleFactor(0.4).lineLimit(1)
                Text(c.unit ? c.inverse : c.rate).font(.caption2).foregroundStyle(.secondary)
                    .minimumScaleFactor(0.6).lineLimit(1)
            }
            Spacer(minLength: 4)
            status(short: true, lines: 3)
            if c.erApi { attribution }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    func list(max: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Spacer(minLength: 0)
            ForEach(Array(c.rows.prefix(max).enumerated()), id: \.offset) { i, r in
                HStack {
                    Text("\(r.flag) \(r.code)\(r.market ? " *" : "")").foregroundStyle(.secondary)
                    Spacer()
                    Text(r.amount).fontWeight(i == 0 ? .bold : .regular).minimumScaleFactor(0.5).lineLimit(1)
                }
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 2)
            status(short: false)
            if c.erApi { attribution }
        }
    }

    /// Те же правила, что в шапке приложения; устаревшее и недействующее — со знаком ⚠, не только цветом
    func status(short: Bool, lines: Int = 2) -> some View {
        Text(statusText(short: short)).font(.caption2).lineLimit(lines).minimumScaleFactor(0.8)
            .foregroundStyle(warn ? Color.orange : Color.secondary)
    }

    var warn: Bool {
        switch c.status { case .stale: return true; case .cb(_, let cur): return !cur; default: return false }
    }

    var statusShort: String { statusText(short: true) }

    /// подпись ExchangeRate-API — своей строкой, ни с чем не склеивается (условие их тарифа)
    var attribution: some View {
        Text("Rates By Exchange Rate API").font(.system(size: 9)).foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.6)
    }

    /// В малом виде и на экране блокировки — коротко, чтобы время и источник не обрезались
    func statusText(short: Bool) -> String {
        let src = { (n: String) in c.erApi ? "" : WidgetContentBuilder.shortSource(n) }
        let join = { (p: [String]) in p.filter { !$0.isEmpty }.joined(separator: " · ") }
        var t: String
        switch c.status {
        case .noData: t = L10n.t("widget_no_data")
        case .stale(let at, let s):
            t = short ? "⚠ " + join([Self.time(at, entry.date), src(s)])
                : L10n.t("rates_stale", Self.time(at, entry.date), src(s)).trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        case .market(let at, let s):
            t = join((short ? [] : [L10n.t("market_rate")]) + [Self.time(at, entry.date), src(s)])
        case .cb(let cb, let cur):
            let on = L10n.t("cb_rate_on", cb.short, WidgetFetcher.cbPeriod(cb))
            t = cur ? on : (short ? "⚠ " + on : L10n.t("cb_rate_old", cb.short, WidgetFetcher.cbPeriod(cb)))
        }
        if !short, case .cb(let cb, _) = c.status, c.rows.contains(where: \.market) { t += " · * " + L10n.t("cb_market_note", cb.short) }
        return t
    }

    /// в день записи — только часы, иначе ещё день и месяц (как в шапке приложения). Записи
    /// рисуются заранее: «сегодня» считаем от даты записи, а не от момента отрисовки
    static func time(_ at: Double, _ ref: Date) -> String {
        let d = Date(timeIntervalSince1970: at), loc = Locale(identifier: L10n.resolved())
        let f = DateFormatter(); f.locale = loc
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: ref) ? "HH:mm"
            : (DateFormatter.dateFormat(fromTemplate: "dMMM", options: 0, locale: loc) ?? "d MMM") + " HH:mm"
        return f.string(from: d)
    }
}

struct RatesWidget: Widget {
    var body: some WidgetConfiguration {
        // описание в галерее — на языке приложения, как и сам виджет
        if let lang = WidgetSnapshot.load()?.lang { L10n.override = lang }
        return AppIntentConfiguration(kind: "FIXXERates", intent: RatesIntent.self, provider: Provider()) { entry in
            RatesWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("FIXXE")
        .description(L10n.t("widget_description"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct FIXXEWidgets: WidgetBundle {
    var body: some Widget { RatesWidget() }
}
