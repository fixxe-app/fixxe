package com.example.currencyconverter.ui

import android.app.Application
import android.content.Context
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.example.currencyconverter.data.CbRates
import com.example.currencyconverter.data.CurrencyRepository
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class UiState(
    val currencyItems: List<CurrencyItem> = emptyList(),
    val activeCurrency: String = "EUR",
    val isLoading: Boolean = true,
    val lastUpdated: String = "",
    val source: String = "",
    val totalCurrencies: Int = 0,
    val error: String? = null,
    /** данные показаны из кэша (сеть недоступна) */
    val fromCache: Boolean = false,
    /** кэшу больше суток — курсы могли устареть */
    val stale: Boolean = false,
    val decimalPlaces: Int = 0,
    /** разделитель разрядов: 0 — нет, 1 — пробел, 2 — запятая */
    val grouping: Int = 0,
    /** округление сумм: true — вверх, false — к ближайшему */
    val roundUp: Boolean = true,
    /** включена поправка к курсу: суммы и курсы на экране не рыночные */
    val adjusted: Boolean = false,
    /** поправку только что сбросили по сроку: прежний процент — для «Вернуть» */
    val adjustResetFrom: Double? = null,
    /** показан курс центробанка */
    val cb: CbUi? = null
)

/** Курс центробанка на экране: какой банк, на какую дату, действует ли сейчас.
 *  raw — курсы как их публикует банк; market — валюты, взятые по рыночному курсу. */
data class CbUi(
    val id: String, val short: String, val name: String, val date: String, val current: Boolean,
    val cur: String, val inv: Boolean, val raw: Map<String, DoubleArray>, val market: Set<String>
)

class CurrencyViewModel(app: Application) : AndroidViewModel(app) {

    private val prefs = app.getSharedPreferences("axe_prefs", Context.MODE_PRIVATE)
    private val repository = CurrencyRepository()

    // курс ЦБ — до init с refresh(): запрос уходит на IO-поток, пока конструктор ещё идёт
    private val cbHttp by lazy {
        okhttp3.OkHttpClient.Builder().connectTimeout(8, java.util.concurrent.TimeUnit.SECONDS)
            .readTimeout(8, java.util.concurrent.TimeUnit.SECONDS).callTimeout(12, java.util.concurrent.TimeUnit.SECONDS).build()
    }
    private fun cbGet(url: String, enc: String?): String {
        // кэш HTTP не нужен: что запомнить, решает CbKeeper
        val req = okhttp3.Request.Builder().url(url).header("Cache-Control", "no-cache").build()
        cbHttp.newCall(req).execute().use { r -> return com.example.currencyconverter.data.Net.text(r, enc ?: "UTF-8") }
    }

    private val cbKeeper = com.example.currencyconverter.data.CbKeeper(
        // commit, а не apply: зовётся с IO-потока, а попытка должна дожить до диска,
        // даже если процесс убьют посреди запроса
        get = { prefs.getString(it, null) }, put = { k, v -> prefs.edit().putString(k, v).commit() })

    init {
        // сохранённый выбор источника — один раз переносим на новую нумерацию
        val ver = prefs.getInt("rate_source_v", 1)
        if (ver < 2) prefs.edit()
            .putInt("rate_source", CurrencyRepository.migrateSource(prefs.getInt("rate_source", 0), ver))
            .putInt("rate_source_v", 2).apply()
    }

    private val _state = MutableStateFlow(UiState())
    val state: StateFlow<UiState> = _state.asStateFlow()

    private var allRates: Map<String, Double> = emptyMap()
    private val displayCurrencies = loadCurrencies()
    /** Что введено, где курсор и от какой строки считаются остальные. */
    private val calc = AmountModel(displayCurrencies.firstOrNull() ?: "EUR")
    private var refreshJob: Job? = null

    private fun loadCurrencies(): MutableList<String> {
        val saved = prefs.getString("currencies", null)
        return if (saved != null) saved.split(",").toMutableList()
        else mutableListOf("EUR", "USD", "RSD", "GEL", "ILS", "TJS", "CHF")
    }

    private fun saveCurrencies() {
        prefs.edit().putString("currencies", displayCurrencies.joinToString(",")).apply()
    }

    fun getDecimalPlaces(): Int = prefs.getInt("decimal_places", 0)

    fun setDecimalPlaces(n: Int) {
        prefs.edit().putInt("decimal_places", n).apply()
        _state.value = _state.value.copy(decimalPlaces = n)
    }

    // Разделитель разрядов: 0 — нет, 1 — пробел, 2 — запятая
    fun getGrouping(): Int = prefs.getInt("grouping", 0)

    fun setGrouping(mode: Int) {
        prefs.edit().putInt("grouping", mode).apply()
        _state.value = _state.value.copy(grouping = mode)
    }

    /** Округление сумм: вверх (по умолчанию — показанной суммы точно хватит) или к ближайшему. */
    fun getRoundUp(): Boolean = prefs.getBoolean("round_up", true)

    fun setRoundUp(up: Boolean) {
        prefs.edit().putBoolean("round_up", up).apply()
        _state.value = _state.value.copy(roundUp = up)
    }

    /** Сколько помнить введённую сумму (см. AmountMemory). */
    fun getAmountMemory(): Int = prefs.getInt("amount_memory", AmountMemory.DEFAULT).coerceIn(0, 3)

    fun setAmountMemory(mode: Int) {
        prefs.edit().putInt("amount_memory", mode).apply()
        if (mode == AmountMemory.SESSION) forgetAmount()   // «не помнить» — и прежнюю не хранить
    }

    private fun forgetAmount() {
        prefs.edit().remove("saved_code").remove("saved_amount").apply()
    }

    /** Сколько будет [amount] валюты [from] в валюте [to] по рыночному курсу — для примера
     *  в окне округления. null, если курсов ещё нет. */
    fun convertPlain(amount: Double, from: String, to: String): Double? {
        val a = allRates[from] ?: return null
        val b = allRates[to] ?: return null
        return amount * b / a
    }

