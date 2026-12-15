package com.example.currencyconverter.widget

import android.content.Context
import com.example.currencyconverter.ui.CbUi
import com.google.gson.Gson

/** Загруженные курсы одного источника: единиц валюты за общую базу */
data class SourceRates(val rates: Map<String, Double>, val source: String, val at: Long, val cb: CbUi? = null)

/**
 * Источник курсов виджета: null — как в приложении, AUTO — рыночный курс,
 * «cb:<банк>» — центробанк. Чистая логика, проверяется тестами.
 */
object WidgetSource {
    const val AUTO = "auto"
    const val CB = "cb:"

    fun bankId(key: String?): String? = key?.takeIf { it.startsWith(CB) }?.removePrefix(CB)

    /** Незнакомое значение или банк, которого в каталоге нет, — как в приложении */
    fun normalize(key: String?, banks: Collection<String>): String? =
        key?.takeIf { it == AUTO || bankId(it) in banks }

    /** Что запрашивать: источник тот же, что выбран в приложении, — обновляем общий кэш, а не второй такой же */
    fun toFetch(key: String?, appMode: Int, cbMode: Int, appBank: String): String? = when {
        key == AUTO && appMode == 0 -> null
        key == CB + appBank && appMode == cbMode -> null
        else -> key
    }

    /** Что показать: свой кэш или кэш приложения, если он того же источника, — что новее */
    fun pick(key: String?, appMode: Int, app: SourceRates?, own: SourceRates?): SourceRates? {
        if (key == null) return app
        val same = app != null && if (key == AUTO) appMode == 0 && !app.source.startsWith(CB) else app.source == key
        return listOfNotNull(app.takeIf { same }, own).maxByOrNull { it.at }
    }
}

/** Курсы виджетов со своим источником — отдельно от кэша приложения, по записи на источник */
object WidgetRates {
    private const val FILE = "fixxe_widget_rates"
    private fun prefs(context: Context) = context.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    fun load(context: Context, key: String): SourceRates? = try {
        prefs(context).getString(key, null)?.let { Gson().fromJson(it, SourceRates::class.java) }?.takeIf { it.rates.isNotEmpty() && it.at > 0 }
    } catch (_: Exception) { null }

    fun save(context: Context, key: String, r: SourceRates) = prefs(context).edit().putString(key, Gson().toJson(r)).apply()

    /** Источники, которых не осталось ни у одного виджета, не храним */
    fun prune(context: Context, used: Set<String?>) {
        val old = prefs(context).all.keys.filter { it !in used }
        if (old.isNotEmpty()) prefs(context).edit().apply { old.forEach { remove(it) } }.apply()
    }
}
