package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonObject
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Общие проверки поиска (tools/search/cases.json) — те же гоняют web и iOS. */
class CurrencySearchTest {
    private val cases = Gson().fromJson(File("../tools/search/cases.json").readText(), JsonObject::class.java)
    private val data = File("src/main/assets/search-data.json").readText()
    private val search = CurrencySearch(data)
    private val codes = Gson().fromJson(data, JsonObject::class.java).getAsJsonObject("c").keySet().sorted()

    private fun pairs(key: String) = cases.getAsJsonArray(key).map { val a = it.asJsonArray; a[0].asString to a[1].asString }

    @Test fun normalization() {
        val bad = mutableListOf<String>()
        for ((a, b) in pairs("fold")) CurrencySearch.fold(a).let { if (it != b) bad += "fold «$a» → «$it», ждали «$b»" }
        for ((a, b) in pairs("skel")) CurrencySearch.skel(a).let { if (it != b) bad += "skel «$a» → «$it», ждали «$b»" }
        for ((a, b) in pairs("layout")) CurrencySearch.swapLayout(a).let { if (it != b) bad += "раскладка «$a» → «$it», ждали «$b»" }
        assertTrue(bad.joinToString("\n"), bad.isEmpty())
    }

    @Test fun queries() {
        val bad = mutableListOf<String>()
        for (el in cases.getAsJsonArray("queries")) {
            val c = el.asJsonObject
            val q = c.get("q").asString
            val r = search.search(q, codes)
            val top = r.take(4).joinToString(" ") { it.code + (it.hint?.let { h -> "($h)" } ?: "") }
            val first = c.get("first").asString
            if (r.firstOrNull()?.code != first) { bad += "«$q»: первым ${top.ifEmpty { "ничего" }}, ждали $first"; continue }
            if (c.has("hint")) {
                val want = c.get("hint").takeUnless { it.isJsonNull }?.asString
                if (r[0].hint != want) bad += "«$q»: подсказка «${r[0].hint}», ждали «$want»"
            }
            c.getAsJsonArray("has")?.forEach { h -> if (r.none { it.code == h.asString }) bad += "«$q»: не нашлась ${h.asString}" }
        }
        assertTrue(bad.joinToString("\n"), bad.isEmpty())
    }
}