    /** Валюты в том порядке, в каком они стоят на экране. */
    fun shownCodes(): List<String> = _state.value.currencyItems.map { it.code }

    // 0 = Авто (цепочка с резервом), 1..N = номер в CurrencyRepository.SOURCES
    fun getSourceMode(): Int = prefs.getInt("rate_source", 0)

    fun setSourceMode(mode: Int) {
        prefs.edit().putInt("rate_source", mode).apply()
        onlyNew = false
        refresh(force = true)  // сразу перезапрашиваем с новым источником
    }

    // --- Курс центробанка: пункт после всех источников ---
    val cbBanks: List<CbRates.Bank> by lazy {
        CbRates.catalog(getApplication<Application>().assets.open("cb-banks.json").bufferedReader().readText())
    }
    /** Поиск банка тем же движком, что поиск валют: страна на любом языке, код страны,
     *  местные названия, опечатки, раскладка (словарь — tools/cb/sync.mjs) */
    val cbSearch: com.example.currencyconverter.data.CurrencySearch? by lazy {
        try { com.example.currencyconverter.data.CurrencySearch(
            getApplication<Application>().assets.open("cb-search.json").bufferedReader().readText()) } catch (_: Exception) { null }
    }

    /** Выбранный банк; не выбран — страны устройства, иначе ЕЦБ */
    fun cbBank(): CbRates.Bank {
        prefs.getString("cb_bank", null)?.let { id -> cbBanks.firstOrNull { it.id == id }?.let { return it } }
        val region = Locale.getDefault().country.uppercase()
        // у банка на несколько стран (BCEAO, ECCB) — список countries
        val here = { b: CbRates.Bank -> b.country == region || b.o.getAsJsonArray("countries")?.any { it.asString == region } == true }
        return cbBanks.firstOrNull { here(it) && it.variant != "buying" } ?: cbBanks.first { it.id == "ecb" }
    }
    fun setCbBank(id: String) {
        prefs.edit().putString("cb_bank", id).putInt("rate_source", CB_MODE).apply()
        onlyNew = false
        refresh(force = true)
    }

    // --- Поправка к курсу ---
    fun getAdjustPct(): Double = calc.adjustPct

    /** «Действует постоянно»: не сбрасывать после перерыва. */
    fun getAdjustKeep(): Boolean = prefs.getBoolean("adjust_keep", false)

    fun setAdjustKeep(keep: Boolean) {
        prefs.edit().putBoolean("adjust_keep", keep).apply()
    }

    fun setAdjust(pct: Double) {
        resetNoticeJob?.cancel()
        if (calc.setAdjust(pct)) {
            // процент храним в сотых долях: дробное число в настройках теряло бы точность
            prefs.edit().putInt("adjust_pct_x100", Math.round(calc.adjustPct * 100).toInt()).apply()
            markUsed()                 // 4 часа считаются от последнего использования
        }
        _state.value = _state.value.copy(
            activeCurrency = calc.active, adjusted = calc.adjusted, adjustResetFrom = null,
            currencyItems = buildItems()
        )
    }

    /** Приложение уходит с экрана — отсюда считаются сроки поправки и суммы.
     *  Здесь же записывается сумма: процесс в фоне могут выгрузить в любой момент. */
    fun markUsed() {
        val e = prefs.edit().putLong("adjust_left_at", System.currentTimeMillis())
        // сумма как есть, без округления: 1.1239 должна вернуться 1.1239, а не 1.13
        if (getAmountMemory() != AmountMemory.SESSION && calc.amount > 0)
            e.putString("saved_code", calc.base).putString("saved_amount", calc.amount.toString())
        else e.remove("saved_code").remove("saved_amount")
        e.apply()
    }

    /** Холодный запуск: вернуть сумму, если она ещё в сроке и её валюта в списке. */
    private fun restoreAmount() {
        val left = prefs.getLong("adjust_left_at", 0L)
        if (!AmountMemory.restoreOnLaunch(getAmountMemory(), left, System.currentTimeMillis())) return
        val code = prefs.getString("saved_code", null) ?: return
        val amount = prefs.getString("saved_amount", null)?.toDoubleOrNull() ?: return
        if (code in displayCurrencies && amount > 0) calc.type(code, amount)
    }

    /** Возврат на экран после перерыва дольше срока — снова стартовая сумма в первой
     *  валюте, как при первом запуске. true — сбросили (экран уберёт курсор из поля). */
    fun resetAmountIfExpired(now: Long = System.currentTimeMillis(), beforeReset: () -> Unit = {}): Boolean {
        if (!AmountMemory.expired(getAmountMemory(), prefs.getLong("adjust_left_at", 0L), now)) return false
        val first = displayCurrencies.firstOrNull() ?: return false
        if (calc.base == first && calc.active == first && calc.amount == AmountModel.START) return false
        beforeReset()      // поле в фокусе не перезаписывается — курсор убрать до пересчёта
        calc.type(first, AmountModel.START)
        emitAmounts()
        return true
    }

    private var resetNoticeJob: Job? = null

    /** Давно не пользовались — курсы снова рыночные. Не молча: экран покажет
     *  сообщение с «Вернуть», оно само уберётся через несколько секунд. */
    fun resetAdjustIfExpired(now: Long = System.currentTimeMillis()) {
        val was = calc.adjustPct
        if (!RateAdjust.shouldReset(was, getAdjustKeep(), prefs.getLong("adjust_left_at", 0L), now)) return
        setAdjust(0.0)
        _state.value = _state.value.copy(adjustResetFrom = was)
        resetNoticeJob = viewModelScope.launch {
            delay(RESET_NOTICE_MS)
            _state.value = _state.value.copy(adjustResetFrom = null)
        }
    }

