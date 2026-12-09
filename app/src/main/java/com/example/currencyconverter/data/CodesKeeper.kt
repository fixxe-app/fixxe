package com.example.currencyconverter.data

import com.google.gson.Gson
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async

/**
 * Списки кодов по источникам (какая валюта где есть). Меняются редко: держим их
 * сутки на диске, грузим одним запросом на всех желающих, после неудачи пробуем
 * снова не раньше чем через 10 минут — как loadSourceCodes в web/app.js.
 * Без этого каждый холодный старт и поворот экрана тянул пять полных ответов.
 */
class CodesKeeper(
    private val get: (String) -> String?,
    private val put: (String, String) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
    private val fetch: suspend () -> Map<String, Set<String>>,
) {
    private class Saved(val at: Long, val codes: Map<String, List<String>>)
    private val gson = Gson()
    private var loading: Deferred<Map<String, Set<String>>>? = null
    private var triedAt: Long? = null

    /** Списки с диска, если им меньше суток */
    fun cached(): Map<String, Set<String>>? {
        val s = try { get(KEY)?.let { gson.fromJson(it, Saved::class.java) } } catch (_: Exception) { null } ?: return null
        if (clock() - s.at !in 0 until KEEP_MS || s.codes.isEmpty()) return null
        return s.codes.mapValues { it.value.toSet() }
    }

    /** Звать с одного потока (главного): общий запрос хранится в поле без блокировок. */
    suspend fun load(scope: CoroutineScope): Map<String, Set<String>> {
        cached()?.let { return it }
        loading?.let { return it.await() }
        val now = clock()
        if (triedAt?.let { now - it in 0 until RETRY_MS } == true) return emptyMap()
        triedAt = now
        val job = scope.async { try { fetch() } catch (_: Exception) { emptyMap() } }
        loading = job
        try {
            val r = job.await()
            // F.A. — самый полный справочный список: без него набор не запоминаем. Если не
            // ответил другой источник, набор живёт 10 минут, а не сутки: иначе его фильтр пуст весь день
            if ("F.A." in r) {
                val at = if (r.keys.containsAll(NAMES)) clock() else clock() - KEEP_MS + RETRY_MS
                put(KEY, gson.toJson(Saved(at, r.mapValues { it.value.toList() })))
            }
            return r
        } finally { if (loading === job) loading = null }
    }

    companion object {
        const val KEY = "source_codes"
        const val KEEP_MS = 24 * 3600_000L
        const val RETRY_MS = 10 * 60_000L
        val NAMES = setOf("Coinbase", "FXRatesAPI", "ExchangeRate-API", "F.A.", "Frankfurter (ECB)")
    }
}
