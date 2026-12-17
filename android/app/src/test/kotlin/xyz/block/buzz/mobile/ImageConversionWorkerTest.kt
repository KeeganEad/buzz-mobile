package xyz.block.buzz.mobile

import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

class ImageConversionWorkerTest {
    @Test fun `conversions run in order on one background thread and reply through the poster`() {
        val posted = LinkedBlockingQueue<Runnable>()
        val worker = ImageConversionWorker(postToMain = { posted.put(it) })
        val caller = Thread.currentThread()
        val replies = mutableListOf<Pair<String, Thread>>()

        try {
            for (name in listOf("first", "second")) {
                worker.submit(work = { name to Thread.currentThread() }) { outcome ->
                    replies += outcome.getOrThrow()
                }
            }
            repeat(2) {
                checkNotNull(posted.poll(10, TimeUnit.SECONDS)) { "No reply was posted." }.run()
            }
        } finally {
            worker.shutdown()
        }

        assertEquals(listOf("first", "second"), replies.map { it.first })
        assertEquals(replies[0].second, replies[1].second)
        assertNotEquals(caller, replies[0].second)
        assertTrue(posted.isEmpty())
    }

    @Test fun `a failing conversion still replies through the poster`() {
        val posted = LinkedBlockingQueue<Runnable>()
        val worker = ImageConversionWorker(postToMain = { posted.put(it) })
        var reply: Result<Unit>? = null

        try {
            worker.submit<Unit>(work = { throw IllegalStateException("injected") }) { reply = it }
            checkNotNull(posted.poll(10, TimeUnit.SECONDS)) { "No reply was posted." }.run()
        } finally {
            worker.shutdown()
        }

        assertTrue(reply!!.exceptionOrNull() is IllegalStateException)
    }
}
