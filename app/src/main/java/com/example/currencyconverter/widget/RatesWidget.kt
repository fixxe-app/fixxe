package com.example.currencyconverter.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews
import com.example.currencyconverter.R
import com.example.currencyconverter.data.CbRates
import com.example.currencyconverter.data.RatesFetcher
import com.example.currencyconverter.ui.CbPicker
import com.example.currencyconverter.ui.CbUi
import com.example.currencyconverter.ui.CurrencyViewModel
import com.google.gson.Gson
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Виджет «Мои валюты». Рисует кэш курсов приложения или, если в настройке виджета выбран
 * свой источник, — его кэш (WidgetRates); свежие курсы приносят приложение и WidgetWorker.
 */
class RatesWidget : AppWidgetProvider() {

    override fun onEnabled(context: Context) = WidgetWorker.schedule(context)

    override fun onDisabled(context: Context) = WidgetWorker.cancel(context)

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        // язык, часовой пояс, время: подписи и «сегодня» на виджете зависят от них
        if (intent.action in REDRAW_ACTIONS) updateAll(context)
        // нажали на строку статуса: обновить сейчас, не открывая приложение
        if (intent.action == ACTION_REFRESH) {
            // нажатие обновляет источник этого виджета, остальные не трогает
            val id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)
            val keys = if (id == AppWidgetManager.INVALID_APPWIDGET_ID) sources(context) else setOf(source(context, WidgetPrefs.load(context, id)))
            refreshing.addAll(keys.map { it ?: "" })
            updateAll(context)
            refreshAsync(context, TAP_FRESH_MS, keys)
        }
    }

    /** Системный таймер (updatePeriodMillis) и добавление виджета. Таймер — второй путь
     *  обновления: на прошивках, где фоновые задачи без разрешения не запускаются
     *  (Honor, Huawei, Xiaomi…), он всё равно перерисует время и принесёт курсы старше 4 ч. */
    override fun onUpdate(context: Context, mgr: AppWidgetManager, ids: IntArray) {
        WidgetWorker.schedule(context)   // UPDATE: срок следующего запуска не сдвигает
        ids.forEach { render(context, mgr, it) }
        val now = System.currentTimeMillis()
        val due = sources(context).filter { now - (rates(context, it)?.at ?: 0L) !in 0 until WidgetWorker.PERIOD_MS }
        if (due.isNotEmpty()) refreshAsync(context, WidgetWorker.PERIOD_MS, due)
    }

    /** Запрос из приёмника: goAsync даёт ему дожить до ответа (у фоновой рассылки — до минуты) */
    private fun refreshAsync(context: Context, freshMs: Long, keys: Collection<String?>) {
        val app = context.applicationContext
        val pending = goAsync()
        CoroutineScope(Dispatchers.IO).launch {
            try { withTimeoutOrNull(REFRESH_TIMEOUT_MS) { WidgetWorker.refresh(app, freshMs, keys) } }
            catch (_: Exception) { }
            finally { refreshing.removeAll(keys.map { it ?: "" }.toSet()); updateAll(app); pending.finish() }
        }
    }

    override fun onAppWidgetOptionsChanged(context: Context, mgr: AppWidgetManager, id: Int, options: Bundle) =
        render(context, mgr, id)

    override fun onDeleted(context: Context, ids: IntArray) {
        ids.forEach { WidgetPrefs.remove(context, it) }
        WidgetRates.prune(context, sources(context))
    }

    companion object {
        private val REDRAW_ACTIONS = setOf(Intent.ACTION_LOCALE_CHANGED, Intent.ACTION_TIMEZONE_CHANGED, Intent.ACTION_TIME_CHANGED)
        private const val ACTION_REFRESH = "com.karpinity.fixxe.widget.REFRESH"
        /** нажатие подряд не дёргает источник чаще раза в минуту */
        private const val TAP_FRESH_MS = 60_000L
        private const val REFRESH_TIMEOUT_MS = 25_000L
        /** источники, по которым идёт запрос по нажатию, — у их виджетов в строке статуса «Загрузка…» */
        private val refreshing: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

        private fun refreshBroadcast(context: Context, id: Int) =
            Intent(context, RatesWidget::class.java).setAction(ACTION_REFRESH).putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)

        /** свой код у каждого виджета: иначе система сочтёт намерения одним и оставит номер последнего */
        private fun refreshIntent(context: Context, id: Int): PendingIntent = PendingIntent.getBroadcast(context, 1000 + id,
            refreshBroadcast(context, id), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

        /** Настройку виджета сменили: нарисовать и, если у источника курсов ещё нет или они старые, загрузить */
        fun configured(context: Context, id: Int) {
            WidgetRates.prune(context, sources(context))
            val at = rates(context, source(context, WidgetPrefs.load(context, id)))?.at ?: 0L
            if (System.currentTimeMillis() - at in 0 until WidgetWorker.PERIOD_MS)
                AppWidgetManager.getInstance(context)?.let { render(context, it, id) }
            else context.sendBroadcast(refreshBroadcast(context, id))
            WidgetWorker.schedule(context)
        }

        /** Источник виджета из настройки (null — как в приложении) */
        private fun source(context: Context, cfg: WidgetConfig): String? =
            if (cfg.source == null) null else WidgetSource.normalize(cfg.source, RatesFetcher(context).cbBanks.map { it.id })

        /** Источники всех виджетов на экране */
        fun sources(context: Context): Set<String?> = ids(context).map { source(context, WidgetPrefs.load(context, it)) }.toSet()

        /** Курсы источника: кэш приложения или свой */
        fun rates(context: Context, key: String?): SourceRates? {
            val f = RatesFetcher(context)
            return WidgetSource.pick(key, f.sourceMode(), f.cached(), key?.let { WidgetRates.load(context, it) })
        }

        fun ids(context: Context): IntArray =
            AppWidgetManager.getInstance(context)?.getAppWidgetIds(ComponentName(context, RatesWidget::class.java)) ?: IntArray(0)

        /** Перерисовать все виджеты — после новых курсов или смены настроек в приложении. */
        fun updateAll(context: Context) {
            val app = context.applicationContext   // не Activity: у неё своя тема и язык AppCompat
            val mgr = AppWidgetManager.getInstance(app) ?: return
            val ids = ids(app)
            if (ids.isEmpty()) return   // виджета нет — и фоновых задач не ставим
            ids.forEach { render(app, mgr, it) }
            WidgetWorker.scheduleRedraw(app)
        }

        fun render(context: Context, mgr: AppWidgetManager, id: Int) {
            val app = context.applicationContext
            val ctx = localized(app)
            val views = try {
                val cfg = WidgetPrefs.load(app, id)
                val key = source(app, cfg)
                val model = model(app, cfg, rates(app, key))
                val st = Tap(id, key, (key ?: "") in refreshing)
                val fs = app.resources.configuration.fontScale.coerceAtLeast(1f)
                if (Build.VERSION.SDK_INT >= 31) {
                    RemoteViews(mapOf(SizeF(0f, 0f) to small(ctx, model, st)) +
                        (3..6).associate { n -> SizeF(WidgetLayout.LIST_MIN_W, WidgetLayout.minHeight(n, fs)) to list(ctx, model, n, st) })
                } else {
                    // до Android 12: размер из настроек виджета; в портрете ширина — min, высота — max
                    val o = mgr.getAppWidgetOptions(id)
                    val w = o.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 110).toFloat()
                    val h = o.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 110).toFloat()
                    val n = WidgetLayout.rows(w, h, fs)
                    if (n == 0) small(ctx, model, st) else list(ctx, model, n, st)
                }
            } catch (e: Exception) {
                // битые данные не должны оставить виджет без перерисовки
                small(ctx, WidgetModel(emptyList(), "", "", WidgetStatus.NoData, false), Tap(id, null, false))
            }
            mgr.updateAppWidget(id, views)
        }

        /** Содержимое из курсов источника и настройки этого виджета. */
        fun model(context: Context, cfg: WidgetConfig, r: SourceRates?): WidgetModel {
            val p = context.getSharedPreferences(RatesFetcher.PREFS, Context.MODE_PRIVATE)
            val at = r?.at ?: 0L
            val appCodes = p.getString("currencies", null)?.split(",") ?: CurrencyViewModel.DEFAULT_CODES
            return WidgetModelBuilder.build(
                r?.rates, r?.source ?: "", at, r?.cb, appCodes, cfg,
                p.getInt("decimal_places", 0), p.getInt("grouping", 0), p.getBoolean("round_up", true),
                System.currentTimeMillis(), cbCurrent = { cbCurrent(context, it, at) },
                flag = { CurrencyViewModel.currencyFlag(it) })
        }

        /** Лист ЦБ действует: сервер подтвердил его при загрузке, и по расписанию банка следующий
         *  ещё не вышел — либо подтверждение свежее одного цикла обновления (праздник: нового не будет) */
        private fun cbCurrent(context: Context, cb: CbUi, at: Long): Boolean {
            if (!cb.current) return false
            if (System.currentTimeMillis() - at < WidgetModelBuilder.CB_CONFIRM_MS) return true
            val bank = RatesFetcher(context).cbBanks.firstOrNull { it.id == cb.id } ?: return true
            return CbRates.isCurrent(bank, CbRates.CbList(cb.date, cb.raw, cb.inv), Date())
        }

        /** Тексты — на языке приложения. С Android 13 язык приложения система сама даёт
         *  контексту процесса; раньше — тег, который оставило приложение (пусто — системный). */
        fun localized(context: Context): Context {
            if (Build.VERSION.SDK_INT >= 33) return context
            val tag = context.getSharedPreferences(RatesFetcher.PREFS, Context.MODE_PRIVATE).getString("ui_lang", null)
            if (tag.isNullOrEmpty()) return context
            val conf = Configuration(context.resources.configuration)
            conf.setLocale(Locale.forLanguageTag(tag))
            return context.createConfigurationContext(conf)
        }

        /** Как значок на рабочем столе: открытое приложение выходит вперёд, а не создаётся заново */
        private fun openApp(context: Context): PendingIntent {
            val i = context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?: Intent(context, com.example.currencyconverter.MainActivity::class.java)
            return PendingIntent.getActivity(context, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }

        /** Строка статуса: чей это виджет, его источник и идёт ли запрос */
        private class Tap(val id: Int, val source: String?, val loading: Boolean)

        private fun small(ctx: Context, m: WidgetModel, tap: Tap): RemoteViews {
            val v = RemoteViews(ctx.packageName, R.layout.widget_small)
            v.setOnClickPendingIntent(android.R.id.background, openApp(ctx))
            val a = m.rows.getOrNull(0); val b = m.rows.getOrNull(1)
            v.setTextViewText(R.id.w_head, a?.let { "${it.flag} ${it.amount} ${it.code}".trim() } ?: "FIXXE")
            v.setTextViewText(R.id.w_main, b?.let { "${it.amount} ${it.code}" + if (it.market) " *" else "" } ?: "")
            // при сумме 1 прямой курс уже виден крупно — показываем обратный
            v.setTextViewText(R.id.w_rate, if (m.unit) m.inverse else m.rate)
            status(ctx, v, m, tap, short = true)
            return v
        }

        private fun list(ctx: Context, m: WidgetModel, rows: Int, tap: Tap): RemoteViews {
            val v = RemoteViews(ctx.packageName, R.layout.widget_list)
            v.setOnClickPendingIntent(android.R.id.background, openApp(ctx))
            for (i in 0 until 6) {
                val r = m.rows.getOrNull(i)
                v.setViewVisibility(ROW[i], if (r != null && i < rows) View.VISIBLE else View.GONE)
                if (r == null) continue
                v.setTextViewText(CODE[i], "${r.flag} ${r.code}".trim() + if (r.market) " *" else "")
                v.setTextViewText(AMT[i], r.amount)
            }
            status(ctx, v, m, tap, short = false)
            return v
        }

        /** Строка статуса — те же правила, что в шапке приложения: время и источник, у курса ЦБ —
         *  банк и дата; устаревшее и недействующее — со знаком ⚠ и своим цветом. В малом виде
         *  коротко, чтобы время и источник не обрезались. Подпись ER-API — своей строкой. */
        private fun status(ctx: Context, v: RemoteViews, m: WidgetModel, tap: Tap, short: Boolean) {
            val s = m.status
            val src = { name: String -> if (m.erApi) "" else WidgetModelBuilder.shortSource(name) }
            val join = { parts: List<String> -> parts.filter { it.isNotEmpty() }.joinToString(" · ") }
            var text = when (s) {
                // свой источник приложение не загрузит — поможет только нажатие на эту строку
                is WidgetStatus.NoData -> ctx.getString(if (tap.source == null) R.string.widget_no_data else R.string.refresh)
                is WidgetStatus.Stale -> if (short) "⚠ " + join(listOf(time(ctx, s.at), src(s.source)))
                    else ctx.getString(R.string.rates_stale, time(ctx, s.at), src(s.source)).trimEnd().removeSuffix("·").trimEnd()
                is WidgetStatus.Market -> join((if (short) emptyList() else listOf(ctx.getString(R.string.market_rate))) +
                    listOf(time(ctx, s.at), src(s.source)))
                is WidgetStatus.Cb -> {
                    val name = cbShort(ctx, s.cb); val period = cbPeriod(ctx, s.cb)
                    if (s.current) ctx.getString(R.string.cb_rate_on, name, period)
                    else if (short) "⚠ " + ctx.getString(R.string.cb_rate_on, name, period)
                    else ctx.getString(R.string.cb_rate_old, name, period)
                }
            }
            if (!short && s is WidgetStatus.Cb && m.rows.any { it.market })
                text += " · * " + ctx.getString(R.string.cb_market_note, s.cb.short)
            val warn = !tap.loading && (s is WidgetStatus.Stale || (s is WidgetStatus.Cb && !s.current))
            if (tap.loading) text = ctx.getString(R.string.loading)
            // перенос не должен начинать строку с «·» или «↻»; ↻ — строка обновляет курсы по нажатию
            text = text.replace(" · ", " · ") + "\u00A0↻"
            v.setTextViewText(if (warn) R.id.w_status_warn else R.id.w_status, text)
            for (id in intArrayOf(R.id.w_status, R.id.w_status_warn)) {
                v.setOnClickPendingIntent(id, refreshIntent(ctx, tap.id))
                v.setContentDescription(id, text.removeSuffix("\u00A0↻").trimEnd('.') + ". " + ctx.getString(R.string.refresh))
            }
            v.setViewVisibility(R.id.w_status, if (warn) View.GONE else View.VISIBLE)
            v.setViewVisibility(R.id.w_status_warn, if (warn) View.VISIBLE else View.GONE)
            v.setViewVisibility(R.id.w_attr, if (m.erApi) View.VISIBLE else View.GONE)
            // ExchangeRate-API: подпись ведёт на их сайт — условие бесплатного тарифа
            if (m.erApi) v.setOnClickPendingIntent(R.id.w_attr, PendingIntent.getActivity(ctx, 1,
                Intent(Intent.ACTION_VIEW, Uri.parse("https://www.exchangerate-api.com")), PendingIntent.FLAG_IMMUTABLE))
        }

        /** «TCMB (покупка)» — вариант курса, как в шапке приложения */
        private fun cbShort(ctx: Context, cb: CbUi): String =
            RatesFetcher(ctx).cbBanks.firstOrNull { it.id == cb.id }?.let { CbPicker.label(ctx, it) } ?: cb.short

        /** Сегодня — только часы, иначе ещё день и месяц (как в шапке приложения) */
        private fun time(ctx: Context, at: Long): String {
            val loc = ctx.resources.configuration.locales[0]
            val now = Calendar.getInstance(); val then = Calendar.getInstance().apply { timeInMillis = at }
            val today = now.get(Calendar.YEAR) == then.get(Calendar.YEAR) && now.get(Calendar.DAY_OF_YEAR) == then.get(Calendar.DAY_OF_YEAR)
            val pattern = if (today) "HH:mm" else android.text.format.DateFormat.getBestDateTimePattern(loc, "dMMM") + " HH:mm"
            return SimpleDateFormat(pattern, loc).format(Date(at))
        }

        /** «8 дек.» у дневного курса, «1 дек. – 31 дек.» у курса на срок */
        private fun cbPeriod(ctx: Context, cb: CbUi): String {
            val bank = RatesFetcher(ctx).cbBanks.firstOrNull { it.id == cb.id }
            val to = bank?.let { CbRates.validTo(it, cb.date) }
            return if (to != null) "${day(ctx, cb.date)} – ${day(ctx, to)}" else day(ctx, cb.date)
        }
        private fun day(ctx: Context, iso: String): String = try {
            val loc = ctx.resources.configuration.locales[0]
            val utc = TimeZone.getTimeZone("UTC")
            SimpleDateFormat(android.text.format.DateFormat.getBestDateTimePattern(loc, "dMMM"), loc).apply { timeZone = utc }
                .format(SimpleDateFormat("yyyy-MM-dd", Locale.ROOT).apply { timeZone = utc }.parse(iso)!!)
        } catch (_: Exception) { iso }

        private val ROW = intArrayOf(R.id.w_row0, R.id.w_row1, R.id.w_row2, R.id.w_row3, R.id.w_row4, R.id.w_row5)
        private val CODE = intArrayOf(R.id.w_code0, R.id.w_code1, R.id.w_code2, R.id.w_code3, R.id.w_code4, R.id.w_code5)
        private val AMT = intArrayOf(R.id.w_amt0, R.id.w_amt1, R.id.w_amt2, R.id.w_amt3, R.id.w_amt4, R.id.w_amt5)
    }
}