    init {
        _state.value = _state.value.copy(decimalPlaces = getDecimalPlaces(), grouping = getGrouping(),
            roundUp = getRoundUp())
        calc.setAdjust(prefs.getInt("adjust_pct_x100", 0) / 100.0)
        restoreAmount()
        _state.value = _state.value.copy(adjusted = calc.adjusted, activeCurrency = calc.active)
        resetAdjustIfExpired()
        showCached()   // мгновенный старт с последними известными курсами
        refresh()
        // автообновление включает и выключает экран: см. resumeAutoRefresh()
    }

    /** Курсы держим в кэше: без сети приложение всё равно считает,
     *  а если кэшу больше суток — интерфейс об этом предупреждает. */
    private fun cacheRates(rates: Map<String, Double>, source: String, cb: CbUi? = null) {
        val payload = rates.entries.joinToString(",") { "${it.key}=${it.value}" }
        prefs.edit()
            .putString("cached_rates", payload)
            .putString("cached_source", source)
            .putString("cached_cb", cb?.let { com.google.gson.Gson().toJson(it) })
            .putLong("cached_at", System.currentTimeMillis())
            .apply()
    }

    private fun loadCachedRates(): Triple<Map<String, Double>, String, Long>? {
        val payload = prefs.getString("cached_rates", null) ?: return null
        val at = prefs.getLong("cached_at", 0L)
        if (at == 0L) return null
        val rates = payload.split(",").mapNotNull {
            val parts = it.split("=")
            val v = parts.getOrNull(1)?.toDoubleOrNull()
            if (parts.size == 2 && v != null) parts[0] to v else null
        }.toMap()
        if (rates.isEmpty()) return null
        return Triple(rates, prefs.getString("cached_source", "") ?: "", at)
    }

    private fun isStale(at: Long) = System.currentTimeMillis() - at > 24 * 60 * 60 * 1000L

    /** Время курса для строки вверху: сегодня — только часы и минуты, иначе ещё
     *  день и месяц. Год не нужен: курсам старше суток строка всё равно
     *  предупреждает, что они устарели. */
    private fun formatTime(at: Long): String {
        val now = java.util.Calendar.getInstance()
        val then = java.util.Calendar.getInstance().apply { timeInMillis = at }
        val today = now.get(java.util.Calendar.YEAR) == then.get(java.util.Calendar.YEAR) &&
            now.get(java.util.Calendar.DAY_OF_YEAR) == then.get(java.util.Calendar.DAY_OF_YEAR)
        val pattern = if (today) "HH:mm"
            else android.text.format.DateFormat.getBestDateTimePattern(Locale.getDefault(), "dMMM") + " HH:mm"
        return SimpleDateFormat(pattern, Locale.getDefault()).format(Date(at))
    }

    /** Показать кэш, пока идёт (или не удался) сетевой запрос. */
    private fun showCached() {
        val cached = loadCachedRates() ?: return
        val (rates, source, at) = cached
        allRates = rates
        _state.value = _state.value.copy(cb = cachedCb(source))   // до buildItems: строки зависят от него
        _state.value = _state.value.copy(
            lastUpdated = formatTime(at),
            source = source,
            totalCurrencies = rates.size,
            fromCache = true,
            stale = isStale(at),
            currencyItems = buildItems()
        )
    }

    /** Момент последнего запроса к API — чтобы частые нажатия «обновить»
     *  не превращались в поток обращений к источникам. */
    private var lastFetchAt = 0L

    /** Пока шёл запрос, попросили принудительное обновление (сменили источник,
     *  добавили валюту из другого источника) — выполним его сразу после. */
    private var pendingForce = false

    /** Идёт ли сейчас запрос. Отдельно от UiState.isLoading: тот взводится
     *  ещё до первого запроса (экран сразу показывает «загрузка»), и если
     *  проверять его, самый первый refresh отсечёт сам себя и курсы
     *  никогда не загрузятся. */
    private var fetching = false

    /** Отложенный принудительный запрос (см. FORCE_GAP_MS) */
    private var forceJob: Job? = null

    /** Добавили валюту у источника «по запросу»: спросить только её, остальные уже есть */
    private var onlyNew = false

    fun refresh(force: Boolean = false) {
        // пока запрос идёт, повторные нажатия игнорируем — но принудительный
        // запрос не выбрасываем: его ответ нужен с новым источником
        if (fetching) { if (force) pendingForce = true; return }
        // монотонные часы: перевод системного времени назад не должен
        // запирать кнопку «обновить» на сутки
        val now = android.os.SystemClock.elapsedRealtime()
        val since = now - lastFetchAt
        if (!force && since < MIN_FETCH_INTERVAL_MS) return
        // принудительный (смена источника или банка) — тоже не чаще раза в 2 с:
        // перебор источников в настройках не шлёт запрос на каждое касание, последний догонит
        if (force && since < FORCE_GAP_MS) {
            forceJob?.cancel()
            forceJob = viewModelScope.launch { delay(FORCE_GAP_MS - since); refresh(force = true) }
            return
        }
        forceJob?.cancel()
        val reuse = onlyNew
        onlyNew = false
        fetching = true
        lastFetchAt = now
        viewModelScope.launch {
            // Метка для smoke-теста: по ней он считает, сколько запросов реально
            // ушло (холодный старт — ровно один, частые нажатия — ни одного лишнего).
            android.util.Log.d(FETCH_TAG, "rates fetch")
            _state.value = _state.value.copy(isLoading = true, error = null)
            try {
            val cbMode = getSourceMode() == CB_MODE
            var cb: CbUi? = null
            val result = if (cbMode) runCatching { cbRates().also { cb = it.second }.first }
                         else repository.getRates(getSourceMode(), displayCurrencies.toList(), onlyNew = reuse)
            result.fold(
                onSuccess = { snap ->
                    allRates = snap.rates
                    cacheRates(snap.rates, snap.source, cb)
                    _state.value = _state.value.copy(cb = cb)
                    // Показываем ВРЕМЯ НАШЕГО запроса — чтобы refresh был виден
                    val fetchTime = formatTime(System.currentTimeMillis())
                    _state.value = _state.value.copy(
                        isLoading = false,
                        lastUpdated = fetchTime,
                        source = snap.source,
                        totalCurrencies = snap.rates.size,
                        fromCache = false,
                        stale = false,
                        currencyItems = buildItems()
                    )
                },
                onFailure = { e ->
                    val cached = loadCachedRates()
                    if (cached != null) {
                        // сеть недоступна — считаем по последним известным курсам
                        val (rates, source, at) = cached
                        allRates = rates
                        _state.value = _state.value.copy(cb = cachedCb(source))
                        _state.value = _state.value.copy(
                            isLoading = false,
                            error = null,
                            lastUpdated = formatTime(at),
                            source = source,
                            totalCurrencies = rates.size,
                            fromCache = true,
                            stale = isStale(at),
                            currencyItems = buildItems()
                        )
                    } else {
                        _state.value = _state.value.copy(
                            isLoading = false,
                            error = e.message ?: "Network error"
                        )
                    }
                }
            )
            } finally {
                // что бы ни случилось — запрос больше не «идёт», кнопка жива
                fetching = false
                if (pendingForce) { pendingForce = false; refresh(force = true) }
            }
        }
    }

