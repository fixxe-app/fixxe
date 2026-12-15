package com.example.currencyconverter.widget

import com.example.currencyconverter.ui.AmountFormat
import com.example.currencyconverter.ui.CbUi
import java.util.Locale

/** Настройка одного виджета: свои валюты (null — первые из списка приложения), сумма
 *  и источник курсов (null — как в приложении, см. WidgetSource). */
data class WidgetConfig(val codes: List<String>? = null, val amount: Double = 1.0, val source: String? = null)

data class WidgetRow(val code: String, val flag: String, val amount: String,
                     /** в режиме ЦБ валюты нет в листе банка — сумма по рыночному курсу */
                     val market: Boolean)

/** Что показать в строке статуса. Тексты — у отрисовки, на языке приложения. */
sealed class WidgetStatus {
    /** Курсов ещё нет: приложение ни разу их не загрузило */
    object NoData : WidgetStatus()
    data class Market(val at: Long, val source: String) : WidgetStatus()
    /** Кэшу больше суток — предупредить не только цветом */
    data class Stale(val at: Long, val source: String) : WidgetStatus()
    data class Cb(val cb: CbUi, val current: Boolean) : WidgetStatus()
}

data class WidgetModel(
    val rows: List<WidgetRow>,
    /** Курс первой валюты ко второй и обратно: «1 EUR = 117.17 RSD» */
    val rate: String,
    val inverse: String,
    val status: WidgetStatus,
    /** ExchangeRate-API требует своей подписи со ссылкой (условие бесплатного тарифа) */
    val erApi: Boolean,
    /** сумма 1: прямой курс и так виден крупно, малому виду нужен обратный */
    val unit: Boolean = true,
)

/** Курсы из кэша приложения → содержимое виджета. Без Android: проверяется тестами. */
object WidgetModelBuilder {
    const val STALE_MS = 24 * 60 * 60 * 1000L
    /** Лист ЦБ, подтверждённый сервером, считаем действующим один цикл обновления
     *  (4 ч + запас): в праздник нового листа нет, а прежний остаётся в силе */
    const val CB_CONFIRM_MS = 5 * 60 * 60 * 1000L

    fun build(
        rates: Map<String, Double>?, source: String, at: Long, cb: CbUi?,
        appCodes: List<String>, cfg: WidgetConfig,
        decimals: Int, grouping: Int, roundUp: Boolean, now: Long,
        /** действует ли лист ЦБ сейчас — по расписанию банка, считает отрисовка */
        cbCurrent: (CbUi) -> Boolean = { it.current },
        flag: (String) -> String = { "" },
    ): WidgetModel {
        if (rates.isNullOrEmpty() || at <= 0L)
            return WidgetModel(emptyList(), "", "", WidgetStatus.NoData, false)
        // валюты без курса у этого источника пропускаем, как строки на экране приложения; своих
        // меньше двух (одну удалили из приложения) — добираем из списка приложения
        val avail = { c: String? -> c != null && (rates[c] ?: 0.0) > 0.0 }
        val codes = cfg.codes.orEmpty().filter(avail).map { it!! }.distinct().toMutableList()
        if (codes.size < 2) appCodes.filter { avail(it) && it !in codes }.forEach { codes.add(it) }
        val base = codes.firstOrNull()
        // 0, отрицательная или огромная сумма из настройки — 1
        val amount = if (cfg.amount > 0 && cfg.amount < 1e12) cfg.amount else 1.0
        val rows = if (base == null) emptyList() else codes.mapIndexed { i, c ->
            val v = amount * rates.getValue(c) / rates.getValue(base)
            // от суммы 1 пересчёт — это и есть курс: точность курса, а не округление сумм
            // курс мельче 6 знаков (крипта) дал бы «0.000000» — тогда как сумму, с нужными знаками
            val text = if (amount == 1.0 && i > 0 && fmtRate(v).toDouble() > 0) AmountFormat.groupDigits(fmtRate(v), grouping)
                       else AmountFormat.format(v, decimals, grouping, roundUp)
            WidgetRow(c, flag(c), text, cb != null && c in cb.market)
        }
        val second = codes.getOrNull(1)
        val rate = if (base != null && second != null) "1 $base = ${fmtRate(rates.getValue(second) / rates.getValue(base))} $second" else ""
        val inverse = if (base != null && second != null) "1 $second = ${fmtRate(rates.getValue(base) / rates.getValue(second))} $base" else ""
        val status = when {
            cb != null -> WidgetStatus.Cb(cb, cbCurrent(cb))
            now - at > STALE_MS -> WidgetStatus.Stale(at, source)
            else -> WidgetStatus.Market(at, source)
        }
        return WidgetModel(rows, rate, inverse, status, cb == null && source == "ExchangeRate-API", amount == 1.0)
    }

    /** Курс с точностью по величине — как подписи курса в строках приложения */
    fun fmtRate(rate: Double): String = when {
        rate >= 10000 -> String.format(Locale.ROOT, "%.0f", rate)
        rate >= 100   -> String.format(Locale.ROOT, "%.2f", rate)
        rate >= 1     -> String.format(Locale.ROOT, "%.4f", rate)
        else          -> String.format(Locale.ROOT, "%.6f", rate)
    }

    /** Короткое имя источника для строки статуса (как в шапке приложения);
     *  дефис неразрывный, чтобы имя не переносилось по нему. */
    fun shortSource(name: String) = when (name) {
        "FXRatesAPI"        -> "FXR‑API"
        "ExchangeRate-API"  -> "ER‑API"
        "Frankfurter (ECB)" -> "Fra.ECB"
        else                -> name
    }
}