/** Какой вид помещается в размер виджета (dp). Строка ~26 dp, поля и статус в 2 строки ~60 dp;
 *  крупный шрифт в системе растит и то и другое. Без Android — проверяется тестами. */
object WidgetLayout {
    /** уже этой ширины — малый вид (пара), шире — список */
    const val LIST_MIN_W = 170f
    private val MIN_H = mapOf(3 to 120f, 4 to 170f, 5 to 200f, 6 to 235f)
    fun minHeight(rows: Int, fontScale: Float) = MIN_H.getValue(rows) * fontScale
    /** 0 — малый вид, иначе сколько строк списка */
    fun rows(widthDp: Float, heightDp: Float, fontScale: Float): Int {
        if (widthDp < LIST_MIN_W) return 0
        return (6 downTo 3).firstOrNull { heightDp >= minHeight(it, fontScale) } ?: 0
    }
}

/** Настройки виджетов — отдельный файл: номера виджетов на другом телефоне другие,
 *  в копии и при переносе его нет (data_extraction_rules, backup_rules). */
object WidgetPrefs {
    private const val FILE = "fixxe_widgets"
    fun load(context: Context, id: Int): WidgetConfig = try {
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).getString("w$id", null)
            ?.let { Gson().fromJson(it, WidgetConfig::class.java) } ?: WidgetConfig()
    } catch (_: Exception) { WidgetConfig() }
    fun save(context: Context, id: Int, cfg: WidgetConfig) =
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit().putString("w$id", Gson().toJson(cfg)).apply()
    fun remove(context: Context, id: Int) =
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit().remove("w$id").apply()
    /** Валюты всех виджетов — их курсы нужны и приложению, и фоновому обновлению */
    fun allCodes(context: Context): Set<String> =
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).all.values.flatMap { v ->
            try { Gson().fromJson(v as String, WidgetConfig::class.java).codes?.filterNotNull() ?: emptyList() } catch (_: Exception) { emptyList() }
        }.toSet()
}