    private fun cachedCb(source: String): CbUi? =
        if (!source.startsWith("cb:")) null
        else try { com.google.gson.Gson().fromJson(prefs.getString("cached_cb", null), CbUi::class.java) } catch (_: Exception) { null }

    private fun cbList(bank: CbRates.Bank): CbRates.CbList = cbKeeper.list(bank) { now ->
        CbRates.load(bank, { url, s -> cbGet(url, s["enc"]?.asString) }, { id -> cbGet("$CB_SERVER$id.json", null) }, now)
    }

    /** Курсы ЦБ как у остальных источников (единиц валюты за единицу местной);
     *  валют не из листа — по рыночному курсу (цепочка «Авто»), с пометкой. */
    private suspend fun cbRates(): Pair<com.example.currencyconverter.data.RatesSnapshot, CbUi> {
        val bank = cbBank()
        val list = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { cbList(bank) }
        val rates = HashMap<String, Double>()
        rates[bank.cur] = 1.0
        for (c in list.rates.keys) CbRates.localPerOne(list, bank.cur, c)?.let { rates[c] = 1 / it }
        val market = HashSet<String>()
        if (displayCurrencies.any { it !in rates }) {
            repository.getRates(0, displayCurrencies.toList()).getOrNull()?.let { m ->
                val base = m.rates[bank.cur]
                if (base != null && base > 0) for ((c, v) in m.rates) if (c !in rates) { rates[c] = v / base; market.add(c) }
            }
        }
        return com.example.currencyconverter.data.RatesSnapshot(rates, "cb:" + bank.id) to
            CbUi(bank.id, bank.short, bank.name, list.date, list.current, bank.cur, list.inv, list.rates, market)
    }

    /** Курсор встал в строку, но ничего ещё не введено. Без поправки строка
     *  сразу становится базой — как было всегда. С поправкой база остаётся
     *  прежней, пока здесь не наберут число: суммы при переходах не меняются. */
    fun focusRow(currency: String) {
        calc.focus(currency, allRates)
        emitAmounts()
    }

    /** В строке набрали число. */
    fun setActiveAmount(currency: String, amount: Double) {
        calc.type(currency, amount)
        emitAmounts()
    }

    private fun emitAmounts() {
        if (allRates.isEmpty()) return
        _state.value = _state.value.copy(
            activeCurrency = calc.active,
            currencyItems = buildItems()
        )
    }

    fun clearAll() {
        calc.clear()
        // Пустой activeCurrency → адаптер вызовет notifyDataSetChanged() → все EditText обнулятся;
        // строку для ввода пользователь выберет сам
        _state.value = _state.value.copy(
            activeCurrency = "",
            currencyItems = buildItems()
        )
    }

    fun addCurrency(code: String) {
        if (!displayCurrencies.contains(code)) {
            displayCurrencies.add(code)
            saveCurrencies()
            _state.value = _state.value.copy(currencyItems = buildItems())
            // источник «по запросу» курса этой валюты ещё не спрашивал
            if (activeIsOnDemand() && !allRates.containsKey(code)) { onlyNew = true; refresh(force = true) }
        }
    }

    fun removeCurrency(code: String) {
        if (displayCurrencies.size <= 2) return
        displayCurrencies.remove(code)
        calc.remove(code, displayCurrencies.first(), allRates)
        saveCurrencies()
        _state.value = _state.value.copy(activeCurrency = calc.active, currencyItems = buildItems())
    }

    fun reorderCurrencies(newOrder: List<String>) {
        displayCurrencies.clear()
        displayCurrencies.addAll(newOrder)
        saveCurrencies()
        // Пока строку тащили, список не принимал обновлений; если за это время
        // пришли курсы, без этой строки суммы остались бы старыми.
        _state.value = _state.value.copy(currencyItems = buildItems())
    }

    fun getAvailableCurrencies(): List<CurrencyInfo> =
        allRates.keys
            .filter { it !in displayCurrencies }
            .sorted()
            .map { CurrencyInfo(it, currencyDisplayName(it)) }

    // Все валюты (для окна добавления) — уже добавленные показываем серыми
    fun getAllCurrencies(): List<CurrencyInfo> =
        allRates.keys.sorted().map { CurrencyInfo(it, currencyDisplayName(it)) }

    fun isAdded(code: String): Boolean = displayCurrencies.contains(code)

