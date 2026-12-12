package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import java.util.Calendar
import java.util.Date
import java.util.TimeZone

/**
 * Курс центробанка: разбор источников по описанию из каталога cb-banks.json и
 * проверка, что курс действует сегодня. Тот же алгоритм, что web/cb.js (эталон)
 * и iOS CbRates.swift; общие проверки — tools/cb/cases.json.
 */
object CbRates {

    class Bank(val o: JsonObject) {
        val id: String = o["id"].asString
        val country: String = o["country"].asString
        val cur: String = o["cur"].asString
        val name: String = o["name"].asString
        val short: String = o["short"].asString
        val variant: String? = o["variant"]?.asString
        val tz: String = o["tz"].asString
        val days: String = o["days"]?.asString ?: "12345"
        /** month / week / fortnight / quarter — курс на срок; null — дневной */
        val period: String? = o["period"]?.asString
        val pub: String = o["pub"]?.asString ?: "00:00"
        val src: List<JsonObject> = o.getAsJsonArray("src")?.map { it.asJsonObject } ?: emptyList()
    }

    /** rates: код → [значение, за сколько единиц]; inv — чужой валюты за 1 местную (как у ЕЦБ) */
    data class CbList(
        val date: String,
        val rates: Map<String, DoubleArray>,
        val inv: Boolean,
        val src: String = "",
        val current: Boolean = false,
        val checked: String? = null,
    )

    fun catalog(json: String): List<Bank> =
        Gson().fromJson(json, JsonObject::class.java).getAsJsonArray("banks").map { Bank(it.asJsonObject) }

    // ---- маленький разборщик XML, как в web/cb.js ----
    class El(val n: String) { val a = HashMap<String, String>(); val c = ArrayList<El>(); val t = StringBuilder() }

    private val XML_RE = Regex("<!\\[CDATA\\[([\\s\\S]*?)\\]\\]>|<!--[\\s\\S]*?-->|<\\?[\\s\\S]*?\\?>|<!DOCTYPE[^>]*>|" +
        "<(/?)([\\w:.-]+)((?:\\s+[\\w:.-]+\\s*=\\s*(?:\"[^\"]*\"|'[^']*'))*)\\s*(/?)>|([^<]+)")
    private val ATTR_RE = Regex("([\\w:.-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')")
    private val ENT_RE = Regex("&(#x[0-9a-fA-F]+|#\\d+|\\w+);")
    private val ENT = mapOf("amp" to "&", "lt" to "<", "gt" to ">", "quot" to "\"", "apos" to "'")
    private fun unent(s: String) = ENT_RE.replace(s) { m ->
        val e = m.groupValues[1]
        when {
            e.startsWith("#x") || e.startsWith("#X") -> String(Character.toChars(e.substring(2).toInt(16)))
            e.startsWith("#") -> String(Character.toChars(e.substring(1).toInt()))
            else -> ENT[e] ?: m.value
        }
    }
    private fun local(n: String) = n.substring(n.indexOf(':') + 1)

    fun parseXml(s: String): El {
        val doc = El("#doc")
        val stack = ArrayList<El>().apply { add(doc) }
        for (m in XML_RE.findAll(s)) {
            val top = stack.last()
            val g = m.groups
            when {
                g[1] != null -> top.t.append(g[1]!!.value)
                g[6] != null -> top.t.append(unent(g[6]!!.value))
                g[3] != null -> {
                    if (g[2]!!.value.isNotEmpty()) { if (stack.size > 1) stack.removeAt(stack.size - 1); continue }
                    val el = El(local(g[3]!!.value))
                    for (a in ATTR_RE.findAll(g[4]?.value ?: "")) {
                        el.a[local(a.groupValues[1])] = unent(a.groups[2]?.value ?: a.groups[3]?.value ?: "")
                    }
                    top.c.add(el)
                    if (g[5]!!.value.isEmpty()) stack.add(el)
                }
            }
        }
        return doc
    }
    private fun walk(el: El, out: MutableList<El> = ArrayList()): List<El> {
        for (c in el.c) { out.add(c); walk(c, out) }
        return out
    }
    private fun xmlField(el: El, f: String): String? = when {
        f == "." -> el.t.toString().trim()
        f.startsWith("@") -> el.a[f.substring(1)]
        else -> el.c.firstOrNull { it.n == f }?.t?.toString()?.trim()
    }
    private fun xmlFind(doc: El, f: String): String? {
        for (el in walk(doc)) {
            if (f.startsWith("@")) { el.a[f.substring(1)]?.let { return it } }
            else if (el.n == f) return el.t.toString().trim()
        }
        return null
    }

