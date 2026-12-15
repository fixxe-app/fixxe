package com.example.currencyconverter.data

import android.content.Context
import android.content.SharedPreferences
import com.example.currencyconverter.ui.CbUi
import com.example.currencyconverter.widget.SourceRates
import com.example.currencyconverter.widget.WidgetSource
import com.google.gson.Gson
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.Locale
import java.util.concurrent.TimeUnit

/**
 * Запрос курсов и их кэш в настройках — общий для экрана и фонового обновления
 * виджета: один порядок источников, одни паузы ЦБ, один кэш (cached_*).
 */
class RatesFetcher(context: Context, private val repository: CurrencyRepository = CurrencyRepository()) {
    private val app = context.applicationContext
    val prefs: SharedPreferences = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private val cbHttp by lazy {
        OkHttpClient.Builder().connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(8, TimeUnit.SECONDS).callTimeout(12, TimeUnit.SECONDS).build()
    }
    private fun cbGet(url: String, enc: String?): String {
        // кэш HTTP не нужен: что запомнить, решает CbKeeper
        val req = Request.Builder().url(url).header("Cache-Control", "no-cache").build()
        cbHttp.newCall(req).execute().use { r -> return Net.text(r, enc ?: "UTF-8") }
    }

    private val cbKeeper = CbKeeper(
        // commit, а не apply: зовётся с IO-потока, а попытка должна дожить до диска,
        // даже если процесс убьют посреди запроса
        get = { prefs.getString(it, null) }, put = { k, v -> prefs.edit().putString(k, v).commit() })

    /** Каталог банков — один на процесс: виджет рисуется часто, разбирать его каждый раз незачем */
    val cbBanks: List<CbRates.Bank> get() = banks ?: synchronized(Companion) {
        banks ?: CbRates.catalog(app.assets.open("cb-banks.json").bufferedReader().readText()).also { banks = it }
    }

    /** Выбранный банк; не выбран — страны устройства, иначе ЕЦБ */
    fun cbBank(): CbRates.Bank {
        prefs.getString("cb_bank", null)?.let { id -> cbBanks.firstOrNull { it.id == id }?.let { return it } }
        val region = Locale.getDefault().country.uppercase()
        // у банка на несколько стран (BCEAO, ECCB) — список countries
        val here = { b: CbRates.Bank -> b.country == region || b.o.getAsJsonArray("countries")?.any { it.asString == region } == true }
        return cbBanks.firstOrNull { here(it) && it.variant != "buying" && it.variant?.startsWith("informal") != true } ?: cbBanks.first { it.id == "ecb" }
    }

    /** 0 = Авто, 1..N — источник, CB_MODE — курс центробанка */
    fun sourceMode(): Int = prefs.getInt("rate_source", 0)

    /** Курсы для валют [codes] выбранным в настройках способом; cb — если это курс ЦБ. */
    suspend fun fetch(codes: List<String>, onlyNew: Boolean = false): Result<Pair<RatesSnapshot, CbUi?>> {
        // валюты виджетов тоже: источник «по запросу» (Wise) иначе их не отдаст, и строка пропадёт
        val all = (codes + com.example.currencyconverter.widget.WidgetPrefs.allCodes(app)).distinct()
        return if (sourceMode() == CB_MODE) runCatching { cbRates(all, cbBank()) }
        else repository.getRates(sourceMode(), all, onlyNew).map { it to null }
    }

    /** Курсы своего источника виджета (см. WidgetSource), а не выбранного в приложении */
    suspend fun fetchSource(key: String, codes: List<String>): Result<Pair<RatesSnapshot, CbUi?>> {
        val all = (codes + com.example.currencyconverter.widget.WidgetPrefs.allCodes(app)).distinct()
        val id = WidgetSource.bankId(key) ?: return repository.getRates(0, all).map { it to null }
        val bank = cbBanks.firstOrNull { it.id == id } ?: return Result.failure(IllegalArgumentException("нет банка $id"))
        return runCatching { cbRates(all, bank) }
    }

    private fun cbList(bank: CbRates.Bank): CbRates.CbList = cbKeeper.list(bank) { now ->
        CbRates.load(bank, { url, s -> cbGet(url, s["enc"]?.asString) }, { id -> cbGet("$CB_SERVER$id.json", null) }, now)
    }

    /** Курсы ЦБ как у остальных источников (единиц валюты за единицу местной);
     *  валют не из листа — по рыночному курсу (цепочка «Авто»), с пометкой. */
    private suspend fun cbRates(codes: List<String>, bank: CbRates.Bank): Pair<RatesSnapshot, CbUi> {
        val list = withContext(Dispatchers.IO) { cbList(bank) }
        val rates = HashMap<String, Double>()
        rates[bank.cur] = 1.0
        for (c in list.rates.keys) CbRates.localPerOne(list, bank.cur, c)?.let { rates[c] = 1 / it }
        val market = HashSet<String>()
        if (codes.any { it !in rates }) {
            repository.getRates(0, codes).getOrNull()?.let { m ->
                val base = m.rates[bank.cur]
                if (base != null && base > 0) for ((c, v) in m.rates) if (c !in rates) { rates[c] = v / base; market.add(c) }
            }
        }
        return RatesSnapshot(rates, "cb:" + bank.id) to
            CbUi(bank.id, bank.short, bank.name, list.date, list.current, bank.cur, list.inv, list.rates, market)
    }

    /** Курсы держим в кэше: без сети приложение всё равно считает,
     *  а если кэшу больше суток — интерфейс об этом предупреждает. */
    fun save(rates: Map<String, Double>, source: String, cb: CbUi?, at: Long = System.currentTimeMillis()) {
        prefs.edit()
            .putString("cached_rates", rates.entries.joinToString(",") { "${it.key}=${it.value}" })
            .putString("cached_source", source)
            .putString("cached_cb", cb?.let { Gson().toJson(it) })
            .putLong("cached_at", at)
            .apply()
    }

    /** Кэш приложения — то, что записал save */
    fun cached(): SourceRates? {
        val rates = prefs.getString("cached_rates", null)?.split(",")?.mapNotNull {
            val kv = it.split("="); val v = kv.getOrNull(1)?.toDoubleOrNull()
            if (kv.size == 2 && v != null) kv[0] to v else null
        }?.toMap()
        val at = prefs.getLong("cached_at", 0L)
        if (rates.isNullOrEmpty() || at <= 0L) return null
        val source = prefs.getString("cached_source", "") ?: ""
        val cb = if (!source.startsWith(WidgetSource.CB)) null else try {
            Gson().fromJson(prefs.getString("cached_cb", null), CbUi::class.java)
        } catch (_: Exception) { null }
        return SourceRates(rates, source, at, cb)
    }

    companion object {
        @Volatile private var banks: List<CbRates.Bank>? = null
        const val PREFS = "axe_prefs"
        /** «Курс центробанка» — пункт после всех источников */
        val CB_MODE = CurrencyRepository.SOURCES.size + 1
        // rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
        // script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
        private const val CB_SERVER = "https://rates.fixxe.app/cb/"
    }
}
