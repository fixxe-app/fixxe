import Foundation

/// Курс центробанка: разбор источников по описанию из каталога cb-banks.json и
/// проверка, что курс действует сегодня. Тот же алгоритм, что web/cb.js (эталон)
/// и Android CbRates.kt; общие проверки — tools/cb/cases.json.
enum CbRates {
    struct Bank {
        let o: [String: Any]
        var id: String { o["id"] as! String }
        var country: String { o["country"] as! String }
        var cur: String { o["cur"] as! String }
        var name: String { o["name"] as! String }
        var short: String { o["short"] as! String }
        var variant: String? { o["variant"] as? String }
        var tz: String { o["tz"] as! String }
        var days: String { o["days"] as? String ?? "12345" }
        var pub: String { o["pub"] as? String ?? "00:00" }
        /// month / week / fortnight / quarter — курс на срок; nil — дневной
        var period: String? { o["period"] as? String }
        var src: [[String: Any]] { o["src"] as? [[String: Any]] ?? [] }
    }

    /// rates: код → [значение, за сколько единиц]; inv — чужой валюты за 1 местную (как у ЕЦБ)
    struct CbList: Codable, Equatable {
        var date: String
        var rates: [String: [Double]]
        var inv: Bool
        var src: String = ""
        var current: Bool = false
        var checked: String? = nil
    }

    static func catalog(_ data: Data) -> [Bank] {
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return ((o?["banks"] as? [[String: Any]]) ?? []).map(Bank.init)
    }

