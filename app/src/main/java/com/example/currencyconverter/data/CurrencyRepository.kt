package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonObject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.concurrent.TimeUnit

/** Нормализованный снимок курсов: всё приведено к базе EUR. */
data class RatesSnapshot(
    val rates: Map<String, Double>,
    val source: String
)

/** Источник курсов для интерфейса. Номер в [CurrencyRepository.SOURCES] + 1 — значение настройки. */
data class SourceInfo(
    val name: String,
    val short: String,          // подпись на чипе в списке валют
    val color: Int,
    val site: String,           // куда ведёт подпись в подвале
    /** Только по ручному выбору в настройках: ни в «Авто», ни в резерв не
     *  попадает, в списке валют не показывается. Так подключён Wise — его
     *  адрес недокументирован и может исчезнуть без предупреждения. */
    val manualOnly: Boolean = false
) {
    /** Название в настройках */
    val title: String get() = if (manualOnly) "$name (beta)" else name
}

class CurrencyRepository(
    /** Часы для памяти Wise; подменяются в тестах. */
    private val clock: () -> Long = System::currentTimeMillis,
    /** Загрузка по адресу. Подменяется в тестах: источники проверяются без сети. */
    private val loader: ((String) -> String)? = null
) {

    companion object {
        /**
         * Порядок = приоритет в режиме «Авто». Первые два — живые: обновляются
         * раз в минуту и идут вплотную к среднерыночному курсу. Следующие три
         * обновляются раз в сутки и остаются запасными. Номер + 1 хранится в
         * настройках, поэтому новые источники добавлять только в конец (или
         * переносить сохранённый выбор, см. [migrateSource]).
         */
        val SOURCES = listOf(
            SourceInfo("Coinbase", "Coinbase", 0xFF5E35B1.toInt(), "https://www.coinbase.com"),
            SourceInfo("FXRatesAPI", "FXRates", 0xFF00796B.toInt(), "https://fxratesapi.com"),
            SourceInfo("ExchangeRate-API", "er-api", 0xFF1565C0.toInt(), "https://www.exchangerate-api.com"),
            SourceInfo("F.A.", "F.A.", 0xFF43A047.toInt(), "https://github.com/fawazahmed0/exchange-api"),
            SourceInfo("Frankfurter (ECB)", "ECB", 0xFFFB8C00.toInt(), "https://frankfurter.dev"),
            SourceInfo("Wise", "Wise", 0xFF546E7A.toInt(), "https://wise.com", manualOnly = true),
        )

        /** Wise: не больше стольких запросов разом и сколько помнить курс пары */
        const val WISE_PARALLEL = 4
        const val WISE_KEEP_MS = 5 * 60_000L

        /**
         * В каком порядке пробовать источники (имена). preferred: 0 — «Авто»,
         * 1..N — этот первым, остальные резервом. Источники «только вручную»
         * в резерв не идут: они участвуют, лишь когда выбраны сами.
         */
        fun order(preferred: Int): List<String> {
            val auto = SOURCES.filter { !it.manualOnly }.map { it.name }
            if (preferred !in 1..SOURCES.size) return auto
            val p = SOURCES[preferred - 1].name
            return listOf(p) + auto.filter { it != p }
        }

        /**
         * До 1.65 источников было три: 1 — ExchangeRate-API, 2 — F.A., 3 —
         * Frankfurter. Теперь перед ними встали Coinbase и FXRatesAPI, и
         * сохранённый выбор сдвигается на два — один раз, иначе у выбравшего
         * «F.A.» молча включился бы FXRatesAPI.
         */
        fun migrateSource(mode: Int, version: Int): Int =
            if (version < 2 && mode in 1..3) mode + 2 else mode

        /**
         * Курсы из JSON-объекта. Coinbase и FXRatesAPI отдают их строками и
         * вперемешку с мусором: «0.8899» → число; нули, отрицательные и
         * нечисловые значения отбрасываем. Коды — в верхний регистр.
         */
        fun numRates(obj: JsonObject?): Map<String, Double> {
            if (obj == null) return emptyMap()
            val map = HashMap<String, Double>(obj.size())
            for ((k, v) in obj.entrySet()) {
                try {
                    val d = v.asDouble
                    if (d > 0 && !d.isInfinite() && !d.isNaN()) map[k.uppercase()] = d
                } catch (_: Exception) { /* пропускаем нечисловые поля */ }
            }
            return map
        }

        /** Frankfurter v2: [{"quote":"USD","rate":1.0865,...}] → курсы к EUR, с самой EUR=1 */
        fun frankfurterV2(body: String): Map<String, Double> {
            // курсы — через тот же фильтр, что у остальных источников
            val o = JsonObject()
            for (e in Gson().fromJson(body, com.google.gson.JsonArray::class.java)) {
                val x = e as? JsonObject ?: continue
                val q = x["quote"]?.takeIf { it.isJsonPrimitive }?.asString ?: continue
                x["rate"]?.let { o.add(q, it) }
            }
            return numRates(o) + ("EUR" to 1.0)
        }

        /** Ответ Wise на одну пару: {"value": 117.6, ...} */
        fun wiseValue(body: String): Double? = try {
            Gson().fromJson(body, JsonObject::class.java).get("value").asDouble
                .takeIf { it > 0 && !it.isInfinite() && !it.isNaN() }
        } catch (_: Exception) { null }
    }

    private val client by lazy {
        OkHttpClient.Builder()
            .connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(8, TimeUnit.SECONDS)
            // иначе медленный сервер, отдающий по байту, держит запрос сколь угодно
            // долго, а с несколькими адресами по очереди — больше минуты
            .callTimeout(12, TimeUnit.SECONDS)
            .build()
    }

    private val gson = Gson()

    private fun load(url: String): String {
        loader?.let { return it(url) }
        val req = Request.Builder().url(url).build()
        client.newCall(req).execute().use { resp -> return Net.text(resp) }
    }

    private class Source(
        val urls: List<String> = emptyList(),      // несколько зеркал: пробуем по очереди
        val parse: (String) -> Map<String, Double> = { emptyMap() },
        /** свой способ загрузки вместо «адрес + разбор»: получает валюты на экране */
        val fetch: (suspend (List<String>, Boolean) -> Map<String, Double>?)? = null
    )

    private fun obj(body: String) = gson.fromJson(body, JsonObject::class.java)

    private val sources: Map<String, Source> = mapOf(
        "Coinbase" to Source(listOf("https://api.coinbase.com/v2/exchange-rates?currency=EUR"), { body ->
            numRates(obj(body).getAsJsonObject("data").getAsJsonObject("rates"))
        }),
        "FXRatesAPI" to Source(listOf("https://api.fxratesapi.com/latest?base=EUR"), { body ->
            val o = obj(body)
            // отказ (лимит, сбой) приходит с кодом 200 и success=false —
            // это ошибка источника, а не пустой набор курсов
            check(o.get("success")?.asBoolean == true) { "fxratesapi: success != true" }
            numRates(o.getAsJsonObject("rates"))
        }),
        "ExchangeRate-API" to Source(listOf("https://open.er-api.com/v6/latest/EUR"), { body ->
            val o = obj(body)
            check(o.get("result")?.asString == "success") { "er-api: result != success" }
            numRates(o.getAsJsonObject("rates"))
        }),
        "F.A." to Source(
            // Рекомендация автора API: jsDelivr основной, pages.dev — зеркало
            listOf(
                "https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/eur.json",
                "https://latest.currency-api.pages.dev/v1/currencies/eur.json"
            ), { body -> numRates(obj(body).getAsJsonObject("eur")) }),
        // v2, курс ЕЦБ: [{date, base, quote, rate}] без самой базы EUR; v1 у Frankfurter устарел
        "Frankfurter (ECB)" to Source(listOf("https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR"), { body -> frankfurterV2(body) }),
        "Wise" to Source(fetch = { codes, onlyNew -> wiseRates(codes, if (onlyNew) Long.MAX_VALUE else WISE_KEEP_MS) }),
    )

    /** Курсы Wise по коду: значение и когда получено. Вызовы идут с разных IO-потоков. */
    private val wiseSeen = java.util.concurrent.ConcurrentHashMap<String, Pair<Double, Long>>()
    private val wiseGate = Semaphore(WISE_PARALLEL)

    /**
     * Wise отдаёт одну пару за запрос — спрашиваем только валюты на экране, не больше
     * четырёх разом и только те, чей курс старше keepMs: список из 30 валют иначе
     * давал 30 одновременных запросов на каждое обновление.
     */
    private suspend fun wiseRates(codes: List<String>, keepMs: Long): Map<String, Double>? = coroutineScope {
        val now = clock()
        val wanted = codes.filter { it != "EUR" && it.all(Char::isLetterOrDigit) }.distinct()
        val out = HashMap<String, Double>()
        out["EUR"] = 1.0
        val need = wanted.filter { c ->
            val h = wiseSeen[c]
            if (h != null && now - h.second in 0 until keepMs) { out[c] = h.first; false } else true
        }
        val got = need.map { c ->
            async(Dispatchers.IO) {
                wiseGate.withPermit {
                    c to try { wiseValue(load("https://wise.com/rates/live?source=EUR&target=$c")) } catch (_: Exception) { null }
                }
            }
        }.awaitAll()
        for ((c, v) in got) if (v != null) { out[c] = v; wiseSeen[c] = v to clock() }
        if (out.size >= 2) out else null
    }

    /**
     * Пробует источники по очереди, возвращает первый успешный.
     * @param preferred 0 = авто; 1..N = поставить этот источник первым, остальные
     *   остаются резервом (чтобы приложение не осталось без данных).
     * @param codes валюты на экране — нужны источникам, которые отдают курсы по одной паре.
     * @param onlyNew добавили валюту: такие источники спрашивают только то, чего ещё не знают.
     */
    suspend fun getRates(preferred: Int = 0, codes: List<String> = emptyList(), onlyNew: Boolean = false): Result<RatesSnapshot> =
        withContext(Dispatchers.IO) {
            var lastError: Throwable? = null
            for (name in order(preferred)) {
                val src = sources.getValue(name)
                if (src.fetch != null) {
                    try {
                        val rates = src.fetch.invoke(codes, onlyNew)
                        check(rates != null && rates.size >= 2) { "слишком мало курсов" }
                        return@withContext Result.success(RatesSnapshot(rates, name))
                    } catch (e: Exception) { lastError = e }
                    continue
                }
                for (url in src.urls) {
                    try {
                        val rates = src.parse(load(url))
                        check(rates.size >= 2) { "слишком мало курсов" }
                        return@withContext Result.success(RatesSnapshot(rates, name))
                    } catch (e: Exception) {
                        lastError = e   // пробуем следующее зеркало / источник
                    }
                }
            }
            Result.failure(lastError ?: Exception("Нет доступных источников"))
        }

    /** Списки кодов валют по каждому источнику (какая валюта где есть). Best-effort. */
    suspend fun fetchSourceCodes(): Map<String, Set<String>> = withContext(Dispatchers.IO) {
        val res = LinkedHashMap<String, Set<String>>()
        fetchCodes("https://open.er-api.com/v6/latest/EUR") { o ->
            if (o.get("result")?.asString == "success") o.getAsJsonObject("rates").keySet().toSet() else null
        }?.let { res["ExchangeRate-API"] = it }

        (fetchCodes("https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies.json") { o ->
            o.keySet().map { it.uppercase() }.toSet()
        } ?: fetchCodes("https://latest.currency-api.pages.dev/v1/currencies.json") { o ->
            o.keySet().map { it.uppercase() }.toSet()
        })?.let { res["F.A."] = it }

        try { frankfurterV2(load("https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR")).keys.toSet() } catch (_: Exception) { null }
            ?.let { res["Frankfurter (ECB)"] = it }

        // Coinbase отдаёт 600+ кодов, большей частью мелкие крипто-токены. В
        // списке «Добавить валюту» от живых источников остаётся только то,
        // что знают справочные три: список не разбухает втрое.
        val known = res.values.flatten().toSet()
        for (name in listOf("Coinbase", "FXRatesAPI")) {
            val src = sources.getValue(name)
            val codes = try { src.parse(load(src.urls.first())).keys } catch (_: Exception) { emptySet() }
            if (codes.isNotEmpty()) res[name] = if (known.isEmpty()) codes.toSet() else codes.intersect(known)
        }
        res
    }

    private fun fetchCodes(url: String, extract: (JsonObject) -> Set<String>?): Set<String>? = try {
        extract(obj(load(url)))
    } catch (e: Exception) { null }
}
