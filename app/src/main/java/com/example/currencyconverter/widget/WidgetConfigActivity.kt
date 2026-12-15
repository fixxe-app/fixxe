package com.example.currencyconverter.widget

import android.app.Activity
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.ScrollView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import com.example.currencyconverter.R
import com.example.currencyconverter.data.CbRates
import com.example.currencyconverter.data.RatesFetcher
import com.example.currencyconverter.ui.AmountParser
import com.example.currencyconverter.ui.CbPicker
import com.example.currencyconverter.ui.CurrencyViewModel

/**
 * Настройка виджета: источник курсов, первые валюты из списка приложения или свои
 * (из того же списка), и сумма первой валюты. Android 12+ открывает это окно из меню виджета; раньше —
 * один раз при добавлении.
 */
class WidgetConfigActivity : AppCompatActivity() {
    private var id = AppWidgetManager.INVALID_APPWIDGET_ID
    private lateinit var bank: CbRates.Bank

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)
        // закрыли окно, не сохранив, — виджет не добавляется (так требует система)
        setResult(Activity.RESULT_CANCELED, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id))
        if (id == AppWidgetManager.INVALID_APPWIDGET_ID) { finish(); return }
        setTitle(R.string.widget_config_title)

        val cfg = WidgetPrefs.load(this, id)
        val appCodes = getSharedPreferences(RatesFetcher.PREFS, Context.MODE_PRIVATE).getString("currencies", null)
            ?.split(",") ?: CurrencyViewModel.DEFAULT_CODES
        // выбранные раньше валюты, которых в приложении уже нет, — тоже в списке, чтобы выбор не терялся молча
        val codes = appCodes + cfg.codes.orEmpty().filterNotNull().filter { it !in appCodes }
        val pad = (16 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(pad, pad / 2, pad, pad / 2) }

        // источник: как в приложении, рыночный или центробанк — банк выбирается тем же окном, что в приложении
        val fetcher = RatesFetcher(this)
        val source = WidgetSource.normalize(cfg.source, fetcher.cbBanks.map { it.id })
        val bankId = savedInstanceState?.getString(KEY_BANK) ?: WidgetSource.bankId(source)
        bank = fetcher.cbBanks.firstOrNull { it.id == bankId } ?: fetcher.cbBank()
        root.addView(TextView(this).apply { setText(R.string.source_title); setPadding(0, pad / 4, 0, 0) })
        val srcGroup = RadioGroup(this)
        fun srcButton(text: Int, rid: Int) = RadioButton(this).apply { setText(text); id = rid; srcGroup.addView(this) }
        srcButton(R.string.widget_source_app, R.id.widget_src_app)
        srcButton(R.string.market_rate, R.id.widget_src_auto)
        srcButton(R.string.source_cb, R.id.widget_src_cb)
        root.addView(srcGroup)
        val bankRow = Button(this, null, android.R.attr.borderlessButtonStyle).apply {
            id = R.id.widget_src_bank
            isAllCaps = false
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            setPaddingRelative(pad * 2, 0, pad / 2, 0)
            setTextColor(getColor(R.color.accent))
        }
        fun showBank() { bankRow.text = "${CurrencyViewModel.currencyFlag(bank.cur)}  ${CbPicker.country(this, bank)} · ${CbPicker.label(this, bank)}  ▾" }
        showBank()
        bankRow.setOnClickListener {
            CbPicker.show(this, fetcher.cbBanks, { search }, bank.id, getString(R.string.back)) { bank = it; showBank() }
        }
        root.addView(bankRow, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        srcGroup.setOnCheckedChangeListener { _, rid ->
            bankRow.visibility = if (rid == R.id.widget_src_cb) View.VISIBLE else View.GONE
        }
        bankRow.visibility = View.GONE
        srcGroup.check(when {
            source == null -> R.id.widget_src_app
            source == WidgetSource.AUTO -> R.id.widget_src_auto
            else -> R.id.widget_src_cb
        })

        root.addView(TextView(this).apply { setText(R.string.widget_currencies); setPadding(0, pad / 2, 0, 0) })
        val group = RadioGroup(this)
        val rbApp = RadioButton(this).apply { setText(R.string.widget_from_app); id = R.id.widget_cfg_app }
        val rbOwn = RadioButton(this).apply { setText(R.string.widget_choose); id = R.id.widget_cfg_own }
        group.addView(rbApp); group.addView(rbOwn)
        root.addView(group)

        val hint = TextView(this).apply { setText(R.string.widget_choose_hint); setPadding(0, pad / 4, 0, pad / 4) }
        root.addView(hint)
        // свои валюты — в порядке списка приложения: первая отмеченная становится базой
        val boxes = codes.mapIndexed { i, code ->
            CheckBox(this).apply {
                id = BOX_ID + i   // постоянный id: при повороте экрана система вернёт отметку
                text = "${CurrencyViewModel.currencyFlag(code)}  $code  ${CurrencyViewModel.currencyDisplayName(code)}".trimEnd()
                tag = code
                isChecked = cfg.codes?.contains(code) == true
            }
        }
        val list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; boxes.forEach { addView(it) } }
        root.addView(list)

        root.addView(TextView(this).apply { setText(R.string.widget_amount); setPadding(0, pad / 2, 0, 0) })
        val amount = EditText(this).apply {
            id = AMOUNT_ID
            filters = arrayOf(android.text.InputFilter.LengthFilter(15))
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL
            setText(if (cfg.amount > 0) java.math.BigDecimal(cfg.amount.toString()).stripTrailingZeros().toPlainString() else "1")
            setSelectAllOnFocus(true)
        }
        root.addView(amount)

        val buttons = LinearLayout(this).apply { gravity = Gravity.END }
        val cancel = Button(this, null, android.R.attr.borderlessButtonStyle).apply { setText(R.string.cancel) }
        val save = Button(this, null, android.R.attr.borderlessButtonStyle).apply { setText(R.string.widget_save) }
        buttons.addView(cancel); buttons.addView(save)
        root.addView(buttons, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        // прокручивается всё окно: в альбомной ориентации и с клавиатурой кнопки не уходят за край
        setContentView(ScrollView(this).apply { addView(root) })

        fun refresh() {
            val own = group.checkedRadioButtonId == R.id.widget_cfg_own
            boxes.forEach { it.isEnabled = own }
            hint.isEnabled = own
            // своих — от двух (пара) до шести (строк в списке)
            val n = boxes.count { it.isChecked }
            save.isEnabled = !own || n in 2..MAX
            boxes.forEach { if (!it.isChecked) it.isEnabled = own && n < MAX }
        }
        group.check(if (cfg.codes != null) R.id.widget_cfg_own else R.id.widget_cfg_app)
        group.setOnCheckedChangeListener { _, _ -> refresh() }
        boxes.forEach { it.setOnCheckedChangeListener { _, _ -> refresh() } }
        refresh()

        cancel.setOnClickListener { finish() }
        save.setOnClickListener {
            val own = group.checkedRadioButtonId == R.id.widget_cfg_own
            val grouping = getSharedPreferences(RatesFetcher.PREFS, Context.MODE_PRIVATE).getInt("grouping", 0)
            val sum = AmountParser.parse(amount.text.toString(), grouping).takeIf { it > 0 } ?: 1.0
            val codes = if (own) boxes.filter { it.isChecked }.map { it.tag as String } else null
            val src = when (srcGroup.checkedRadioButtonId) {
                R.id.widget_src_auto -> WidgetSource.AUTO
                R.id.widget_src_cb -> WidgetSource.CB + bank.id
                else -> null
            }
            WidgetPrefs.save(this, id, WidgetConfig(codes, sum, src))
            RatesWidget.configured(applicationContext, id)
            setResult(Activity.RESULT_OK, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id))
            finish()
        }
    }

    private val search by lazy { CbPicker.search(this) }

    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        if (::bank.isInitialized) out.putString(KEY_BANK, bank.id)
    }

    companion object {
        const val MAX = 6
        private const val KEY_BANK = "bank"
        private const val BOX_ID = 0x0F1000
        private const val AMOUNT_ID = 0x0F0FFF
    }
}
