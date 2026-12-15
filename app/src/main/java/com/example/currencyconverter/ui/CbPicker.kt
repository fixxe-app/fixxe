package com.example.currencyconverter.ui

import android.app.Activity
import android.content.Context
import android.graphics.Rect
import android.text.Editable
import android.text.SpannableStringBuilder
import android.text.TextWatcher
import android.text.style.ForegroundColorSpan
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.widget.BaseAdapter
import android.widget.EditText
import android.widget.ListView
import android.widget.TextView
import androidx.appcompat.app.AlertDialog
import com.example.currencyconverter.R
import com.example.currencyconverter.data.CbRates
import com.example.currencyconverter.data.CurrencySearch
import java.text.Collator
import java.util.Locale

/** Выбор центробанка — одно окно для настроек приложения и виджета. */
object CbPicker {
    /** «TCMB (покупка)» — у банка с вариантами курса */
    fun label(ctx: Context, b: CbRates.Bank): String {
        val res = when (b.variant ?: return b.short) {
            "buying" -> R.string.cb_variant_buying; "tax" -> R.string.cb_variant_tax
            "informal" -> R.string.cb_variant_informal
            "informal_buy" -> R.string.cb_variant_informal_buy; "informal_sell" -> R.string.cb_variant_informal_sell
            "customs" -> R.string.cb_variant_customs; "treasury" -> R.string.cb_variant_treasury
            else -> R.string.cb_variant_mid }
        return "${b.short} (${ctx.getString(res)})"
    }

    /** Страна на языке окна: своё название, если задано в каталоге (Македония — без «Северной»), иначе из справочника */
    fun country(ctx: Context, b: CbRates.Bank): String {
        val loc = ctx.resources.configuration.locales[0]
        return b.o.getAsJsonObject("names")?.get(loc.toLanguageTag().substringBefore('-'))?.asString   // he, id: не старые iw, in
            ?: Locale("", b.country).getDisplayCountry(loc).takeIf { it.isNotEmpty() && it != b.country } ?: b.name
    }

    /** Поиск банка тем же движком, что поиск валют: страна на любом языке, код страны,
     *  местные названия, опечатки, раскладка (словарь — tools/cb/sync.mjs) */
    fun search(ctx: Context): CurrencySearch? = try {
        CurrencySearch(ctx.assets.open("cb-search.json").bufferedReader().readText())
    } catch (_: Exception) { null }