    // --- Источники: какая валюта где доступна ---
    private val codesKeeper = com.example.currencyconverter.data.CodesKeeper(
        get = { prefs.getString(it, null) }, put = { k, v -> prefs.edit().putString(k, v).apply() },
        fetch = { repository.fetchSourceCodes() })
    private var sourceCodes: Map<String, Set<String>> = codesKeeper.cached() ?: emptyMap()
    private val sourceNames = CurrencyRepository.SOURCES.map { it.name }

    fun sourceCodesLoaded() = sourceCodes.isNotEmpty()

    fun loadSourceCodes(onDone: () -> Unit) {
        // @Suppress: поле инициализируется ниже по файлу, вызов до этого момента дал бы NPE
        @Suppress("SENSELESS_COMPARISON")
        if (sourceCodes != null && sourceCodes.isNotEmpty() && codesKeeper.cached() != null) { onDone(); return }
        // повторные вызовы (поворот экрана, окно «Добавить») ждут тот же запрос
        viewModelScope.launch {
            val r = codesKeeper.load(viewModelScope)
            if (r.isNotEmpty()) sourceCodes = r
            onDone()
        }
    }

    // Номера источников (в CurrencyRepository.SOURCES), где есть код. Источники
    // «только вручную» сюда не входят: ни значка, ни предложения переключиться
    // на них в списке валют нет.
    fun sourcesWith(code: String): List<Int> =
        CurrencyRepository.SOURCES.mapIndexedNotNull { i, s ->
            if (!s.manualOnly && sourceCodes[s.name]?.contains(code) == true) i else null
        }

    fun codesForSource(idx: Int): Set<String> = sourceCodes[sourceNames.getOrNull(idx)] ?: emptySet()

    // Что можно добавить. Курсы живых источников содержат сотни кодов сверх
    // списков (Coinbase — 600+ крипто-токенов), поэтому в перечень идут сами
    // списки; пока они не загрузились — то, что есть в текущих курсах.
    fun allCurrencyCodesUnion(): List<String> {
        if (sourceCodes.isEmpty()) return allRates.keys.sorted()
        val u = HashSet<String>()
        sourceCodes.values.forEach { u.addAll(it) }
        return u.sorted()
    }

    /** Выбран источник, который отдаёт курсы только для валют на экране (Wise). */
    private fun activeIsOnDemand(): Boolean =
        CurrencyRepository.SOURCES.getOrNull(getSourceMode() - 1)?.manualOnly == true

    /** Можно ли добавить валюту, не меняя источник. У источника «по запросу»
     *  курса новой валюты ещё нет — он появится после добавления; такие
     *  источники знают обычные валюты (список — как у ExchangeRate-API). */
    fun isInActiveSource(code: String) = allRates.containsKey(code) ||
        (activeIsOnDemand() && sourceCodes["ExchangeRate-API"]?.contains(code) == true)

    /** Сколько валют можно добавить: объединение всех источников минус уже добавленные. */
    fun addableCount(): Int =
        (allCurrencyCodesUnion().size - displayCurrencies.size).coerceAtLeast(0)

    // Принудительно переключить источник и добавить валюту
    fun switchSourceAndAdd(code: String, srcIdx: Int) {
        prefs.edit().putInt("rate_source", srcIdx + 1).apply()
        onlyNew = false
        if (!displayCurrencies.contains(code)) { displayCurrencies.add(code); saveCurrencies() }
        refresh(force = true)
    }

    private fun buildItems(): List<CurrencyItem> {
        if (allRates.isEmpty()) return emptyList()
        // Динамическая база отображения = строка, где последний раз вводили число.
        // Если её нет в таблице — показываем от EUR.
        val pivot = calc.pivot(allRates)

        val cb = _state.value.cb
        return displayCurrencies.mapNotNull { code ->
            // курс ЦБ: валюты нет ни в листе банка, ни на рынке — строка без суммы
            if (cb != null && !allRates.containsKey(code)) return@mapNotNull CurrencyItem(code, currencyDisplayName(code),
                currencyFlag(code), currencySymbol(code), Double.NaN, "", cbNote = cb.short, unlisted = true)
            // валюты нет у текущего источника — строки нет, даже если она базовая
            if (!allRates.containsKey(code)) return@mapNotNull null
            val converted = calc.converted(code, allRates) ?: return@mapNotNull null
            // Кросс-курс относительно базовой валюты: rate[code] / rate[pivot],
            // с поправкой, если она включена. У самой базовой строки подписи
            // нет: курс валюты к себе самой равен единице и ничего не сообщает.
            var rateText = calc.rate(code, allRates)?.let { "1 $pivot = ${fmtRate(it)} $code" } ?: ""
            // курс ЦБ показываем так, как его публикует банк: к местной валюте, его единицами и знаками
            if (cb != null && !calc.adjusted) {
                val r = cb.raw[code]
                rateText = when {
                    code == cb.cur -> ""
                    r != null -> if (cb.inv) "1 ${cb.cur} = ${plain(r[0])} $code" else "${plain(r[1])} $code = ${plain(r[0])} ${cb.cur}"
                    else -> allRates[cb.cur]?.let { "1 $code = ${fmtRate(it / allRates.getValue(code))} ${cb.cur}" } ?: ""
                }
            }
            CurrencyItem(
                code = code,
                name = currencyDisplayName(code),
                flag = currencyFlag(code),
                symbol = currencySymbol(code),
                amount = converted,
                rateText = rateText,
                adjusted = calc.isAdjusted(code),
                cbNote = if (cb != null && code in cb.market) cb.short else null
            )
        }
    }

    /** Число как его публикует банк: 117.646, 1, 51.7822 — без лишних нулей и экспоненты */
    private fun plain(v: Double): String = java.math.BigDecimal(v.toString()).stripTrailingZeros().toPlainString()

    private fun fmtRate(rate: Double): String = when {
        rate >= 10000 -> String.format(Locale.ROOT, "%.0f", rate)
        rate >= 100   -> String.format(Locale.ROOT, "%.2f", rate)
        rate >= 1     -> String.format(Locale.ROOT, "%.4f", rate)
        else          -> String.format(Locale.ROOT, "%.6f", rate)
    }

