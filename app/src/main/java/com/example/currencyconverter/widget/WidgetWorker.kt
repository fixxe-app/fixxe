package com.example.currencyconverter.widget

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import com.example.currencyconverter.data.RatesFetcher
import java.util.Calendar
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope

/**
 * Фоновое обновление курсов для виджета — раз в 4 часа (решение владельца), только
 * пока на рабочем столе есть виджет. Курсы свежее 30 минут не перезапрашивает:
 * их только что принесло приложение. После — перерисовывает виджеты, даже если
 * сети нет: пометка «устарело» должна появиться и без неё.
 */
class WidgetWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {

    override suspend fun doWork(): Result {
        val ctx = applicationContext
        // виджетов не осталось (onDisabled мог не прийти) — задачи снимаем
        if (RatesWidget.ids(ctx).isEmpty()) { cancel(ctx); return Result.success() }
        if (inputData.getBoolean(KEY_REDRAW, false)) { RatesWidget.updateAll(ctx); return Result.success() }
        val failed = !refresh(ctx, FRESH_MS)
        RatesWidget.updateAll(ctx)
        // сеть подвела — ещё попытка через несколько минут, а не через 4 часа
        return if (failed && runAttemptCount < 2) Result.retry() else Result.success()
    }

    companion object {
        /** Запросить и сохранить курсы источников [keys], у которых кэш старше [freshMs]. false — что-то не удалось.
         *  Общая для фоновой задачи, системного таймера виджета и нажатия на строку статуса. */
        suspend fun refresh(context: Context, freshMs: Long, keys: Collection<String?> = RatesWidget.sources(context)): Boolean {
            val f = RatesFetcher(context)
            val now = System.currentTimeMillis()
            val due = keys.filter { now - (RatesWidget.rates(context, it)?.at ?: 0L) !in 0 until freshMs }
                .map { WidgetSource.toFetch(it, f.sourceMode(), RatesFetcher.CB_MODE, f.cbBank().id) }.toSet()
            // разом, а не по очереди: у приёмника на всё меньше полуминуты
            return coroutineScope { due.map { async { fetch(context, f, it) } }.awaitAll().all { it } }
        }

        private suspend fun fetch(context: Context, f: RatesFetcher, key: String?): Boolean {
            val at0 = f.prefs.getLong("cached_at", 0L)
            val mode0 = f.sourceMode()
            val app = f.prefs.getString("currencies", null)?.split(",") ?: emptyList()
            // своя метка: smoke-тест считает запросы приложения по «rates fetch»
            Log.d(TAG, "widget rates fetch " + (key ?: "app"))
            return (if (key == null) f.fetch(app) else f.fetchSource(key, app)).fold(
                onSuccess = { (snap, cb) ->
                    if (key == null) saveIfUnchanged(f, at0, mode0) { f.save(snap.rates, snap.source, cb) }
                    else WidgetRates.save(context, key, SourceRates(snap.rates, snap.source, System.currentTimeMillis(), cb))
                    true
                },
                onFailure = { false })
        }

        /** Пока шёл запрос, приложение могло сохранить свои курсы или сменить источник —
         *  тогда наш ответ уже не нужен: не затираем им более новое и чужое */
        private fun saveIfUnchanged(f: RatesFetcher, at0: Long, mode0: Int, save: () -> Unit) = synchronized(LOCK) {
            if (f.prefs.getLong("cached_at", 0L) == at0 && f.sourceMode() == mode0) save()
        }

        const val TAG = "FIXXE_WIDGET"
        private val LOCK = Any()
        private const val WORK = "fixxe_widget_rates"
        private const val REDRAW_WORK = "fixxe_widget_stale"
        private const val KEY_REDRAW = "redraw"
        private const val FRESH_MS = 30 * 60 * 1000L
        private const val PERIOD_H = 4L
        /** курсы старше этого системный таймер виджета обновляет сам — если фоновую задачу не пустили */
        const val PERIOD_MS = PERIOD_H * 3600_000L

        fun schedule(context: Context) {
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(WORK, ExistingPeriodicWorkPolicy.UPDATE,
                PeriodicWorkRequestBuilder<WidgetWorker>(PERIOD_H, TimeUnit.HOURS).build())
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).run { cancelUniqueWork(WORK); cancelUniqueWork(REDRAW_WORK) }
        }

        /** Перерисовка без сети в ближайший из моментов: кэшу исполнятся сутки («⚠ устарело»)
         *  или наступит полночь (вчерашнее время должно получить дату). */
        fun scheduleRedraw(context: Context) {
            val ats = RatesWidget.sources(context).mapNotNull { RatesWidget.rates(context, it)?.at }
            if (ats.isEmpty()) return
            val now = System.currentTimeMillis()
            val midnight = Calendar.getInstance().apply {
                add(Calendar.DAY_OF_YEAR, 1); set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0)
                set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
            }.timeInMillis
            val stale = ats.map { it + WidgetModelBuilder.STALE_MS }.filter { it > now }.minOrNull()
            val next = if (stale != null) minOf(stale, midnight) else midnight
            WorkManager.getInstance(context).enqueueUniqueWork(REDRAW_WORK, ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequestBuilder<WidgetWorker>().setInitialDelay(next - now + 60_000L, TimeUnit.MILLISECONDS)
                    .setInputData(workDataOf(KEY_REDRAW to true)).build())
        }
    }
}
