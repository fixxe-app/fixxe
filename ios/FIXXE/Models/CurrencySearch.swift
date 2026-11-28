import Foundation

/// Поиск валют в окне «Добавить валюту». Тот же алгоритм, что web/search.js
/// (эталон) и Android CurrencySearch.kt; общие проверки — tools/search/cases.json.
/// Словарь search-data.json собирает tools/gen-search.mjs. Длины и сравнения —
/// в UTF-16, как в JS и Kotlin.
final class CurrencySearch {
    struct Hit: Equatable { let code: String; let hint: String? }

    private typealias U = [UInt16]
    private struct Term { let orig: String; let k: U; let sp: U; let words: [U]; let cyr: Bool }
    private struct Country { let a2: String; let a3: String; let name: String }
    private struct Item { let code: String; let name: String; let nameKey: U; let terms: [Term]; let countries: [Country] }
    private struct Match { let rank: Int; let hint: String? }

    private var items: [String: Item] = [:]
    private var pop: [String: Int] = [:]

    /// Словарь (~0,4 МБ) разбирается один раз; первым к нему обращается фон при запуске
    static let shared: CurrencySearch? = {
        guard let url = Bundle.main.url(forResource: "search-data", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return CurrencySearch(data: data)
    }()

    init?(data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let c = root["c"] as? [String: [String: Any]] else { return nil }
        for (i, code) in ((root["popular"] as? [String]) ?? []).enumerated() { pop[code] = i }
        for (code, e) in c {
            let terms = ((e["t"] as? [String]) ?? []).map { o -> Term in
                let k = U(Self.skel(o).utf16)
                return Term(orig: o, k: k, sp: [32] + k, words: k.split(separator: 32).map(U.init), cyr: Self.isCyr(o))
            }
            let countries = ((e["k"] as? [[String]]) ?? []).filter { $0.count == 3 }.map { Country(a2: $0[0], a3: $0[1], name: $0[2]) }
            let name = (e["n"] as? String) ?? ""
            items[code] = Item(code: code, name: name, nameKey: U(Self.skel(name).utf16), terms: terms, countries: countries)
        }
    }

    /// Английское название из словаря (у криптовалют и редких валют его нет в приложении)
    func name(_ code: String) -> String? { items[code].flatMap { $0.name.isEmpty ? nil : $0.name } }

    /// Найденные коды по порядку; hint — почему нашлась (страна, другой язык, символ)
    func search(_ query: String, codes: [String]) -> [Hit] {
        let raw = query.trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return codes.map { Hit(code: $0, hint: nil) } }
        func run(_ s: String) -> [Match?] {
            let q = U(Self.skel(s).utf16), qc = Self.codeKey(s), qCyr = Self.isCyr(s)
            return codes.map { matchOne(items[$0] ?? Item(code: $0, name: "", nameKey: [], terms: [], countries: []), q, qc, qCyr) }
        }
        var found = run(raw)
        // Неверная раскладка (ЙЦУКЕН ↔ QWERTY) — только если сам запрос ничего толком не нашёл
        if !found.contains(where: { ($0?.rank ?? 9) <= 3 }) {
            let alt = Self.swapLayout(raw)
            if alt != raw.lowercased() {
                for (i, m) in run(alt).enumerated() {
                    guard let m = m, let r = Self.layoutRank[m.rank] else { continue }
                    if found[i] == nil || r < found[i]!.rank { found[i] = Match(rank: r, hint: m.hint) }
                }
            }
        }
        return codes.indices.filter { found[$0] != nil }.sorted { a, b in
            let ra = found[a]!.rank, rb = found[b]!.rank
            if ra != rb { return ra < rb }
            let pa = pop[codes[a]] ?? 1_000_000, pb = pop[codes[b]] ?? 1_000_000
            if pa != pb { return pa < pb }
            return Array(codes[a].utf16).lexicographicallyPrecedes(Array(codes[b].utf16))
        }.map { Hit(code: codes[$0], hint: found[$0]!.hint) }
    }

    // 0 — код целиком, 1 — начало кода или код страны, 2 — название целиком,
    // 3 — начало слова, 4 — подстрока, 6 — одна опечатка
    private func matchOne(_ it: Item, _ q: U, _ qc: String, _ qCyr: Bool) -> Match? {
        let c = it.code
        if !qc.isEmpty {
            if c == qc { return Match(rank: 0, hint: nil) }
            if c.hasPrefix(qc) { return Match(rank: 1, hint: nil) }
            for k in it.countries where k.a2 == qc || k.a3 == qc { return Match(rank: 1, hint: k.name) }
        }
        if q.isEmpty { return nil }
        var bestRank = 9
        var best: Term?
        let sq: U = [32] + q
        let sub = Self.substrOk(q)
        for t in it.terms {
            let r = t.k == q ? 2 : Self.has(t.sp, sq) ? 3 : (sub && Self.has(t.k, q)) ? 4 : 9
            if r < 9, best == nil || r < bestRank || (r == bestRank && t.cyr == qCyr && best!.cyr != qCyr) {
                bestRank = r; best = t
            }
        }
        if best == nil && qc.utf16.count >= 2 && c.contains(qc) { return Match(rank: 4, hint: nil) }
        if best == nil && q.count >= 4 && !q.contains(32) {
            outer: for t in it.terms { for w in t.words where Self.fuzzyWord(q, w) { bestRank = 6; best = t; break outer } }
        }
        guard let b = best else { return nil }
        let shown = b.k == it.nameKey || Self.has([32] + it.nameKey, sq) || (sub && Self.has(it.nameKey, q))
        return Match(rank: bestRank, hint: shown ? nil : b.orig)
    }

