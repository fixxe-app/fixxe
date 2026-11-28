package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonObject
import java.text.Normalizer

/**
 * Поиск валют в окне «Добавить валюту». Тот же алгоритм, что web/search.js
 * (эталон) и iOS CurrencySearch.swift; общие проверки — tools/search/cases.json.
 * Словарь assets/search-data.json собирает tools/gen-search.mjs.
 */
class CurrencySearch(json: String) {
    data class Hit(val code: String, val hint: String? = null)

    private class Term(val orig: String, val k: String, val cyr: Boolean) {
        val sp = " $k"
        val words = k.split(' ')
    }
    private class Country(val a2: String, val a3: String, val name: String)
    private class Item(val code: String, val name: String, val terms: List<Term>, val countries: List<Country>) {
        val nameKey = skel(name)
    }
    private class Match(val rank: Int, val hint: String? = null)

    private val items = HashMap<String, Item>()
    private val pop = HashMap<String, Int>()

    init {
        val root = Gson().fromJson(json, JsonObject::class.java)
        root.getAsJsonArray("popular")?.forEachIndexed { i, c -> pop[c.asString] = i }
        for ((code, v) in root.getAsJsonObject("c").entrySet()) {
            val e = v.asJsonObject
            val terms = e.getAsJsonArray("t").map { val o = it.asString; Term(o, skel(o), isCyr(o)) }
            val countries = e.getAsJsonArray("k")?.map { val a = it.asJsonArray; Country(a[0].asString, a[1].asString, a[2].asString) }
            items[code] = Item(code, e.get("n")?.asString ?: "", terms, countries ?: emptyList())
        }
    }

    /** Английское название из словаря (у криптовалют и редких валют его нет в приложении). */
    fun name(code: String): String = items[code]?.name ?: ""

    /** Найденные коды по порядку; hint — почему нашлась (страна, другой язык, символ). */
    fun search(query: String, codes: List<String>): List<Hit> {
        val raw = query.trim()
        if (raw.isEmpty()) return codes.map { Hit(it) }
        fun run(s: String): List<Match?> {
            val q = skel(s); val qc = codeKey(s); val qCyr = isCyr(s)
            return codes.map { matchOne(items[it] ?: Item(it, "", emptyList(), emptyList()), q, qc, qCyr) }
        }
        val found = run(raw).toMutableList()
        // Неверная раскладка (ЙЦУКЕН ↔ QWERTY) — только если сам запрос ничего толком не нашёл
        if (found.none { it != null && it.rank <= 3 }) {
            val alt = swapLayout(raw)
            if (alt != raw.lowercase()) run(alt).forEachIndexed { i, m ->
                if (m == null) return@forEachIndexed
                val r = LAYOUT_RANK.getValue(m.rank)
                val cur = found[i]
                if (cur == null || r < cur.rank) found[i] = Match(r, m.hint)
            }
        }
        return codes.indices.filter { found[it] != null }
            .sortedWith(compareBy<Int>({ found[it]!!.rank }, { pop[codes[it]] ?: 1_000_000 }, { codes[it] }))
            .map { Hit(codes[it], found[it]!!.hint) }
    }

    // 0 — код целиком, 1 — начало кода или код страны, 2 — название целиком,
    // 3 — начало слова, 4 — подстрока, 6 — одна опечатка
    private fun matchOne(it: Item, q: String, qc: String, qCyr: Boolean): Match? {
        val c = it.code
        if (qc.isNotEmpty()) {
            if (c == qc) return Match(0)
            if (c.startsWith(qc)) return Match(1)
            for (k in it.countries) if (k.a2 == qc || k.a3 == qc) return Match(1, k.name)
        }
        if (q.isEmpty()) return null
        var bestRank = 9
        var best: Term? = null
        val sq = " $q"
        val sub = substrOk(q)
        for (t in it.terms) {
            val r = if (t.k == q) 2 else if (t.sp.contains(sq)) 3 else if (sub && t.k.contains(q)) 4 else 9
            if (r < 9 && (best == null || r < bestRank || (r == bestRank && t.cyr == qCyr && best.cyr != qCyr))) {
                bestRank = r; best = t
            }
        }
        if (best == null && qc.length >= 2 && c.contains(qc)) return Match(4)
        if (best == null && q.length >= 4 && !q.contains(' ')) {
            outer@ for (t in it.terms) for (w in t.words) if (fuzzyWord(q, w)) { bestRank = 6; best = t; break@outer }
        }
        val b = best ?: return null
        val shown = b.k == it.nameKey || " ${it.nameKey}".contains(sq) || (sub && it.nameKey.contains(q))
        return Match(bestRank, if (shown) null else b.orig)
    }

