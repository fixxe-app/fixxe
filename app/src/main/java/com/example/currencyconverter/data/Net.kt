package com.example.currencyconverter.data

import okhttp3.Response
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.charset.Charset

/** Чтение ответов источников с потолком размера (как getText в web/app.js). */
object Net {
    /** Честные ответы источников — десятки КБ; 2 МБ — с огромным запасом.
     *  Больше — сломанный или чужой сервер: не тащим его в память целиком. */
    const val MAX_BYTES = 2 shl 20

    fun readLimited(input: InputStream, max: Int = MAX_BYTES): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(16 * 1024)
        while (true) {
            val k = input.read(buf)
            if (k < 0) break
            if (out.size() + k > max) throw IOException("too big")
            out.write(buf, 0, k)
        }
        return out.toByteArray()
    }

    /** Тело успешного ответа текстом; enc — кодировка из каталога банка, иначе из заголовка. */
    fun text(resp: Response, enc: String? = null): String {
        check(resp.isSuccessful) { "HTTP ${resp.code}" }
        val body = resp.body ?: throw IOException("пустой ответ")
        if (body.contentLength() > MAX_BYTES) throw IOException("too big")
        val cs = enc?.let { Charset.forName(it) } ?: body.contentType()?.charset() ?: Charsets.UTF_8
        return body.byteStream().use { String(readLimited(it), cs) }
    }
}
