package com.example.currencyconverter.widget

import com.example.currencyconverter.ui.CbUi
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WidgetModelTest {
    private val now = 1_765_400_000_000L
    // курсы как в кэше приложения: единиц валюты за 1 EUR
    private val rates = mapOf("EUR" to 1.0, "USD" to 1.165, "RSD" to 117.17, "GBP" to 0.874)

    private fun build(
        r: Map<String, Double>? = rates, source: String = "Coinbase", at: Long = now - 60_000L, cb: CbUi? = null,
        app: List<String> = listOf("EUR", "USD", "RSD"), cfg: WidgetConfig = WidgetConfig(),
        cbCurrent: (CbUi) -> Boolean = { it.current },
    ) = WidgetModelBuilder.build(r, source, at, cb, app, cfg, 2, 1, true, now, cbCurrent)

    @Test fun noRates_asksToOpenApp() {
        val m = build(r = null)
        assertEquals(WidgetStatus.NoData, m.status)
        assertTrue(m.rows.isEmpty())
        assertEquals(WidgetStatus.NoData, build(at = 0L).status)
    }

    @Test fun appCurrencies_convertedFromFirst() {
        val m = build(cfg = WidgetConfig(amount = 100.0))
        assertEquals(listOf("EUR", "USD", "RSD"), m.rows.map { it.code })
        assertEquals(listOf("100.00", "116.50", "11\u00A0717.00"), m.rows.map { it.amount })
        assertEquals("1 EUR = 1.1650 USD", m.rate)
        assertEquals("1 USD = 0.858369 EUR", m.inverse)
        assertFalse(m.unit)
    }

    @Test fun currencyWithoutRate_skipped_nextBecomesBase() {
        val m = build(app = listOf("XYZ", "USD", "EUR"))
        assertEquals(listOf("USD", "EUR"), m.rows.map { it.code })
        assertEquals("1 USD = 0.858369 EUR", m.rate)
        assertTrue(m.unit)
    }

    @Test fun ownCurrencies_overrideAppList() {
        val m = build(cfg = WidgetConfig(listOf("GBP", "RSD"), 1.0))
        assertEquals(listOf("GBP", "RSD"), m.rows.map { it.code })
        assertEquals("1 GBP = 134.06 RSD", m.rate)
        // от суммы 1 вторая строка — курс с его точностью, а не округлённая сумма
        val u = build(cfg = WidgetConfig(listOf("EUR", "USD"), 1.0))
        assertEquals("1.1650", u.rows[1].amount)      // округление сумм дало бы 1.17
        assertEquals("1.00", u.rows[0].amount)
    }

    @Test fun staleAfterADay_notBefore() {
        assertTrue(build(at = now - WidgetModelBuilder.STALE_MS - 1).status is WidgetStatus.Stale)
        assertTrue(build(at = now - WidgetModelBuilder.STALE_MS + 60_000L).status is WidgetStatus.Market)
    }

    @Test fun centralBank_dateValidityAndMarketRows() {
        val cb = CbUi("nbs", "NBS", "National Bank of Serbia", "2026-12-10", true, "RSD", false,
            mapOf("EUR" to doubleArrayOf(117.17, 1.0)), setOf("GBP"))
        val m = build(cb = cb, source = "cb:nbs", app = listOf("RSD", "EUR", "GBP"), at = now - 3 * WidgetModelBuilder.STALE_MS)
        // у курса ЦБ важна дата листа, а не возраст загрузки
        assertEquals(WidgetStatus.Cb(cb, true), m.status)
        assertEquals(listOf(false, false, true), m.rows.map { it.market })
        assertEquals(WidgetStatus.Cb(cb, false), build(cb = cb, source = "cb:nbs", cbCurrent = { false }).status)
    }

    @Test fun exchangeRateApi_needsAttribution() {
        assertTrue(build(source = "ExchangeRate-API").erApi)
        assertFalse(build(source = "Coinbase").erApi)
    }

    @Test fun oneOwnCurrency_filledFromAppList() {
        assertEquals(listOf("RSD", "EUR", "USD"), build(cfg = WidgetConfig(listOf("RSD"), 1.0)).rows.map { it.code })
    }

    @Test fun ownCurrenciesGone_fallBackToAppList() {
        assertEquals(listOf("EUR", "USD", "RSD"), build(cfg = WidgetConfig(listOf("XYZ", "QQQ"), 1.0)).rows.map { it.code })
    }

    @Test fun badAmount_treatedAsOne() {
        assertEquals("1.1650", build(cfg = WidgetConfig(listOf("EUR", "USD"), 0.0)).rows[1].amount)
        assertEquals("1.1650", build(cfg = WidgetConfig(listOf("EUR", "USD"), 1e300)).rows[1].amount)
    }

    @Test fun tinyRate_notShownAsZeros() {
        val m = build(r = mapOf("EUR" to 1.0, "BTC" to 0.0000000123), cfg = WidgetConfig(listOf("EUR", "BTC"), 1.0))
        assertTrue(m.rows[1].amount, m.rows[1].amount.toDouble() > 0)
    }

    @Test fun layoutBySize_andFontScale() {
        assertEquals(0, WidgetLayout.rows(150f, 400f, 1f))     // узкий — малый вид
        assertEquals(0, WidgetLayout.rows(250f, 110f, 1f))     // 4×1 — список не помещается
        assertEquals(3, WidgetLayout.rows(250f, 130f, 1f))
        assertEquals(6, WidgetLayout.rows(250f, 240f, 1f))
        assertEquals(4, WidgetLayout.rows(250f, 240f, 1.3f))   // крупный шрифт — строк меньше
    }
}