    // MARK: - нормализация

    private static let layoutRank = [0: 5, 1: 5, 2: 5, 3: 7, 4: 8, 6: 9]
    private static let special: [Unicode.Scalar: String] = ["ß": "ss", "æ": "ae", "œ": "oe", "ø": "o", "ł": "l", "đ": "d",
        "ð": "d", "þ": "th", "ı": "i", "ħ": "h", "ŧ": "t", "ŋ": "n", "ʻ": "", "ʼ": ""]
    private static let cyr: [Unicode.Scalar: String] = ["а": "a", "б": "b", "в": "v", "г": "g", "ґ": "g", "д": "d",
        "ђ": "dj", "е": "e", "є": "e", "ж": "zh", "з": "z", "ѕ": "dz", "и": "i", "і": "i", "ј": "j", "к": "k", "л": "l",
        "љ": "lj", "м": "m", "н": "n", "њ": "nj", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "ћ": "c", "у": "u",
        "ф": "f", "х": "h", "ц": "c", "ч": "ch", "џ": "dz", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "", "э": "e",
        "ю": "yu", "я": "ya"]
    private static let layout: [Unicode.Scalar: Unicode.Scalar] = {
        let lat = Array("qwertyuiop[]asdfghjkl;'zxcvbnm,.`".unicodeScalars)
        let cyr = Array("йцукенгшщзхъфывапролджэячсмитьбюё".unicodeScalars)
        var m: [Unicode.Scalar: Unicode.Scalar] = [:]
        for i in lat.indices { m[lat[i]] = cyr[i]; m[cyr[i]] = lat[i] }
        m["і"] = "s"; m["ї"] = "]"; m["є"] = "'"   // украинская раскладка
        return m
    }()
    private static let sepCats: Set<Unicode.GeneralCategory> = [.connectorPunctuation, .dashPunctuation,
        .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation, .otherPunctuation,
        .spaceSeparator, .lineSeparator, .paragraphSeparator, .control, .modifierSymbol, .mathSymbol, .otherSymbol]
    private static let markCats: Set<Unicode.GeneralCategory> = [.nonspacingMark, .spacingMark, .enclosingMark]

    private static func isCyr(_ s: String) -> Bool { s.utf16.contains { (0x0400...0x04FF).contains($0) } }

    /// Регистр, диакритика, особые буквы, кириллица → латиница; знаки препинания → пробел
    static func fold(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            let cat = u.properties.generalCategory
            if markCats.contains(cat) { continue }
            if let m = special[u] ?? cyr[u] { out.append(contentsOf: m.unicodeScalars) }
            else if sepCats.contains(cat) { out.append(" ") }
            else { out.append(u) }
        }
        return String(out).split(separator: " ").joined(separator: " ")
    }

    /// Сравнимый вид: sh/zh/ch/kh/dj → одна буква («шекель» = «shekel» = «Šekel»)
    static func skel(_ s: String) -> String {
        let f = Array(fold(s).unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < f.count {
            if i + 1 < f.count, (f[i + 1] == "h" && "szck".unicodeScalars.contains(f[i])) || (f[i] == "d" && f[i + 1] == "j") {
                out.append(f[i] == "k" ? "h" : f[i]); i += 2
            } else { out.append(f[i]); i += 1 }
        }
        return String(out)
    }

    static func codeKey(_ s: String) -> String { fold(s).replacingOccurrences(of: " ", with: "").uppercased() }

    static func swapLayout(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.lowercased().unicodeScalars { out.append(layout[u] ?? u) }
        return String(out)
    }

    /// Расстояние Дамерау — Левенштейна (смежная перестановка) не больше 1
    /// b — первые lb знаков слова (без копирования: поиск перебирает десятки тысяч слов)
    static func within1(_ a: [UInt16], _ b: [UInt16], _ lb: Int? = nil) -> Bool {
        let la = a.count, lb = min(lb ?? b.count, b.count)
        if abs(la - lb) > 1 { return false }
        var i = 0
        while i < la && i < lb && a[i] == b[i] { i += 1 }
        if i == la && i == lb { return true }
        func same(_ x: Int, _ y: Int) -> Bool {   // a[x...] == b[y..<lb]
            if la - x != lb - y { return false }
            var x = x, y = y
            while x < la { if a[x] != b[y] { return false }; x += 1; y += 1 }
            return true
        }
        if la == lb {
            if same(i + 1, i + 1) { return true }
            return i + 1 < la && a[i] == b[i + 1] && a[i + 1] == b[i] && same(i + 2, i + 2)
        }
        return la > lb ? same(i + 1, i) : same(i, i + 1)
    }
    private static func fuzzyWord(_ q: U, _ w: U) -> Bool {
        let n = q.count
        if w.count < max(4, n - 1) { return false }
        return within1(q, w, n) || within1(q, w, n + 1) || within1(q, w, n - 1)
    }
    private static func substrOk(_ q: U) -> Bool { q.count >= 3 || q.contains { $0 >= 0x0E00 } }

    /// Подстрока needle в hay (UTF-16)
    private static func has(_ hay: U, _ needle: U) -> Bool {
        let n = needle.count, h = hay.count
        if n == 0 { return true }
        if n > h { return false }
        let first = needle[0]
        var i = 0
        while i <= h - n {
            if hay[i] == first {
                var j = 1
                while j < n && hay[i + j] == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }
}