    private fun formatDate(utc: String): String = try {
        val inFmt = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss Z", Locale.ENGLISH)
        val outFmt = SimpleDateFormat("dd MMM yyyy HH:mm", Locale.getDefault())
        outFmt.format(inFmt.parse(utc)!!)
    } catch (_: Exception) { utc }

    /** Обновление раз в 30 минут — только пока приложение на экране.
     *
     *  Раньше цикл жил, пока жив процесс, в том числе в фоне: свёрнутый FIXXE
     *  продолжал ходить за курсами, хотя на экран никто не смотрел, а курсы у
     *  источников меняются раз в сутки. При возврате приложение всё равно
     *  обновляется сразу (onResume), так что в фоне цикл ничего не даёт —
     *  только трафик и заряд. Отсчёт идёт от момента, когда экран показан,
     *  поэтому запросы разных людей сами разнесены во времени. */
    fun resumeAutoRefresh() {
        if (refreshJob?.isActive == true) return
        android.util.Log.d(FETCH_TAG, "auto-refresh on")
        refreshJob = viewModelScope.launch {
            while (true) {
                delay(30 * 60 * 1000L)
                refresh()
            }
        }
    }

    fun pauseAutoRefresh() {
        if (refreshJob?.isActive != true) return
        android.util.Log.d(FETCH_TAG, "auto-refresh off")
        refreshJob?.cancel()
        refreshJob = null
    }

    override fun onCleared() {
        super.onCleared()
        refreshJob?.cancel()
    }

