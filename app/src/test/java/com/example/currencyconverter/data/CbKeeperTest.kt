package com.example.currencyconverter.data

import com.google.gson.Gson
import com.google.gson.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException

/** Пауза после неудач курса ЦБ хранится на диске по банку (как cbList в web/app.js). */
class CbKeeperTest {
    private val bank = CbRates.Bank(Gson().fromJson(
        """{"id":"zz","country":"ZZ","cur":"EUR","name":"Z","short":"Z","tz":"UTC","src":[]}""", JsonObject::class.java))
    private val disk = HashMap<String, String>()
    private var now = 1_800_000_000_000L
    /** Новый объект на тот же «диск» — как после перезапуска процесса */
    private fun keeper() = CbKeeper({ disk[it] }, { k, v -> disk[k] = v }, { now })
    private var calls = 0
    private val old = CbRates.CbList("2020-01-01", mapOf("USD" to doubleArrayOf(1.1, 1.0)), false)
    private fun ok(d: java.util.Date) = old.also { calls++ }
    private fun down(d: java.util.Date): CbRates.CbList { calls++; throw IOException("down") }
    private fun tried(n: Int, at: Long) { disk["cb_try_zz"] = """{"n":$n,"at":$at}""" }

    @Test fun waits() {
        assertEquals(listOf(0L, 2L, 5L, 15L, 30L, 30L), (0..5).map { CbKeeper.wait(it, false) / 60_000L })
        assertEquals("с листом — не чаще раза в минуту", 60_000L, CbKeeper.wait(0, true))
    }

    @Test fun noCache_noFailures_goes() {
        keeper().list(bank, ::ok)
        assertEquals(1, calls)
    }

    @Test fun noCache_recentFailures_noNetwork() {
        tried(2, now)
        try { keeper().list(bank, ::ok); fail("без кэша во время паузы — ошибка") }
        catch (e: IllegalStateException) { assertEquals("backoff", e.message) }
        assertEquals("во время паузы ни одного запроса", 0, calls)
        now += 6 * 60_000L                      // пауза после 2 неудач — 5 мин
        keeper().list(bank, ::ok)
        assertEquals(1, calls)
    }

    @Test fun failures_surviveRestart() {
        try { keeper().list(bank, ::down) } catch (_: IOException) {}
        try { keeper().list(bank, ::down) } catch (_: IllegalStateException) {}
        assertEquals("после неудачи новый процесс не идёт в сеть сразу", 1, calls)
        now += 2 * 60_000L
        try { keeper().list(bank, ::down) } catch (_: IOException) {}
        assertEquals(2, calls)
        now += 4 * 60_000L                      // две неудачи — ждать 5 мин, прошло 4
        try { keeper().list(bank, ::down) } catch (_: IllegalStateException) {}
        assertEquals(2, calls)
    }

    @Test fun attempt_isRecordedBeforeRequest() {
        tried(1, now - 3 * 60_000L)
        keeper().list(bank) { d ->
            assertEquals("попытка на диске до ответа", """{"n":1,"at":$now}""", disk["cb_try_zz"]); ok(d)
        }
        assertTrue(disk["cb_try_zz"]!!.contains("\"n\":2"))   // лист не действующий — тоже неудача
    }

    @Test fun cache_minuteBetweenTries() {
        keeper().list(bank, ::ok)               // устаревший лист запомнен
        tried(0, now)                           // неудач не было — только минута
        now += 30_000L
        assertEquals(old.date, keeper().list(bank, ::ok).date)
        assertEquals("с кэшем повтор не раньше минуты", 1, calls)
        now += 31_000L
        keeper().list(bank, ::ok)
        assertEquals(2, calls)
    }

    /** Сеть подвела: старый лист показываем, но отметку «действует» с прошлой загрузки не повторяем */
    @Test fun failedRefresh_oldSheetIsNotCurrent() {
        keeper().list(bank) { old.copy(current = true) }
        now += 2 * 3600_000L                    // подтверждён два часа назад — праздник, ещё действует
        assertTrue(keeper().list(bank, ::down).current)
        now += 4 * 24 * 3600_000L
        val l = keeper().list(bank, ::down)
        assertEquals(old.date, l.date)
        assertFalse("четыре дня без связи", l.current)
        assertFalse("и во время паузы", keeper().list(bank, ::down).current)
    }
}
