package cn.rexding.tuantuan

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class HandoffJournalTest {
    @get:Rule val folder = TemporaryFolder()
    private val session = UUID.randomUUID().toString()
    private val target = UUID.randomUUID().toString()
    private val bytes = ByteArray(520000) { it.toByte() }
    private val digest = MessageDigest.getInstance("SHA-256").digest(bytes).hex()

    private fun restart() = HandoffJournal(folder.root) {}
    private fun source() = folder.newFile().apply { writeBytes(bytes) }

    @Test
    fun restartAfterLostReplyKeepsOneReceiver() {
        val file = source()
        restart().publish(session, digest, file)
        file.delete()
        assertEquals("ready", restart().read()?.phase)
        assertArrayEquals(bytes, restart().open(session, digest, target) { it.readBytes() })
        restart().commit(session, digest, target)
        restart().commit(session, digest, target)
        val other = UUID.randomUUID().toString()
        assertThrows(IllegalStateException::class.java) { restart().cancel(session) }
        assertThrows(IllegalStateException::class.java) { restart().commit(session, digest, other) }
        assertThrows(IllegalStateException::class.java) { restart().open(session, digest, other) {} }
        assertThrows(IllegalStateException::class.java) { restart().publish(other, digest, source()) }
        assertEquals("committed", restart().read()?.phase)
        assertArrayEquals(bytes, restart().open(session, digest, target) { it.readBytes() })
    }

    @Test
    fun cancelRejectsStaleCommitAndAllowsAnotherSession() {
        val file = source()
        val journal = restart()
        journal.publish(session, digest, file)
        assertThrows(IllegalStateException::class.java) { journal.commit(session, "0".repeat(64), target) }
        journal.cancel(session)
        assertNull(restart().read())
        val next = UUID.randomUUID().toString()
        restart().publish(next, digest, file)
        assertThrows(IllegalStateException::class.java) { journal.commit(session, digest, target) }
        assertEquals(next, restart().read()?.session)
    }

    @Test
    fun failedCopyKeepsPreviousFileAndCannotPublish() {
        val file = source()
        assertThrows(IllegalStateException::class.java) { restart().publish(session, "0".repeat(64), file) }
        assertNull(restart().read())
        val destination = folder.newFile().apply { writeText("原文件") }
        for (size in listOf(bytes.size + 1, bytes.size - 1)) {
            assertThrows(IllegalStateException::class.java) {
                copySnapshot(bytes.inputStream(), destination, digest, size.toLong()) {}
            }
            assertEquals("原文件", destination.readText())
            assertFalse(File(destination.path + ".part").exists())
        }
    }

    @Test
    fun interruptionBeforeReadyDoesNotExposeTheSnapshot() {
        val file = source()
        val journal = HandoffJournal(folder.root) { throw IOException() }
        assertThrows(IOException::class.java) { journal.publish(session, digest, file) }
        assertNull(restart().read())
        restart().publish(session, digest, file)
        assertEquals("ready", restart().read()?.phase)
        // 模拟提交已改名，但同步目录时出错。重试必须保持已移交。
        assertThrows(IOException::class.java) { journal.commit(session, digest, target) }
        assertEquals(target, restart().read()?.target)
        restart().commit(session, digest, target)
    }

    @Test
    fun brokenStateCannotBeTreatedAsIdle() {
        val file = source()
        restart().publish(session, digest, file)
        File(folder.root, "handoff.state").writeText("truncated")
        assertThrows(IllegalStateException::class.java) { restart().read() }
        assertThrows(IllegalStateException::class.java) { restart().publish(session, digest, file) }
    }

    @Test
    fun exactlyOneDecisionWinsWhenCancelAndCommitRace() {
        val journal = restart()
        journal.publish(session, digest, source())
        val go = CountDownLatch(1)
        fun race(action: () -> Unit) = FutureTask {
            go.await()
            runCatching(action).isSuccess
        }.also { Thread(it).start() }
        val cancel = race { journal.cancel(session) }
        val commit = race { journal.commit(session, digest, target) }
        go.countDown()
        assertNotEquals(cancel.get(), commit.get())
        assertEquals(if (commit.get()) "committed" else null, restart().read()?.phase)
    }
}