    // ---- JSON: путь "a.b", "*" — значения объекта, число — элемент массива ----
    private fun jsonPath(o: JsonElement?, p: String?): JsonElement? {
        if (p.isNullOrEmpty()) return o
        var cur = o
        for (k in p.split('.')) {
            cur = when {
                cur == null || cur.isJsonNull -> return null
                k == "*" && cur.isJsonObject -> JsonArray().also { a -> cur!!.asJsonObject.entrySet().forEach { a.add(it.value) } }
                cur.isJsonArray -> k.toIntOrNull()?.let { i -> cur!!.asJsonArray.takeIf { i < it.size() }?.get(i) }
                cur.isJsonObject -> cur.asJsonObject[k]
                else -> return null
            }
        }
        return cur
    }
    private fun str(e: JsonElement?): String? = when {
        e == null || e.isJsonNull -> null
        e.isJsonPrimitive -> e.asJsonPrimitive.let { if (it.isNumber) it.asNumber.toString() else it.asString }
        else -> null
    }

    // ---- даты ----
    private fun p2(n: Int) = n.toString().padStart(2, '0')

    fun parseDate(s0: String?, fmt: String?): String? {
        val s = s0?.trim() ?: return null
        if (fmt == null || fmt == "iso") {
            val m = Regex("^(\\d{4})-(\\d{2})-(\\d{2})").find(s) ?: return null
            return "${m.groupValues[1]}-${m.groupValues[2]}-${m.groupValues[3]}"
        }
        val order = ArrayList<String>()
        val re = StringBuilder("^")
        var i = 0
        while (i < fmt.length) {
            val tok = listOf("yyyy", "MM", "dd").firstOrNull { fmt.startsWith(it, i) }
            if (tok != null) { order.add(tok); re.append(if (tok == "yyyy") "(\\d{4})" else "(\\d{1,2})"); i += tok.length }
            else { re.append(Regex.escape(fmt[i].toString())); i++ }
        }
        val m = Regex(re.toString()).find(s) ?: return null
        val v = HashMap<String, Int>()
        order.forEachIndexed { k, t -> v[t] = m.groupValues[k + 1].toInt() }
        return "${v["yyyy"]}-${p2(v["MM"]!!)}-${p2(v["dd"]!!)}"
    }
    fun fmtDate(iso: String, fmt: String): String {
        val (y, mo, d) = iso.split('-')
        return fmt.replace("yyyy", y).replace("MM", mo).replace("dd", d)
    }