    /** Вид — как у «Добавить валюту» (те же макеты): поиск сверху, строки «флаг · код валюты · страна»,
     *  под страной — банк; выбранный — с галочкой */
    fun show(act: Activity, banks: List<CbRates.Bank>, index: () -> CurrencySearch?, sel: String?, back: String,
             onBack: () -> Unit = {}, onDismiss: () -> Unit = {}, onPick: (CbRates.Bank) -> Unit) {
        val loc = act.resources.configuration.locales[0]
        val collator = Collator.getInstance(loc)
        val all = banks.sortedWith(compareBy(collator) { b: CbRates.Bank -> country(act, b) }
            .thenBy { it.variant == "buying" || it.variant?.startsWith("informal") == true })
        val dialogView = LayoutInflater.from(act).inflate(R.layout.dialog_add_currency, null)
        val search = dialogView.findViewById<EditText>(R.id.etSearch)
        val list = dialogView.findViewById<ListView>(R.id.listView)
        (dialogView.findViewById<View>(R.id.chipRow).parent as View).visibility = View.GONE   // фильтра по источникам тут нет
        search.hint = act.getString(R.string.cb_choose_title, all.map { it.country }.toSet().size)
        search.tag = "cb-search"; list.tag = "cb-list"
        var shown = all
        var hints = emptyMap<String, String>()   // id банка → почему нашёлся (страна на другом языке и т. п.)
        val byKey = all.associateBy { it.id.replace("-", "").uppercase() }
        var dialog: AlertDialog? = null
        val adapter = object : BaseAdapter() {
            override fun getCount() = shown.size
            override fun getItem(i: Int) = shown[i]
            override fun getItemId(i: Int) = i.toLong()
            override fun getView(i: Int, convert: View?, parent: ViewGroup): View {
                val b = shown[i]
                val v = convert ?: LayoutInflater.from(parent.context).inflate(R.layout.dialog_currency_row, parent, false)
                v.findViewById<TextView>(R.id.tvFlag).text = CurrencyViewModel.currencyFlag(b.cur)
                v.findViewById<TextView>(R.id.tvCode).text = b.cur
                v.findViewById<TextView>(R.id.tvName).apply { text = country(act, b); setTextColor(act.getColor(R.color.text_primary)) }
                // под страной — банк, а если нашёлся по другому названию — и почему
                val why = hints[b.id]?.takeIf { CurrencySearch.skel(it) != CurrencySearch.skel(country(act, b)) }
                val bank = label(act, b)
                v.findViewById<TextView>(R.id.tvWhy).apply {
                    visibility = View.VISIBLE
                    text = if (why != null) SpannableStringBuilder(bank).append("  ·  ").append(
                        "$why → ${b.short}", ForegroundColorSpan(act.getColor(R.color.accent)), 0) else bank
                }
                v.findViewById<View>(R.id.dots).visibility = View.GONE
                v.findViewById<TextView>(R.id.tvAdded).visibility = if (b.id == sel) View.VISIBLE else View.GONE
                v.alpha = 1f
                v.tag = "cb-" + b.id
                return v
            }
        }
        list.adapter = adapter
        list.setOnItemClickListener { _, _, i, _ -> onPick(shown[i]); dialog?.dismiss() }
        search.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(a: CharSequence?, b: Int, c: Int, d: Int) {}
            override fun onTextChanged(a: CharSequence?, b: Int, c: Int, d: Int) {}
            override fun afterTextChanged(e: Editable?) {
                val q = e.toString().trim()
                val idx = index()
                if (q.isEmpty()) { shown = all; hints = emptyMap() }
                else if (idx != null) {
                    val hits = idx.search(q, byKey.keys.toList()).mapNotNull { h -> byKey[h.code]?.let { it to h.hint } }
                    shown = hits.map { it.first }
                    hints = hits.mapNotNull { (b, h) -> h?.let { b.id to it } }.toMap()
                } else shown = all.filter { b ->
                    listOf(country(act, b), b.short, b.name, b.cur).any { it.lowercase(loc).contains(q.lowercase(loc)) } }
                adapter.notifyDataSetChanged()
            }
        })
        dialog = AlertDialog.Builder(act).setView(dialogView).setNegativeButton(back) { _, _ -> onBack() }.show()
        act.fitListAboveKeyboard(dialog, list, onDismiss)
        list.setSelection(maxOf(0, all.indexOfFirst { it.id == sel } - 2))   // выбранный банк сразу на виду
    }
}

// Список — по месту над клавиатурой. С постоянной высотой его низ уходил под
// клавиатуру, и последние найденные строки было не прокрутить (видна одна-две).
// Без нижнего предела: на низком экране он сам уводил низ списка под клавиатуру.
fun Activity.fitListAboveKeyboard(dialog: AlertDialog, list: View, onDismiss: (() -> Unit)? = null) {
    val density = resources.displayMetrics.density
    val maxH = (380 * density).toInt()
    val gap = (8 * density).toInt()
    val decor = dialog.window?.decorView ?: return
    fun fit() {
        val btn = dialog.getButton(AlertDialog.BUTTON_NEGATIVE) ?: return
        // экран без клавиатуры — по окну приложения: у окна диалога он не обновляется,
        // когда клавиатуру убирают, и список оставался коротким
        val visible = Rect().also { window.decorView.getWindowVisibleDisplayFrame(it) }
        val decorAt = IntArray(2).also { decor.getLocationOnScreen(it) }
        val btnAt = IntArray(2).also { btn.getLocationOnScreen(it) }
        val listAt = IntArray(2).also { list.getLocationOnScreen(it) }
        val underList = decorAt[1] + decor.height - btnAt[1] + gap   // кнопки и низ окна
        val want = (visible.bottom - underList - listAt[1]).coerceIn(0, maxH)
        val lp = list.layoutParams
        if (lp.height != want) { lp.height = want; list.layoutParams = lp }
    }
    decor.viewTreeObserver.addOnGlobalLayoutListener { fit() }
    // Клавиатуру убрали: окно диалога само не перекладывается, а окно приложения — да
    val screen = window.decorView.viewTreeObserver
    val onScreen = android.view.ViewTreeObserver.OnGlobalLayoutListener { decor.post { fit() } }
    screen.addOnGlobalLayoutListener(onScreen)
    dialog.setOnDismissListener { window.decorView.viewTreeObserver.removeOnGlobalLayoutListener(onScreen); onDismiss?.invoke() }
}
