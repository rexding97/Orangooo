package cn.rexding.tuantuan

/** 截图回调交出缓冲区的所有权。包装和复制任一步失败也必须释放。 */
internal inline fun <B : AutoCloseable, T> copyAndClose(buffer: B, copy: (B) -> T): T =
    buffer.use(copy)
