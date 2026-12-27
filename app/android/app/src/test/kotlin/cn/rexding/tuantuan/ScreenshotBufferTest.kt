package cn.rexding.tuantuan

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ScreenshotBufferTest {
    private class Buffer : AutoCloseable {
        var closes = 0
        override fun close() { closes++ }
    }

    @Test
    fun releasesAfterSuccessOrMissingBitmap() {
        for (value in listOf("pixels", null)) {
            val buffer = Buffer()
            assertEquals(value, copyAndClose(buffer) {
                assertEquals(0, it.closes)
                value
            })
            assertEquals(1, buffer.closes)
        }
    }

    @Test
    fun releasesExactlyOnceWhenCopyFails() {
        val buffer = Buffer()
        assertThrows(IllegalStateException::class.java) {
            copyAndClose(buffer) { error("copy failed") }
        }
        assertEquals(1, buffer.closes)
    }
}
