package xyz.block.buzz.mobile

import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Runs image conversions one at a time off the platform thread and posts each
 * reply back through [postToMain].
 *
 * One thread keeps two large decodes from overlapping when a cancelled upload
 * is still converting as the next one starts.
 */
internal class ImageConversionWorker(
    private val postToMain: (Runnable) -> Unit,
    private val executor: ExecutorService = Executors.newSingleThreadExecutor(),
) {
    fun <T> submit(work: () -> T, reply: (Result<T>) -> Unit) {
        executor.execute {
            val outcome = try {
                Result.success(work())
            } catch (error: Exception) {
                Result.failure(error)
            }
            postToMain(Runnable { reply(outcome) })
        }
    }

    fun shutdown() {
        executor.shutdown()
    }
}
