package com.example.currencyconverter.data

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.IOException

class NetTest {
    @Test fun readLimited() {
        assertEquals(100, Net.readLimited(ByteArrayInputStream(ByteArray(100)), 100).size)
        try { Net.readLimited(ByteArrayInputStream(ByteArray(101)), 100); fail("больше потолка — ошибка") }
        catch (e: IOException) { assertEquals("too big", e.message) }
    }
}