    companion object {
        /** «Курс центробанка» — пункт после всех источников */
        val CB_MODE = CurrencyRepository.SOURCES.size + 1
        // rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
        // script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
        private const val CB_SERVER = "https://rates.fixxe.app/cb/"
        /** Курсы обновляются раз в сутки, чаще раза в 10 секунд дёргать API незачем. */
        private const val MIN_FETCH_INTERVAL_MS = 10_000L
        /** Принудительный запрос — не чаще раза в 2 с (FORCE_GAP в web/app.js) */
        private const val FORCE_GAP_MS = 2_000L
        /** Сколько висит сообщение «поправка сброшена». */
        private const val RESET_NOTICE_MS = 8_000L
        /** Тег строки в logcat, по которой smoke-тест считает запросы к источникам. */
        const val FETCH_TAG = "FIXXE_FETCH"
        fun currencyName(code: String) = NAMES[code] ?: code
        /** Название для показа рядом с кодом: пусто, если названия нет
         *  и вышел бы дубль вида «BTC  BTC». */
        fun currencyDisplayName(code: String) = NAMES[code] ?: ""
        fun currencyFlag(code: String) = FLAGS[code] ?: "🌐"
        fun currencySymbol(code: String) = SYMBOLS[code] ?: code

        val SYMBOLS = mapOf(
            "EUR" to "€",  "USD" to "$",  "GBP" to "£",  "JPY" to "¥",
            "CHF" to "Fr", "CAD" to "C$", "AUD" to "A$", "NZD" to "NZ$",
            "CNY" to "¥",  "HKD" to "HK$","SGD" to "S$", "RSD" to "din.",
            "GEL" to "₾",  "ILS" to "₪",  "TJS" to "SM", "RUB" to "₽",
            "UAH" to "₴",  "TRY" to "₺",  "PLN" to "zł", "CZK" to "Kč",
            "HUF" to "Ft", "RON" to "lei","SEK" to "kr", "NOK" to "kr",
            "DKK" to "kr", "ISK" to "kr", "MXN" to "MX$","BRL" to "R$",
            "ARS" to "AR$","KRW" to "₩",  "KPW" to "₩",  "THB" to "฿",
            "IDR" to "Rp",
            "MYR" to "RM", "PHP" to "₱",  "VND" to "₫",  "INR" to "₹",
            "PKR" to "₨",  "EGP" to "E£", "ZAR" to "R",  "NGN" to "₦",
            "SAR" to "SR", "AED" to "AED","QAR" to "QR", "KWD" to "KD",
            "BHD" to "BD", "OMR" to "RO", "JOD" to "JD", "AMD" to "֏",
            "AZN" to "₼",  "KZT" to "₸",  "UZS" to "soʻm","MDL" to "L",
            "BGN" to "лв", "MKD" to "ден","ALL" to "L",  "BYN" to "Br",
            "CLP" to "CL$","COP" to "CO$","PEN" to "S/", "TWD" to "NT$",
            "GHS" to "GH₵","MAD" to "MAD","DZD" to "DA", "TND" to "DT",
            "ETB" to "Br", "TZS" to "TSh","KGS" to "с",  "GEL" to "₾"
        )

        val NAMES = mapOf(
            "EUR" to "Euro", "USD" to "US Dollar", "GBP" to "British Pound",
            "JPY" to "Japanese Yen", "CHF" to "Swiss Franc", "CAD" to "Canadian Dollar",
            "AUD" to "Australian Dollar", "NZD" to "New Zealand Dollar",
            "CNY" to "Chinese Yuan", "HKD" to "Hong Kong Dollar",
            "SGD" to "Singapore Dollar", "RSD" to "Serbian Dinar",
            "GEL" to "Georgian Lari", "ILS" to "Israeli Shekel",
            "TJS" to "Tajikistani Somoni", "RUB" to "Russian Ruble",
            "UAH" to "Ukrainian Hryvnia", "TRY" to "Turkish Lira",
            "PLN" to "Polish Zloty", "CZK" to "Czech Koruna",
            "HUF" to "Hungarian Forint", "RON" to "Romanian Leu",
            "SEK" to "Swedish Krona", "NOK" to "Norwegian Krone",
            "DKK" to "Danish Krone", "ISK" to "Icelandic Krona",
            "MXN" to "Mexican Peso", "BRL" to "Brazilian Real",
            "ARS" to "Argentine Peso", "KRW" to "South Korean Won",
            "KPW" to "North Korean Won",
            "THB" to "Thai Baht", "IDR" to "Indonesian Rupiah",
            "MYR" to "Malaysian Ringgit", "PHP" to "Philippine Peso",
            "VND" to "Vietnamese Dong", "INR" to "Indian Rupee",
            "PKR" to "Pakistani Rupee", "EGP" to "Egyptian Pound",
            "ZAR" to "South African Rand", "NGN" to "Nigerian Naira",
            "SAR" to "Saudi Riyal", "AED" to "UAE Dirham",
            "QAR" to "Qatari Riyal", "KWD" to "Kuwaiti Dinar",
            "BHD" to "Bahraini Dinar", "OMR" to "Omani Rial",
            "JOD" to "Jordanian Dinar", "AMD" to "Armenian Dram",
            "AZN" to "Azerbaijani Manat", "KZT" to "Kazakhstani Tenge",
            "UZS" to "Uzbekistani Som", "MDL" to "Moldovan Leu",
            "BGN" to "Bulgarian Lev", "MKD" to "North Macedonian Denar",
            "ALL" to "Albanian Lek", "BYN" to "Belarusian Ruble",
            "CLP" to "Chilean Peso", "COP" to "Colombian Peso",
            "PEN" to "Peruvian Sol", "TWD" to "Taiwan Dollar",
            "GHS" to "Ghanaian Cedi", "MAD" to "Moroccan Dirham",
            "DZD" to "Algerian Dinar", "TND" to "Tunisian Dinar",
            "ETB" to "Ethiopian Birr", "TZS" to "Tanzanian Shilling",
            "KGS" to "Kyrgyz Som", "AFN" to "Afghan Afghani"
        )

        // всего 271 флагов: 68 вручную + 203 выведено из кода валюты
        val FLAGS = mapOf(
            "ADP" to "🇦🇩", "AED" to "🇦🇪", "AFA" to "🇦🇫", "AFN" to "🇦🇫", "ALK" to "🇦🇱",
            "ALL" to "🇦🇱", "AMD" to "🇦🇲", "AOA" to "🇦🇴", "AOK" to "🇦🇴", "AON" to "🇦🇴",
            "AOR" to "🇦🇴", "ARA" to "🇦🇷", "ARL" to "🇦🇷", "ARM" to "🇦🇷", "ARP" to "🇦🇷",
            "ARS" to "🇦🇷", "ATS" to "🇦🇹", "AUD" to "🇦🇺", "AWG" to "🇦🇼", "AZM" to "🇦🇿",
            "AZN" to "🇦🇿", "BAD" to "🇧🇦", "BAM" to "🇧🇦", "BAN" to "🇧🇦", "BBD" to "🇧🇧",
            "BDT" to "🇧🇩", "BEC" to "🇧🇪", "BEF" to "🇧🇪", "BEL" to "🇧🇪", "BGL" to "🇧🇬",
            "BGM" to "🇧🇬", "BGN" to "🇧🇬", "BGO" to "🇧🇬", "BHD" to "🇧🇭", "BIF" to "🇧🇮",
            "BMD" to "🇧🇲", "BND" to "🇧🇳", "BOB" to "🇧🇴", "BOL" to "🇧🇴", "BOP" to "🇧🇴",
            "BOV" to "🇧🇴", "BRB" to "🇧🇷", "BRC" to "🇧🇷", "BRE" to "🇧🇷", "BRL" to "🇧🇷",
            "BRN" to "🇧🇷", "BRR" to "🇧🇷", "BRZ" to "🇧🇷", "BSD" to "🇧🇸", "BTN" to "🇧🇹",
            "BWP" to "🇧🇼", "BYB" to "🇧🇾", "BYN" to "🇧🇾", "BYR" to "🇧🇾", "BZD" to "🇧🇿",
            "CAD" to "🇨🇦", "CDF" to "🇨🇩", "CHE" to "🇨🇭", "CHF" to "🇨🇭", "CHW" to "🇨🇭",
            "CLE" to "🇨🇱", "CLF" to "🇨🇱", "CLP" to "🇨🇱", "CNH" to "🇨🇳", "CNX" to "🇨🇳",
            "CNY" to "🇨🇳", "COP" to "🇨🇴", "COU" to "🇨🇴", "CRC" to "🇨🇷", "CUC" to "🇨🇺",
            "CUP" to "🇨🇺", "CVE" to "🇨🇻", "CYP" to "🇨🇾", "CZK" to "🇨🇿", "DEM" to "🇩🇪",
            "DJF" to "🇩🇯", "DKK" to "🇩🇰", "DOP" to "🇩🇴", "DZD" to "🇩🇿", "ECS" to "🇪🇨",
            "ECV" to "🇪🇨", "EEK" to "🇪🇪", "EGP" to "🇪🇬", "ERN" to "🇪🇷", "ESA" to "🇪🇸",
            "ESB" to "🇪🇸", "ESP" to "🇪🇸", "ETB" to "🇪🇹", "EUR" to "🇪🇺", "FIM" to "🇫🇮",
            "FJD" to "🇫🇯", "FKP" to "🇫🇰", "FRF" to "🇫🇷", "GBP" to "🇬🇧", "GEK" to "🇬🇪",
            "GEL" to "🇬🇪", "GHC" to "🇬🇭", "GHS" to "🇬🇭", "GIP" to "🇬🇮", "GMD" to "🇬🇲",
            "GNF" to "🇬🇳", "GNS" to "🇬🇳", "GQE" to "🇬🇶", "GRD" to "🇬🇷", "GTQ" to "🇬🇹",
            "GWE" to "🇬🇼", "GWP" to "🇬🇼", "GYD" to "🇬🇾", "HKD" to "🇭🇰", "HNL" to "🇭🇳",
            "HRD" to "🇭🇷", "HRK" to "🇭🇷", "HTG" to "🇭🇹", "HUF" to "🇭🇺", "IDR" to "🇮🇩",
            "IEP" to "🇮🇪", "ILP" to "🇮🇱", "ILR" to "🇮🇱", "ILS" to "🇮🇱", "INR" to "🇮🇳",
            "IQD" to "🇮🇶", "IRR" to "🇮🇷", "ISJ" to "🇮🇸", "ISK" to "🇮🇸", "ITL" to "🇮🇹",
            "JMD" to "🇯🇲", "JOD" to "🇯🇴", "JPY" to "🇯🇵", "KES" to "🇰🇪", "KGS" to "🇰🇬",
            "KHR" to "🇰🇭", "KMF" to "🇰🇲", "KPW" to "🇰🇵", "KRH" to "🇰🇷", "KRO" to "🇰🇷",
            "KRW" to "🇰🇷", "KWD" to "🇰🇼", "KYD" to "🇰🇾", "KZT" to "🇰🇿", "LAK" to "🇱🇦",
            "LBP" to "🇱🇧", "LKR" to "🇱🇰", "LRD" to "🇱🇷", "LSL" to "🇱🇸", "LSM" to "🇱🇸",
            "LTL" to "🇱🇹", "LTT" to "🇱🇹", "LUC" to "🇱🇺", "LUF" to "🇱🇺", "LUL" to "🇱🇺",
            "LVL" to "🇱🇻", "LVR" to "🇱🇻", "LYD" to "🇱🇾", "MAD" to "🇲🇦", "MAF" to "🇲🇦",
            "MCF" to "🇲🇨", "MDC" to "🇲🇩", "MDL" to "🇲🇩", "MGA" to "🇲🇬", "MGF" to "🇲🇬",
            "MKD" to "🇲🇰", "MKN" to "🇲🇰", "MLF" to "🇲🇱", "MMK" to "🇲🇲", "MNT" to "🇲🇳",
            "MOP" to "🇲🇴", "MRO" to "🇲🇷", "MRU" to "🇲🇷", "MTL" to "🇲🇹", "MTP" to "🇲🇹",
            "MUR" to "🇲🇺", "MVP" to "🇲🇻", "MVR" to "🇲🇻", "MWK" to "🇲🇼", "MXN" to "🇲🇽",
            "MXP" to "🇲🇽", "MXV" to "🇲🇽", "MYR" to "🇲🇾", "MZE" to "🇲🇿", "MZM" to "🇲🇿",
            "MZN" to "🇲🇿", "NAD" to "🇳🇦", "NGN" to "🇳🇬", "NIC" to "🇳🇮", "NIO" to "🇳🇮",
            "NLG" to "🇳🇱", "NOK" to "🇳🇴", "NPR" to "🇳🇵", "NZD" to "🇳🇿", "OMR" to "🇴🇲",
            "PAB" to "🇵🇦", "PEI" to "🇵🇪", "PEN" to "🇵🇪", "PES" to "🇵🇪", "PGK" to "🇵🇬",
            "PHP" to "🇵🇭", "PKR" to "🇵🇰", "PLN" to "🇵🇱", "PLZ" to "🇵🇱", "PTE" to "🇵🇹",
            "PYG" to "🇵🇾", "QAR" to "🇶🇦", "ROL" to "🇷🇴", "RON" to "🇷🇴", "RSD" to "🇷🇸",
            "RUB" to "🇷🇺", "RUR" to "🇷🇺", "RWF" to "🇷🇼", "SAR" to "🇸🇦", "SBD" to "🇸🇧",
            "SCR" to "🇸🇨", "SDD" to "🇸🇩", "SDG" to "🇸🇩", "SDP" to "🇸🇩", "SEK" to "🇸🇪",
            "SGD" to "🇸🇬", "SHP" to "🇸🇭", "SIT" to "🇸🇮", "SKK" to "🇸🇰", "SLE" to "🇸🇱",
            "SLL" to "🇸🇱", "SOS" to "🇸🇴", "SRD" to "🇸🇷", "SRG" to "🇸🇷", "SSP" to "🇸🇸",
            "STD" to "🇸🇹", "STN" to "🇸🇹", "SVC" to "🇸🇻", "SYP" to "🇸🇾", "SZL" to "🇸🇿",
            "THB" to "🇹🇭", "TJR" to "🇹🇯", "TJS" to "🇹🇯", "TMM" to "🇹🇲", "TMT" to "🇹🇲",
            "TND" to "🇹🇳", "TOP" to "🇹🇴", "TRL" to "🇹🇷", "TRY" to "🇹🇷", "TTD" to "🇹🇹",
            "TWD" to "🇹🇼", "TZS" to "🇹🇿", "UAH" to "🇺🇦", "UAK" to "🇺🇦", "UGS" to "🇺🇬",
            "UGX" to "🇺🇬", "USD" to "🇺🇸", "USN" to "🇺🇸", "USS" to "🇺🇸", "UYI" to "🇺🇾",
            "UYP" to "🇺🇾", "UYU" to "🇺🇾", "UYW" to "🇺🇾", "UZS" to "🇺🇿", "VEB" to "🇻🇪",
            "VED" to "🇻🇪", "VEF" to "🇻🇪", "VES" to "🇻🇪", "VND" to "🇻🇳", "VNN" to "🇻🇳",
            "VUV" to "🇻🇺", "WST" to "🇼🇸", "YER" to "🇾🇪", "ZAL" to "🇿🇦", "ZAR" to "🇿🇦",
            "ZMK" to "🇿🇲", "ZMW" to "🇿🇲", "ZWD" to "🇿🇼", "ZWG" to "🇿🇼", "ZWL" to "🇿🇼",
            "ZWR" to "🇿🇼"
        )
    }
}
