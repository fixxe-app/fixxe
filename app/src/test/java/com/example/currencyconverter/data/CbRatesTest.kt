package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.charset.Charset
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** Общие проверки курса центробанка (tools/cb/cases.json) — те же, что у веба и iOS. */
class CbRatesTest {
    private val root = File("..").canonicalFile
    private val cases = Gson().fromJson(File(root, "tools/cb/cases.json").readText(), JsonObject::class.java)
    private val banks = CbRates.catalog(File(root, "tools/cb/banks.json").readText())
    private fun bank(id: String) = banks.first { it.id == id }
    private fun spec(b: String, s: String): JsonObject {
        val o = Gson().fromJson(File(root, "tools/cb/banks.json").readText(), JsonObject::class.java)
            .getAsJsonArray("banks").map { it.asJsonObject }.first { it["id"].asString == b }
        return (o.getAsJsonArray("src") + (o.getAsJsonArray("srv") ?: com.google.gson.JsonArray()))
            .map { it.asJsonObject }.first { it["id"].asString == s }
    }
    private fun text(file: String, enc: String?) =
        String(File(root, "tools/cb/fixtures/$file").readBytes(), Charset.forName(enc ?: "UTF-8"))
    private fun date(iso: String): Date = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", Locale.ROOT)
        .apply { timeZone = TimeZone.getTimeZone("UTC") }.parse(iso.take(19))!!

    @Test fun extract() {
        for (c in cases.getAsJsonArray("extract").map { it.asJsonObject }) {
            val b = c["bank"].asString
            val sp = spec(b, c["src"].asString)
            val list = CbRates.extract(sp, text(c["file"].asString, sp["enc"]?.asString))
            val what = "$b/${c["src"].asString}"
            assertEquals("$what: дата", c["date"].asString, list.date)
            assertEquals("$what: валют", c["count"].asInt, list.rates.size)
            for ((code, v) in c.getAsJsonObject("check").entrySet()) {
                val got = CbRates.localPerOne(list, bank(b).cur, code)!!
                assertTrue("$what $code: $got ≠ ${v.asDouble}", Math.abs(got / v.asDouble - 1) < 1e-12)
            }
        }
    }

    @Test fun datesAndUrls() {
        for (c in cases.getAsJsonArray("dates").map { it.asJsonObject }) {
            val b = bank(c["bank"].asString); val now = date(c["now"].asString)
            assertEquals("${b.id} ${c["now"].asString}: сегодня", c["today"].asString, CbRates.zoned(now, b.tz).date)
            assertEquals("${b.id} ${c["now"].asString}: действующий не раньше", c["expectedMin"].asString, CbRates.expectedMin(b, now))
        }
        for (c in cases.getAsJsonArray("valid").map { it.asJsonObject }) {
            val b = bank(c["bank"].asString); val d = c["date"].asString
            if (c.has("to")) assertEquals("срок ${b.id} $d", c["to"].takeIf { !it.isJsonNull }?.asString, CbRates.validTo(b, d))
            if (c.has("current")) assertEquals("срок ${b.id} $d на ${c["now"].asString}", c["current"].asBoolean,
                CbRates.isCurrent(b, CbRates.CbList(d, emptyMap(), false), date(c["now"].asString)))
        }
        for (c in cases.getAsJsonArray("urls").map { it.asJsonObject }) {
            val b = bank(c["bank"].asString)
            assertEquals(c["url"].asString, CbRates.fillUrl(spec(b.id, c["src"].asString)["url"].asString, b, date(c["now"].asString)))
        }
    }

    @Test fun bankSearch() {
        val idx = CurrencySearch(File(root, "app/src/main/assets/cb-search.json").readText())
        val keys = Gson().fromJson(File(root, "app/src/main/assets/cb-search.json").readText(), JsonObject::class.java)
            .getAsJsonObject("c").keySet().sorted()
        for (c in cases.getAsJsonArray("search").map { it.asJsonObject }) {
            val r = idx.search(c["q"].asString, keys).firstOrNull()
            assertEquals("поиск «${c["q"].asString}»", c["first"].asString, r?.code)
            assertEquals("поиск «${c["q"].asString}»: подсказка", c["hint"]?.takeIf { !it.isJsonNull }?.asString, r?.hint)
        }
    }

    @Test fun chain() {
        for (c in cases.getAsJsonArray("load").map { it.asJsonObject }) {
            val responses = c.getAsJsonObject("responses").entrySet().associate { it.key to it.value.asString }
            val server = c["server"]?.takeIf { !it.isJsonNull }?.asString
            val expect = c.getAsJsonObject("expect")
            val got = try {
                val l = CbRates.load(bank(c["bank"].asString),
                    { url, s -> text(responses[url] ?: error("нет ответа"), s["enc"]?.asString) },
                    { server?.let { text(it, null) } ?: error("нет сервера") },
                    date(c["now"].asString))
                mapOf("date" to l.date, "src" to l.src, "current" to l.current.toString(), "n" to l.rates.size.toString())
            } catch (e: Exception) { mapOf("error" to "true") }
            val want = expect.entrySet().associate { it.key to it.value.asString }
            assertEquals(c["name"].asString, want, got)
        }
    }
}