    /** Дата и минуты от полуночи в поясе банка */
    data class Zoned(val date: String, val min: Int)
    fun zoned(now: Date, tz: String): Zoned {
        val c = Calendar.getInstance(TimeZone.getTimeZone(tz)).apply { time = now }
        return Zoned("${c[Calendar.YEAR]}-${p2(c[Calendar.MONTH] + 1)}-${p2(c[Calendar.DAY_OF_MONTH])}",
            c[Calendar.HOUR_OF_DAY] * 60 + c[Calendar.MINUTE])
    }
    private fun utc(iso: String) = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
        clear(); val (y, m, d) = iso.split('-').map { it.toInt() }; set(y, m - 1, d, 12, 0)
    }
    fun dow(iso: String): Int { val d = utc(iso)[Calendar.DAY_OF_WEEK]; return if (d == Calendar.SUNDAY) 7 else d - 1 }
    fun addDays(iso: String, n: Int): String {
        val c = utc(iso).apply { add(Calendar.DAY_OF_MONTH, n) }
        return "${c[Calendar.YEAR]}-${p2(c[Calendar.MONTH] + 1)}-${p2(c[Calendar.DAY_OF_MONTH])}"
    }
    private fun hm(s: String) = s.split(':').let { it[0].toInt() * 60 + it[1].toInt() }

    /** Самая ранняя дата листа, которую ещё можно считать действующей сегодня (праздники — на сервере). */
    fun expectedMin(bank: Bank, now: Date): String {
        val z = zoned(now, bank.tz)
        var d = z.date
        if (z.min < hm(bank.pub)) d = addDays(d, -1)
        var i = 0
        while (i < 7 && !bank.days.contains(dow(d).toString())) { d = addDays(d, -1); i++ }
        return d
    }
    /** Последний день действия у курсов на срок (см. web/cb.js validTo); у дневных — null */
    fun validTo(bank: Bank, date: String): String? {
        val (y, m) = date.split('-').map { it.toInt() }
        fun endOfMonth(yy: Int, mm: Int): String {
            val c = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply { clear(); set(yy, mm - 1, 1, 12, 0) }
            return "$yy-${p2(mm)}-${p2(c.getActualMaximum(Calendar.DAY_OF_MONTH))}"
        }
        return when (bank.period) {
            "month" -> endOfMonth(y, m)
            "week" -> addDays(date, 6)
            "fortnight" -> addDays(date, 16)
            "quarter" -> {
                val qEnd = ((m + 2) / 3) * 3
                val isQEnd = m == qEnd && date == endOfMonth(y, qEnd)
                val em = if (isQEnd) qEnd + 3 else qEnd
                if (em > 12) endOfMonth(y + 1, em - 12) else endOfMonth(y, em)
            }
            else -> null
        }
    }

    fun isCurrent(bank: Bank, list: CbList, now: Date): Boolean {
        val today = zoned(now, bank.tz).date
        validTo(bank, list.date)?.let { return list.date <= today && today <= it }
        return list.date <= today && list.date >= expectedMin(bank, now)
    }

    // ---- разбор ответа ----
    fun num(s: String?): Double {
        if (s == null) return Double.NaN
        var t = s.replace(Regex("[\\s\u00a0]"), "")
        t = if (t.contains(',') && !t.contains('.')) t.replace(',', '.') else t.replace(",", "")
        return t.toDoubleOrNull() ?: Double.NaN
    }
    private fun readValue(get: (String) -> String?, f: String): Double {
        if (f.startsWith("avg:")) {
            val xs = f.substring(4).split(',').map { num(get(it)) }
            if (xs.any { it.isNaN() }) return Double.NaN
            return String.format(java.util.Locale.ROOT, "%.10f", xs.sum() / xs.size).toDouble()
        }
        return num(get(f))
    }
    private fun unitOf(get: (String) -> String?, f: JsonObject): Double {
        val unit = f["unit"]?.asString ?: return f["unitConst"]?.asDouble ?: 1.0
        val u = get(unit)
        if (u.isNullOrEmpty()) return 1.0
        val m = Regex("^\\s*([\\d.,\\s\u00a0]*\\d)").find(u) ?: return Double.NaN   // «1 USD», «100 JPY»
        return num(m.groupValues[1])
    }

    private class Row(val code: String?, val v: Double, val u: Double, val d: String?)

    fun extract(spec: JsonObject, text: String): CbList {
        val rows = ArrayList<Row>()
        var listDate: String? = null
        val f: JsonObject
        if (spec.has("xml")) {
            f = spec.getAsJsonObject("xml")
            var doc = parseXml(text)
            f["inner"]?.asString?.let { doc = parseXml(xmlFind(doc, it) ?: "") }
            val fmt = f["dateFmt"]?.asString
            for (el in walk(doc)) if (el.n == f["row"].asString) {
                val get = { k: String -> xmlField(el, k) }
                rows.add(Row(get(f["code"].asString), readValue(get, f["value"].asString), unitOf(get, f),
                    f["rowDate"]?.asString?.let { parseDate(get(it), fmt) }))
            }
            f["date"]?.asString?.let { listDate = parseDate(xmlFind(doc, it), fmt) }
        } else if (spec.has("json")) {
            f = spec.getAsJsonObject("json")
            val data = Gson().fromJson(text, JsonElement::class.java)
            val fmt = f["dateFmt"]?.asString
            var list = jsonPath(data, f["rows"]?.asString)
            // codeConst: источник отдаёт курс одной валюты одним объектом (dólar blue), код — из каталога
            val one = f["codeConst"]?.asString
            if (list != null && list.isJsonObject) list = JsonArray().also { a ->
                if (one != null) a.add(list) else list!!.asJsonObject.entrySet().forEach { a.add(it.value) } }
            for (r in (list as? JsonArray) ?: JsonArray()) {
                val get = { k: String -> str(jsonPath(r, k)) }
                rows.add(Row(one ?: get(f["code"].asString), readValue(get, f["value"].asString), unitOf(get, f),
                    f["rowDate"]?.asString?.let { parseDate(get(it), fmt) }))
            }
            f["date"]?.asString?.let { listDate = parseDate(str(jsonPath(data, it)), fmt) }
        } else error("unknown spec")

        // код и значение проверяются до выбора даты: служебная строка не выбирает «самый свежий лист»
        val cre = f["codeRe"]?.asString?.let { Regex(it) }
        val good = ArrayList<Pair<String, Row>>()
        for (r in rows) {
            var code = r.code?.trim() ?: ""
            if (cre != null) code = cre.find(code)?.groupValues?.getOrNull(1) ?: ""
            code = code.uppercase()
            if (Regex("^[A-Z]{3}$").matches(code) && r.v > 0 && r.u > 0 && r.v.isFinite() && r.u.isFinite()) good.add(code to r)
        }
        // у строк своя дата: берём только самый свежий лист
        val top = good.mapNotNull { it.second.d }.maxOrNull()
        if (top != null && listDate == null) listDate = top
        val rates = LinkedHashMap<String, DoubleArray>()
        for ((code, r) in good) if (top == null || r.d == null || r.d == top) rates[code] = doubleArrayOf(r.v, r.u)
        val date = listDate ?: error("no date")
        check(rates.isNotEmpty()) { "no rates" }
        return CbList(date, rates, spec["inv"]?.asBoolean == true)
    }

    /** Сколько местной валюты за 1 единицу code */
    fun localPerOne(list: CbList, cur: String, code: String): Double? {
        if (code == cur) return 1.0
        val r = list.rates[code] ?: return null
        return if (list.inv) 1 / (r[0] / r[1]) else r[0] / r[1]
    }

    fun fillUrl(tpl: String, bank: Bank, now: Date, found: String? = null): String {
        val today = zoned(now, bank.tz).date
        return Regex("\\{d:([^}]+)\\}").replace(tpl) { fmtDate(today, it.groupValues[1]) }.replace("{1}", found ?: "")
    }

    fun clientSources(bank: Bank, where: String = "app") = bank.src.filter { it[where]?.asBoolean == true }.take(2)

    /** Ответ нашего сервера (rates.fixxe.app/cb/<id>.json — private backend, only the official FIXXE apps may use it) */
    fun fromServer(text: String): CbList = sane(Gson().fromJson(text, JsonObject::class.java))

    /**
     * Лист с сервера принимаем только целым по форме: строки «код → [значение, единиц]»
     * из двух конечных положительных чисел; кривые строки отбрасываем, пустой лист — ошибка.
     */
    fun sane(o: JsonObject?): CbList {
        val rates = LinkedHashMap<String, DoubleArray>()
        val src = o?.get("rates")?.takeIf { it.isJsonObject }?.asJsonObject
        for ((k, v) in src?.entrySet() ?: emptySet()) {
            val a = v?.takeIf { it.isJsonArray }?.asJsonArray ?: continue
            if (!Regex("^[A-Z]{3}$").matches(k) || a.size() != 2) continue
            // только настоящие числа: строку "1.5" Gson сам превратил бы в число
            val xs = a.map { e -> if (e.isJsonPrimitive && e.asJsonPrimitive.isNumber) e.asDouble else Double.NaN }
            if (xs.all { it.isFinite() && it > 0 }) rates[k] = xs.toDoubleArray()
        }
        val date = o?.get("date")?.takeIf { it.isJsonPrimitive && it.asJsonPrimitive.isString }?.asString ?: ""
        check(rates.isNotEmpty() && Regex("^\\d{4}-\\d\\d-\\d\\d$").matches(date)) { "bad list" }
        return CbList(date, rates, o?.get("inv")?.takeIf { it.isJsonPrimitive }?.asBoolean == true, "server", false,
            o?.get("checked")?.takeIf { it.isJsonPrimitive }?.asString)
    }

    private fun isoMillis(s: String): Long? = try {
        java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", java.util.Locale.ROOT)
            .apply { timeZone = TimeZone.getTimeZone("UTC") }.parse(s.take(19))?.time
    } catch (_: Exception) { null }

    /**
     * Действующий курс банка: два источника с клиента, потом наш сервер.
     * fetch(url, источник) → текст ответа; server(id) → текст файла сервера.
     */
    fun load(bank: Bank, fetch: (String, JsonObject) -> String, server: (String) -> String, now: Date = Date()): CbList {
        var stale: CbList? = null
        for (s in clientSources(bank)) {
            try {
                var found: String? = null
                s.getAsJsonObject("pre")?.let { pre ->
                    found = Regex(pre["re"].asString).find(fetch(fillUrl(pre["url"].asString, bank, now), s))
                        ?.groupValues?.getOrNull(1) ?: error("pre: not found")
                }
                val list = extract(s, fetch(fillUrl(s["url"].asString, bank, now, found), s)).copy(src = s["id"].asString)
                if (isCurrent(bank, list, now)) return list.copy(current = true)
                if (stale == null || list.date > stale.date) stale = list
            } catch (_: Exception) { /* следующий источник */ }
        }
        try {
            val list = fromServer(server(bank.id))
            // сервер видит несколько источников: недавно проверил и новее нет нигде (праздник) — лист действует
            val fresh = list.checked?.let { isoMillis(it) }?.let { now.time - it < 3 * 3600_000L } == true
            if (isCurrent(bank, list, now) || (fresh && list.date <= zoned(now, bank.tz).date)) return list.copy(current = true)
            if (stale == null || list.date > stale.date) stale = list
        } catch (_: Exception) { /* без сервера */ }
        return stale?.copy(current = false) ?: error("no rates")
    }

}
