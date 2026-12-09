package com.example.currencyconverter.data

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test

/** Списки кодов источников: сутки на диске, один запрос на всех, после неудачи — 10 минут тишины. */
class CodesKeeperTest {
    private val disk = HashMap<String, String>()
    private var now = 1_800_000_000_000L
    private var calls = 0
    private val full = CodesKeeper.NAMES.associateWith { setOf("EUR", "USD") }
    private fun keeper(answer: suspend () -> Map<String, Set<String>>) =
        CodesKeeper({ disk[it] }, { k, v -> disk[k] = v }, { now }) { calls++; answer() }

    @Test fun sharedLoad_andDiskForADay() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val k = keeper { gate.await(); full }
        val a = async { k.load(this@runBlocking) }
        val b = async { k.load(this@runBlocking) }
        gate.complete(Unit)
        assertEquals(full, a.await()); assertEquals(full, b.await())
        assertEquals("два желающих — один запрос", 1, calls)
        now += 23 * 3600_000L
        assertEquals("новый процесс берёт с диска", full, keeper { full }.load(this))
        assertEquals(1, calls)
        now += 2 * 3600_000L
        keeper { full }.load(this)
        assertEquals("через сутки — заново", 2, calls)
    }

    @Test fun oneSourceDown_keptFor10MinNotADay() = runBlocking {
        val partial = full - "FXRatesAPI"
        keeper { partial }.load(this)
        now += 9 * 60_000L
        assertEquals("неполный набор 9 минут берётся с диска", partial, keeper { full }.load(this))
        assertEquals(1, calls)
        now += 2 * 60_000L
        assertEquals("через 10 минут — заново, и полный уже на сутки", full, keeper { full }.load(this))
        assertEquals(2, calls)
        now += 23 * 3600_000L
        keeper { full }.load(this)
        assertEquals(2, calls)
    }

    @Test fun afterFailure_noRetryFor10Min() = runBlocking {
        val k = keeper { error("down") }
        assertEquals(emptyMap<String, Set<String>>(), k.load(this))
        now += 9 * 60_000L
        k.load(this)
        assertEquals("повтор раньше 10 минут", 1, calls)
        now += 2 * 60_000L
        k.load(this)
        assertEquals(2, calls)
    }
}