    /// Текст ответа: в кодировке источника, с заменой битых байтов (не nil)
    static func decode(_ data: Data, _ enc: String?) -> String {
        let e: String.Encoding
        switch enc?.lowercased() {
        case "windows-1251": e = .windowsCP1251
        case "windows-1257": e = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsBalticRim.rawValue)))
        case "iso-8859-2": e = .isoLatin2
        default: return String(decoding: data, as: UTF8.self)
        }
        return String(data: data, encoding: e) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - маленький разборщик XML, как в web/cb.js

    final class El { let n: String; var a: [String: String] = [:]; var c: [El] = []; var t = ""; init(_ n: String) { self.n = n } }

    private static let xmlRe = try! NSRegularExpression(pattern:
        "<!\\[CDATA\\[([\\s\\S]*?)\\]\\]>|<!--[\\s\\S]*?-->|<\\?[\\s\\S]*?\\?>|<!DOCTYPE[^>]*>|" +
        "<(/?)([\\w:.-]+)((?:\\s+[\\w:.-]+\\s*=\\s*(?:\"[^\"]*\"|'[^']*'))*)\\s*(/?)>|([^<]+)")
    private static let attrRe = try! NSRegularExpression(pattern: "([\\w:.-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')")
    private static let entRe = try! NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#\\d+|\\w+);")
    private static let ents = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"]

    private static func grp(_ m: NSTextCheckingResult, _ i: Int, _ s: NSString) -> String? {
        let r = m.range(at: i); return r.location == NSNotFound ? nil : s.substring(with: r)
    }
    private static func unent(_ s: String) -> String {
        let ns = s as NSString
        var out = "", last = 0
        for m in entRe.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let e = ns.substring(with: m.range(at: 1))
            if e.hasPrefix("#x") || e.hasPrefix("#X"), let v = UInt32(e.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { out += String(u) }
            else if e.hasPrefix("#"), let v = UInt32(e.dropFirst()), let u = Unicode.Scalar(v) { out += String(u) }
            else { out += ents[e] ?? ns.substring(with: m.range) }
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
    private static func local(_ n: String) -> String { n.firstIndex(of: ":").map { String(n[n.index(after: $0)...]) } ?? n }

    static func parseXml(_ s: String) -> El {
        let doc = El("#doc")
        var stack = [doc]
        let ns = s as NSString
        for m in xmlRe.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let top = stack.last!
            if let cd = grp(m, 1, ns) { top.t += cd }
            else if let txt = grp(m, 6, ns) { top.t += unent(txt) }
            else if let name = grp(m, 3, ns) {
                if grp(m, 2, ns) == "/" { if stack.count > 1 { stack.removeLast() }; continue }
                let el = El(local(name))
                let attrs = grp(m, 4, ns) ?? ""
                let an = attrs as NSString
                for a in attrRe.matches(in: attrs, range: NSRange(location: 0, length: an.length)) {
                    el.a[local(an.substring(with: a.range(at: 1)))] = unent(grp(a, 2, an) ?? grp(a, 3, an) ?? "")
                }
                top.c.append(el)
                if grp(m, 5, ns) != "/" { stack.append(el) }
            }
        }
        return doc
    }
    private static func walk(_ el: El, _ out: inout [El]) { for c in el.c { out.append(c); walk(c, &out) } }
    private static func all(_ el: El) -> [El] { var o: [El] = []; walk(el, &o); return o }
    private static func xmlField(_ el: El, _ f: String) -> String? {
        if f == "." { return el.t.trimmingCharacters(in: .whitespacesAndNewlines) }
        if f.hasPrefix("@") { return el.a[String(f.dropFirst())] }
        return el.c.first { $0.n == f }?.t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func xmlFind(_ doc: El, _ f: String) -> String? {
        for el in all(doc) {
            if f.hasPrefix("@") { if let v = el.a[String(f.dropFirst())] { return v } }
            else if el.n == f { return el.t.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return nil
    }

    // MARK: - JSON: путь "a.b", "*" — значения объекта, число — элемент массива

    private static func jsonPath(_ o: Any?, _ p: String?) -> Any? {
        guard let p = p, !p.isEmpty else { return o }
        var cur = o
        for k in p.split(separator: ".").map(String.init) {
            if let d = cur as? [String: Any] { cur = k == "*" ? Array(d.values) : d[k] }
            else if let a = cur as? [Any], let i = Int(k) { cur = i < a.count ? a[i] : nil }
            else { return nil }
        }
        return cur
    }
    private static func str(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber, !(v is Bool) { return n.stringValue }
        return nil
    }

    // MARK: - даты

    private static func p2(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

    static func parseDate(_ s0: String?, _ fmt: String?) -> String? {
        guard let s = s0?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if fmt == nil || fmt == "iso" {
            let r = try! NSRegularExpression(pattern: "^(\\d{4})-(\\d{2})-(\\d{2})")
            guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
            let ns = s as NSString
            return "\(ns.substring(with: m.range(at: 1)))-\(ns.substring(with: m.range(at: 2)))-\(ns.substring(with: m.range(at: 3)))"
        }
        var order: [String] = [], re = "^"
        var rest = Substring(fmt!)
        while !rest.isEmpty {
            if let tok = ["yyyy", "MM", "dd"].first(where: { rest.hasPrefix($0) }) {
                order.append(tok); re += tok == "yyyy" ? "(\\d{4})" : "(\\d{1,2})"; rest = rest.dropFirst(tok.count)
            } else { re += NSRegularExpression.escapedPattern(for: String(rest.first!)); rest = rest.dropFirst() }
        }
        let ns = s as NSString
        guard let m = try! NSRegularExpression(pattern: re).firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var v: [String: Int] = [:]
        for (i, t) in order.enumerated() { v[t] = Int(ns.substring(with: m.range(at: i + 1))) }
        guard let y = v["yyyy"], let mo = v["MM"], let d = v["dd"] else { return nil }
        return "\(y)-\(p2(mo))-\(p2(d))"
    }
    static func fmtDate(_ iso: String, _ fmt: String) -> String {
        let p = iso.split(separator: "-").map(String.init)
        return fmt.replacingOccurrences(of: "yyyy", with: p[0]).replacingOccurrences(of: "MM", with: p[1]).replacingOccurrences(of: "dd", with: p[2])
    }

    struct Zoned { let date: String; let min: Int }
    static func zoned(_ now: Date, _ tz: String) -> Zoned {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: tz) ?? TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        return Zoned(date: "\(c.year!)-\(p2(c.month!))-\(p2(c.day!))", min: c.hour! * 60 + c.minute!)
    }
    private static var utcCal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    private static func utc(_ iso: String) -> Date {
        let p = iso.split(separator: "-").compactMap { Int($0) }
        return utcCal.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12))!
    }
    static func dow(_ iso: String) -> Int { let d = utcCal.component(.weekday, from: utc(iso)); return d == 1 ? 7 : d - 1 }
    static func addDays(_ iso: String, _ n: Int) -> String {
        let c = utcCal.dateComponents([.year, .month, .day], from: utcCal.date(byAdding: .day, value: n, to: utc(iso))!)
        return "\(c.year!)-\(p2(c.month!))-\(p2(c.day!))"
    }
    private static func hm(_ s: String) -> Int { let p = s.split(separator: ":").compactMap { Int($0) }; return p[0] * 60 + p[1] }

    /// Самая ранняя дата листа, которую ещё можно считать действующей сегодня (праздники — на сервере)
    static func expectedMin(_ bank: Bank, _ now: Date) -> String {
        let z = zoned(now, bank.tz)
        var d = z.date
        if z.min < hm(bank.pub) { d = addDays(d, -1) }
        var i = 0
        while i < 7 && !bank.days.contains(String(dow(d))) { d = addDays(d, -1); i += 1 }
        return d
    }
    /// Последний день действия у курсов на срок (см. web/cb.js validTo); у дневных — nil
    static func validTo(_ bank: Bank, _ date: String) -> String? {
        let p = date.split(separator: "-").compactMap { Int($0) }
        let y = p[0], m = p[1]
        func endOfMonth(_ yy: Int, _ mm: Int) -> String {
            let d = utcCal.range(of: .day, in: .month, for: utcCal.date(from: DateComponents(year: yy, month: mm, day: 1, hour: 12))!)!.count
            return "\(yy)-\(p2(mm))-\(p2(d))"
        }
        switch bank.period {
        case "month": return endOfMonth(y, m)
        case "week": return addDays(date, 6)
        case "fortnight": return addDays(date, 16)
        case "quarter":
            let qEnd = ((m + 2) / 3) * 3
            let isQEnd = m == qEnd && date == endOfMonth(y, qEnd)
            let em = isQEnd ? qEnd + 3 : qEnd
            return em > 12 ? endOfMonth(y + 1, em - 12) : endOfMonth(y, em)
        default: return nil
        }
    }

    static func isCurrent(_ bank: Bank, _ list: CbList, _ now: Date) -> Bool {
        let today = zoned(now, bank.tz).date
        if let to = validTo(bank, list.date) { return list.date <= today && today <= to }
        return list.date <= today && list.date >= expectedMin(bank, now)
    }

    // MARK: - разбор ответа

    static func num(_ s0: String?) -> Double {
        guard var s = s0 else { return .nan }
        s = s.replacingOccurrences(of: "\u{00a0}", with: "").components(separatedBy: .whitespacesAndNewlines).joined()
        if s.contains(",") && !s.contains(".") { s = s.replacingOccurrences(of: ",", with: ".") }
        else { s = s.replacingOccurrences(of: ",", with: "") }
        return Double(s) ?? .nan
    }
    private static func readValue(_ get: (String) -> String?, _ f: String) -> Double {
        if f.hasPrefix("avg:") {
            let xs = f.dropFirst(4).split(separator: ",").map { num(get(String($0))) }
            if xs.contains(where: { $0.isNaN }) { return .nan }
            return Double(String(format: "%.10f", xs.reduce(0, +) / Double(xs.count))) ?? .nan
        }
        return num(get(f))
    }
    private static func unitOf(_ get: (String) -> String?, _ f: [String: Any]) -> Double {
        guard let unit = f["unit"] as? String else { return (f["unitConst"] as? NSNumber)?.doubleValue ?? 1 }
        guard let u = get(unit), !u.isEmpty else { return 1 }
        // «1 USD», «100 JPY» → число в начале
        let re = try! NSRegularExpression(pattern: "^\\s*([\\d.,\\s\u{00a0}]*\\d)"), ns = u as NSString
        guard let m = re.firstMatch(in: u, range: NSRange(location: 0, length: ns.length)) else { return .nan }
        return num(ns.substring(with: m.range(at: 1)))
    }

    struct Bad: Error { let what: String }

    static func extract(_ spec: [String: Any], _ text: String) throws -> CbList {
        var rows: [(code: String?, v: Double, u: Double, d: String?)] = []
        var listDate: String?
        let f: [String: Any]
        if let x = spec["xml"] as? [String: Any] {
            f = x
            var doc = parseXml(text)
            if let inner = x["inner"] as? String { doc = parseXml(xmlFind(doc, inner) ?? "") }
            let fmt = x["dateFmt"] as? String
            let rowName = x["row"] as! String
            for el in all(doc) where el.n == rowName {
                let get = { (k: String) in xmlField(el, k) }
                rows.append((get(x["code"] as! String), readValue(get, x["value"] as! String), unitOf(get, x),
                             (x["rowDate"] as? String).flatMap { parseDate(get($0), fmt) }))
            }
            if let d = x["date"] as? String { listDate = parseDate(xmlFind(doc, d), fmt) }
        } else if let j = spec["json"] as? [String: Any] {
            f = j
            let data = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
            let fmt = j["dateFmt"] as? String
            var list = jsonPath(data, j["rows"] as? String)
            // codeConst: источник отдаёт курс одной валюты одним объектом (dólar blue), код — из каталога
            let one = j["codeConst"] as? String
            if let d = list as? [String: Any] { list = one != nil ? [d] : Array(d.values) }
            for r in (list as? [Any]) ?? [] {
                let get = { (k: String) in str(jsonPath(r, k)) }
                rows.append((one ?? get((j["code"] as? String) ?? ""), readValue(get, j["value"] as! String), unitOf(get, j),
                             (j["rowDate"] as? String).flatMap { parseDate(get($0), fmt) }))
            }
            if let d = j["date"] as? String { listDate = parseDate(str(jsonPath(data, d)), fmt) }
        } else { throw Bad(what: "unknown spec") }

        // код и значение проверяются до выбора даты: служебная строка не выбирает «самый свежий лист»
        let cre = (f["codeRe"] as? String).map { try! NSRegularExpression(pattern: $0) }
        var good: [(String, Double, Double, String?)] = []
        for r in rows {
            var code = r.code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let cre = cre {
                let ns = code as NSString
                code = cre.firstMatch(in: code, range: NSRange(location: 0, length: ns.length)).flatMap { grp($0, 1, ns) } ?? ""
            }
            code = code.uppercased()
            if isCode(code), r.v > 0, r.u > 0, r.v.isFinite, r.u.isFinite { good.append((code, r.v, r.u, r.d)) }
        }
        // у строк своя дата: берём только самый свежий лист
        let top = good.compactMap { $0.3 }.max()
        if top != nil && listDate == nil { listDate = top }
        var rates: [String: [Double]] = [:]
        for g in good where top == nil || g.3 == nil || g.3 == top { rates[g.0] = [g.1, g.2] }
        guard let date = listDate else { throw Bad(what: "no date") }
        if rates.isEmpty { throw Bad(what: "no rates") }
        return CbList(date: date, rates: rates, inv: (spec["inv"] as? Bool) == true)
    }

    /// Сколько местной валюты за 1 единицу code
    static func localPerOne(_ list: CbList, _ cur: String, _ code: String) -> Double? {
        if code == cur { return 1 }
        // лист мог прийти из кэша прошлой версии, где строки не проверялись: [1.2] не должна ронять
        guard let r = list.rates[code], r.count == 2, r.allSatisfy({ $0 > 0 && $0.isFinite }) else { return nil }
        return list.inv ? 1 / (r[0] / r[1]) : r[0] / r[1]
    }

    /// Три латинские заглавные: «USD», не «usd» и не «US»
    static func isCode(_ c: String) -> Bool { c.utf8.count == 3 && c.utf8.allSatisfy { (65...90).contains($0) } }

    static func fillUrl(_ tpl: String, _ bank: Bank, _ now: Date, _ found: String? = nil) -> String {
        let today = zoned(now, bank.tz).date
        let re = try! NSRegularExpression(pattern: "\\{d:([^}]+)\\}")
        let ns = tpl as NSString
        var out = "", last = 0
        for m in re.matches(in: tpl, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + fmtDate(today, ns.substring(with: m.range(at: 1)))
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out.replacingOccurrences(of: "{1}", with: found ?? "")
    }

    static func clientSources(_ bank: Bank, _ where_: String = "app") -> [[String: Any]] {
        Array(bank.src.filter { ($0[where_] as? Bool) == true }.prefix(2))
    }

    /// Ответ нашего сервера (rates.fixxe.app/cb/<id>.json — private backend, only the official FIXXE apps may use it)
    static func fromServer(_ text: String) throws -> CbList {
        guard let o = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw Bad(what: "server") }
        return try sane(o)
    }

    /// Лист с сервера принимаем только целым по форме (как sane в web/cb.js): строки
    /// «код → [значение, единиц]» из двух конечных положительных чисел. Кривые строки
    /// отбрасываем — лист кэшируется, и одна такая роняла бы каждый запуск; пустой — ошибка.
    static func sane(_ o: [String: Any]) throws -> CbList {
        var rates: [String: [Double]] = [:]
        for (c, r) in (o["rates"] as? [String: Any]) ?? [:] {
            guard isCode(c), let a = r as? [Any], a.count == 2 else { continue }
            let xs = a.compactMap { v -> Double? in
                // true из JSON тоже NSNumber — это не число
                guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                let d = n.doubleValue
                return d.isFinite && d > 0 ? d : nil
            }
            if xs.count == 2 { rates[c] = xs }
        }
        guard !rates.isEmpty, let date = o["date"] as? String,
              date.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { throw Bad(what: "bad list") }
        return CbList(date: date, rates: rates, inv: (o["inv"] as? Bool) == true, src: "server", current: false, checked: o["checked"] as? String)
    }

    /// Действующий курс банка: два источника с клиента, потом наш сервер.
    static func load(_ bank: Bank, fetch: (String, [String: Any]) async throws -> String,
                     server: (String) async throws -> String, now: Date = Date()) async throws -> CbList {
        var stale: CbList?
        for s in clientSources(bank) {
            do {
                var found: String?
                if let pre = s["pre"] as? [String: Any] {
                    let page = try await fetch(fillUrl(pre["url"] as! String, bank, now), s)
                    let re = try NSRegularExpression(pattern: pre["re"] as! String), ns = page as NSString
                    guard let m = re.firstMatch(in: page, range: NSRange(location: 0, length: ns.length)) else { throw Bad(what: "pre") }
                    found = grp(m, 1, ns)
                }
                var list = try extract(s, try await fetch(fillUrl(s["url"] as! String, bank, now, found), s))
                list.src = s["id"] as! String
                if isCurrent(bank, list, now) { list.current = true; return list }
                if stale == nil || list.date > stale!.date { stale = list }
            } catch { /* следующий источник */ }
        }
        do {
            var list = try fromServer(try await server(bank.id))
            // сервер видит несколько источников: недавно проверил и новее нет нигде (праздник) — лист действует
            let fresh = list.checked.flatMap { ISO8601DateFormatter.cb.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
                .map { now.timeIntervalSince($0) < 3 * 3600 } ?? false
            if isCurrent(bank, list, now) || (fresh && list.date <= zoned(now, bank.tz).date) { list.current = true; return list }
            if stale == nil || list.date > stale!.date { stale = list }
        } catch { /* без сервера */ }
        guard var s = stale else { throw Bad(what: "no rates") }
        s.current = false
        return s
    }
}

extension ISO8601DateFormatter {
    /// «2026-12-08T14:21:09.927Z» — с долями секунды, как пишет сервер
    static let cb: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
}
