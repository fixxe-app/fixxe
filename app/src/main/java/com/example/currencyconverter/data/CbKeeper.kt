package com.example.currencyconverter.data

import com.google.gson.Gson
import java.util.Date

/**
 * Курс ЦБ меняется раз в день: пока запомненный лист действует, источники не
 * трогаем вовсе. Новый запрос — когда по расписанию банка пора выйти следующему
 * листу, или запомненному больше 12 часов; после неудачи — растущая пауза.
 * Тот же порядок, что cbList в web/app.js. get/put — настройки приложения, в тестах Map.
 */
class CbKeeper(
    private val get: (String) -> String?,
    private val put: (String, String) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class Cache(val list: CbRates.CbList, val at: Long)
    private class Try(val n: Int, val at: Long)
    private val gson = Gson()

    private fun <T> read(key: String, cls: Class<T>): T? =
        try { get(key)?.let { gson.fromJson(it, cls) } } catch (_: Exception) { null }

    /** Лист банка: запомненный или свежий. load(now) — сам запрос к источникам. */
    fun list(bank: CbRates.Bank, load: (Date) -> CbRates.CbList): CbRates.CbList {
        val now = clock()
        val key = "cb_cache_" + bank.id
        val tryKey = "cb_try_" + bank.id
        val c = read(key, Cache::class.java)
        val age = c?.let { now - it.at } ?: Long.MAX_VALUE
        // по расписанию лист ещё действует, или сервер недавно подтвердил, что новее нет (праздник)
        if (c != null && age < KEEP_MS &&
            (CbRates.isCurrent(bank, c.list, Date(now)) || (c.list.current && age < 3600_000L))) return c.list
        // счётчик неудач — на диске по банку: перезапуск процесса и поворот экрана его не сбрасывают
        val tr = read(tryKey, Try::class.java) ?: Try(0, 0L)
        if (!mayTry(tr.n, tr.at, c != null, now)) return c?.let { kept(bank, it, now) } ?: throw IllegalStateException("backoff")
        // попытку пишем до запроса: процесс, убитый посреди запроса, тоже её отсчитает
        put(tryKey, gson.toJson(Try(tr.n, now)))
        return try {
            val list = load(Date(now))
            put(tryKey, gson.toJson(Try(if (list.current) 0 else tr.n + 1, now)))
            put(key, gson.toJson(Cache(list, if (list.current || c == null) now else c.at)))
            list
        } catch (e: Exception) {
            put(tryKey, gson.toJson(Try(tr.n + 1, now)))
            c?.let { kept(bank, it, now) } ?: throw e
        }
    }

    /** Обновить не вышло — запомненный лист, но «действует» считаем заново: отметка при нём
     *  с прошлой загрузки. Подтверждённый недавно действует и без расписания (праздник). */
    private fun kept(bank: CbRates.Bank, c: Cache, now: Long): CbRates.CbList =
        c.list.copy(current = CbRates.isCurrent(bank, c.list, Date(now)) || (c.list.current && now - c.at < CONFIRM_MS))

    companion object {
        private const val CONFIRM_MS = 3 * 3600_000L
        const val KEEP_MS = 12 * 3600_000L
        /** С запомненным листом — не чаще раза в минуту даже без неудач */
        const val MIN_MS = 60_000L
        private val BACKOFF_MIN = longArrayOf(2, 5, 15, 30)

        /** Сколько ждать после попытки: n неудач подряд, есть ли запомненный лист */
        fun wait(n: Int, hasCache: Boolean): Long = when {
            n > 0 -> BACKOFF_MIN[minOf(n, BACKOFF_MIN.size) - 1] * 60_000L
            hasCache -> MIN_MS
            else -> 0L
        }

        /** Часы перевели назад (попытка «в будущем») — не запираем банк до того времени. */
        fun mayTry(n: Int, at: Long, hasCache: Boolean, now: Long): Boolean {
            val d = now - at
            return d < 0 || d >= wait(n, hasCache)
        }
    }
}
