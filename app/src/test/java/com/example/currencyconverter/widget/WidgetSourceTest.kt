package com.example.currencyconverter.widget

import com.google.gson.Gson
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Источник курсов у каждого виджета свой — те же проверки, что WidgetSourceTests на iOS */
class WidgetSourceTest {
    private val cbMode = 7
    private fun r(source: String, at: Long) = SourceRates(mapOf("EUR" to 1.0, "USD" to 1.1), source, at)

    @Test fun oldConfigWithoutSource_followsApp() {
        val cfg = Gson().fromJson("""{"codes":["EUR","USD"],"amount":5.0}""", WidgetConfig::class.java)
        assertNull(cfg.source)
        val app = r("cb:nbs", 10)
        assertEquals(app, WidgetSource.pick(null, cbMode, app, r("Coinbase", 99)))
    }

    @Test fun unknownSourceOrBank_followsApp() {
        val banks = listOf("ecb", "nbs")
        assertEquals("cb:nbs", WidgetSource.normalize("cb:nbs", banks))
        assertEquals("auto", WidgetSource.normalize("auto", banks))
        assertNull(WidgetSource.normalize("cb:gone", banks))
        assertNull(WidgetSource.normalize("что-то", banks))
        assertNull(WidgetSource.normalize(null, banks))
    }

    @Test fun ownSource_neverShowsAnotherSourceOfTheApp() {
        assertNull(WidgetSource.pick("cb:nbs", 0, r("Coinbase", 99), null))
        assertNull(WidgetSource.pick("cb:nbs", cbMode, r("cb:ecb", 99), null))
        assertNull(WidgetSource.pick("auto", cbMode, r("cb:ecb", 99), null))
        // в приложении только что выбрали «Авто», а в кэше ещё лист банка
        assertNull(WidgetSource.pick("auto", 0, r("cb:ecb", 99), null))
        // в приложении выбран один поставщик — это не «Авто» виджета
        assertNull(WidgetSource.pick("auto", 2, r("FXRatesAPI", 99), null))
        assertEquals("cb:nbs", WidgetSource.pick("cb:nbs", 0, r("Coinbase", 99), r("cb:nbs", 5))!!.source)
    }

    @Test fun sameSourceInApp_newerWins() {
        assertEquals(99L, WidgetSource.pick("cb:nbs", cbMode, r("cb:nbs", 99), r("cb:nbs", 5))!!.at)
        assertEquals(99L, WidgetSource.pick("auto", 0, r("Coinbase", 5), r("FXRatesAPI", 99))!!.at)
    }

    @Test fun sameSourceInApp_fetchedOnce() {
        assertNull(WidgetSource.toFetch("auto", 0, cbMode, "nbs"))
        assertNull(WidgetSource.toFetch("cb:nbs", cbMode, cbMode, "nbs"))
        assertEquals("auto", WidgetSource.toFetch("auto", cbMode, cbMode, "nbs"))
        assertEquals("cb:nbs", WidgetSource.toFetch("cb:nbs", 0, cbMode, "nbs"))      // банк выбран, но не включён
        assertEquals("cb:ecb", WidgetSource.toFetch("cb:ecb", cbMode, cbMode, "nbs"))
        assertNull(WidgetSource.toFetch(null, 0, cbMode, "nbs"))
    }
}