    companion object {
        /** Словарь грузится один раз в фоне (~0,4 МБ); пока не готов — простой поиск по коду и названию. */
        @Volatile var shared: CurrencySearch? = null

        private val LAYOUT_RANK = mapOf(0 to 5, 1 to 5, 2 to 5, 3 to 7, 4 to 8, 6 to 9)
        private val SPECIAL = mapOf("ß" to "ss", "æ" to "ae", "œ" to "oe", "ø" to "o", "ł" to "l", "đ" to "d",
            "ð" to "d", "þ" to "th", "ı" to "i", "ħ" to "h", "ŧ" to "t", "ŋ" to "n", "ʻ" to "", "ʼ" to "")
        private val CYR = mapOf("а" to "a", "б" to "b", "в" to "v", "г" to "g", "ґ" to "g", "д" to "d", "ђ" to "dj",
            "е" to "e", "є" to "e", "ж" to "zh", "з" to "z", "ѕ" to "dz", "и" to "i", "і" to "i", "ј" to "j", "к" to "k",
            "л" to "l", "љ" to "lj", "м" to "m", "н" to "n", "њ" to "nj", "о" to "o", "п" to "p", "р" to "r", "с" to "s",
            "т" to "t", "ћ" to "c", "у" to "u", "ф" to "f", "х" to "h", "ц" to "c", "ч" to "ch", "џ" to "dz", "ш" to "sh",
            "щ" to "sch", "ъ" to "", "ы" to "y", "ь" to "", "э" to "e", "ю" to "yu", "я" to "ya")
        private val LAYOUT: Map<Char, Char> = HashMap<Char, Char>().apply {
            val lat = "qwertyuiop[]asdfghjkl;'zxcvbnm,.`"
            val cyr = "йцукенгшщзхъфывапролджэячсмитьбюё"
            for (i in lat.indices) { put(lat[i], cyr[i]); put(cyr[i], lat[i]) }
            put('і', 's'); put('ї', ']'); put('є', '\'')   // украинская раскладка
        }
        private val DIGRAPH = Regex("sh|zh|ch|kh|dj")
        private val SEP_TYPES = setOf(
            Character.CONNECTOR_PUNCTUATION, Character.DASH_PUNCTUATION, Character.START_PUNCTUATION,
            Character.END_PUNCTUATION, Character.INITIAL_QUOTE_PUNCTUATION, Character.FINAL_QUOTE_PUNCTUATION,
            Character.OTHER_PUNCTUATION, Character.SPACE_SEPARATOR, Character.LINE_SEPARATOR,
            Character.PARAGRAPH_SEPARATOR, Character.CONTROL, Character.MODIFIER_SYMBOL, Character.MATH_SYMBOL,
            Character.OTHER_SYMBOL).map { it.toInt() }.toSet()
        private val MARK_TYPES = setOf(Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK,
            Character.ENCLOSING_MARK).map { it.toInt() }.toSet()

        private fun isCyr(s: String) = s.any { it in 'Ѐ'..'ӿ' }

        /** Регистр, диакритика, особые буквы, кириллица → латиница; знаки препинания → пробел. */
        fun fold(s: String): String {
            val n = Normalizer.normalize(s.lowercase(), Normalizer.Form.NFD)
            val out = StringBuilder()
            var i = 0
            while (i < n.length) {
                val cp = n.codePointAt(i)
                val ch = String(Character.toChars(cp))
                i += Character.charCount(cp)
                val type = Character.getType(cp)
                if (type in MARK_TYPES) continue
                val m = SPECIAL[ch] ?: CYR[ch]
                if (m != null) out.append(m) else if (type in SEP_TYPES) out.append(' ') else out.append(ch)
            }
            return out.split(' ').filter { it.isNotEmpty() }.joinToString(" ")
        }
        /** Сравнимый вид: sh/zh/ch/kh/dj → одна буква («шекель» = «shekel» = «Šekel»). */
        fun skel(s: String) = DIGRAPH.replace(fold(s)) { if (it.value == "kh") "h" else it.value.substring(0, 1) }
        fun codeKey(s: String) = fold(s).replace(" ", "").uppercase()
        fun swapLayout(s: String) = s.lowercase().map { LAYOUT[it] ?: it }.joinToString("")

        /** Расстояние Дамерау — Левенштейна (смежная перестановка) не больше 1. */
        fun within1(a: String, b: String): Boolean {
            val la = a.length; val lb = b.length
            if (Math.abs(la - lb) > 1) return false
            var i = 0
            while (i < la && i < lb && a[i] == b[i]) i++
            if (i == la && i == lb) return true
            if (la == lb) {
                if (a.substring(i + 1) == b.substring(i + 1)) return true
                return i + 1 < la && a[i] == b[i + 1] && a[i + 1] == b[i] && a.substring(i + 2) == b.substring(i + 2)
            }
            return if (la > lb) a.substring(i + 1) == b.substring(i) else a.substring(i) == b.substring(i + 1)
        }
        private fun fuzzyWord(q: String, w: String): Boolean {
            val n = q.length
            if (w.length < maxOf(4, n - 1)) return false
            return within1(q, w.take(n)) || within1(q, w.take(n + 1)) || within1(q, w.take(n - 1))
        }
        private fun substrOk(q: String) = q.length >= 3 || q.any { it.code >= 0x0E00 }
    }
}
