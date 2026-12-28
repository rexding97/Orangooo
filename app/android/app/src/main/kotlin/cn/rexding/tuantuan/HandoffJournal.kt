package cn.rexding.tuantuan

import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.security.MessageDigest

private val uuid = Regex("[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}")
private val sha256 = Regex("[a-f0-9]{64}")

internal fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

/** 仅保留一份决定。非空 target 表示已经不可撤销地移交给这个安装实例。 */
internal data class HandoffDecision(
    val session: String,
    val digest: String,
    val bytes: Long,
    val target: String = "",
) {
    init {
        require(uuid.matches(session) && sha256.matches(digest) && bytes > 0)
        require(target.isEmpty() || uuid.matches(target))
    }

    val phase get() = if (target.isEmpty()) "ready" else "committed"

    fun checkRequest(id: String, hash: String, receiver: String) {
        require(uuid.matches(receiver))
        check(session == id && digest == hash && (target.isEmpty() || target == receiver))
    }
}

/**
 * 旧包的 Flutter 通道和 Binder 共用这个实例。状态文件与快照都在 noBackupFilesDir。
 * 数据先写入同目录临时文件并落盘，再原子替换。状态损坏必须停止，不能恢复为可写。
 */
internal class HandoffJournal(
    private val root: File,
    private val syncDirectory: (File) -> Unit,
) {
    private val state = File(root, "handoff.state")
    private val snapshot = File(root, "handoff.zip")

    @Synchronized
    fun read(): HandoffDecision? {
        check(root.isDirectory && root.canRead())
        if (!state.exists()) return null
        val fields = state.readLines()
        check(fields.size == 4)
        return HandoffDecision(fields[0], fields[1], fields[2].toLong(), fields[3])
    }

    private fun save(value: HandoffDecision) {
        val text = "${value.session}\n${value.digest}\n${value.bytes}\n${value.target}\n"
        val temp = File(root, "handoff.state.part")
        FileOutputStream(temp).use {
            it.write(text.toByteArray())
            it.fd.sync()
        }
        check(temp.renameTo(state))
        syncDirectory(root)
    }

    @Synchronized
    fun publish(id: String, digest: String, file: File) {
        val decision = HandoffDecision(id, digest, file.length())
        val current = read()
        if (current != null) {
            check(current == decision)
            return
        }
        // 上次可能在快照改名之后、写入 ready 之前被杀。
        if (snapshot.exists()) check(snapshot.delete())
        file.inputStream().use { copySnapshot(it, snapshot, digest, decision.bytes, syncDirectory) }
        save(decision)
    }

    @Synchronized
    fun cancel(id: String) {
        val current = checkNotNull(read())
        check(current.session == id && current.target.isEmpty())
        check(state.delete())
        syncDirectory(root)
        snapshot.delete()
    }

    @Synchronized
    fun commit(id: String, digest: String, target: String) {
        val current = checkNotNull(read())
        current.checkRequest(id, digest, target)
        if (current.target.isEmpty()) save(current.copy(target = target))
        else syncDirectory(root)
    }

    // 在锁内打开只读描述符，实际读取不占锁。即使中途取消，旧的提交也不会生效。
    @Synchronized
    fun <T> open(id: String, digest: String, target: String, reader: (File) -> T): T {
        val current = checkNotNull(read())
        current.checkRequest(id, digest, target)
        check(snapshot.length() == current.bytes)
        return reader(snapshot)
    }
}

internal fun copySnapshot(
    input: InputStream,
    destination: File,
    digest: String,
    size: Long,
    syncDirectory: (File) -> Unit,
) {
    val dir = requireNotNull(destination.parentFile)
    val temp = File(dir, "${destination.name}.part")
    if (temp.exists()) check(temp.delete())
    check(size > 0 && size <= dir.usableSpace) { "space" }
    val hash = MessageDigest.getInstance("SHA-256")
    try {
        FileOutputStream(temp).use { output ->
            val buffer = ByteArray(256 * 1024)
            var remaining = size
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                remaining -= n
                check(remaining >= 0)
                output.write(buffer, 0, n)
                hash.update(buffer, 0, n)
            }
            check(remaining == 0L && hash.digest().hex() == digest)
            output.fd.sync()
        }
        check(temp.renameTo(destination))
        syncDirectory(dir)
    } finally {
        temp.delete()
    }
}
