import Foundation

/// Как называть банк в списках: страна на языке приложения, банк с вариантом курса.
/// Один порядок и одни подписи в настройках приложения и виджета.
extension CbRates.Bank {
    /// своё название, если задано в каталоге (Македония — без «Северной»), иначе из справочника стран
    var countryName: String {
        let lang = L10n.resolved()
        return (o["names"] as? [String: String])?[lang]
            ?? Locale(identifier: lang).localizedString(forRegionCode: country) ?? name
    }
    /// «TCMB (покупка)» — у банка с вариантами курса
    var label: String { variant.map { "\(short) (\(L10n.t("cb_variant_" + $0)))" } ?? short }
    /// ключ для поиска: в словаре cb-search.json id без дефисов
    var searchKey: String { id.replacingOccurrences(of: "-", with: "").uppercased() }

    /// По алфавиту стран; у одной страны основной курс первым, остальные — в порядке каталога (sorted нестабилен)
    static func byCountry(_ banks: [CbRates.Bank]) -> [CbRates.Bank] {
        let loc = Locale(identifier: L10n.resolved())
        let second = { (b: CbRates.Bank) in b.variant == "buying" || (b.variant ?? "").hasPrefix("informal") }
        return banks.enumerated().map { (i: $0.offset, b: $0.element, name: $0.element.countryName) }.sorted {
            if $0.name != $1.name { return $0.name.compare($1.name, locale: loc) == .orderedAscending }
            if second($0.b) != second($1.b) { return !second($0.b) }
            return $0.i < $1.i
        }.map(\.b)
    }
}
