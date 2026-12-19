package xyz.block.buzz.mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import kotlin.io.path.createTempDirectory
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

@RunWith(AndroidJUnit4::class)
class WakeOutcomesTest {
    @Test fun retainsSeparateRecordsAndDropsTheOldest() {
        val cache = InstrumentationRegistry.getInstrumentation().targetContext.cacheDir
        val root = createTempDirectory(cache.toPath()).toFile()
        try {
            val directory = File(root, "push-wake-outcomes")
            // A blocked path must not interrupt the wake.
            directory.createNewFile()
            WakeOutcomes.save(root, 1, 1, WakeOutcome.SHOWN)
            assertTrue(directory.delete())
            directory.mkdir()
            repeat(499) { File(directory, it.toString().padStart(16, '0') + "-old.json").createNewFile() }
            File(directory, "pending").writeText("interrupted")
            val arrival = 1797000000000L
            val failure = WakeOutcome.fallback(mapOf("failure" to "timeout"))
            WakeOutcomes.save(root, arrival, 420, WakeOutcome.NOTHING)
            WakeOutcomes.save(root, arrival, 421, failure)
            val files = directory.listFiles()!!
            assertEquals(500, files.size)
            assertFalse(File(directory, "0000000000000000-old.json").exists())
            val records = files.filter { it.length() > 0 }.map { JSONObject(it.readText()) }
                .sortedBy { it.getLong("duration_ms") }
            assertEquals(2, records.size)
            for (record in records) {
                assertEquals(1, record.getInt("v"))
                assertEquals(arrival, record.getLong("received_at_ms"))
            }
            assertEquals(4, records.first().length())
            assertEquals("nothing", records.first().getString("outcome"))
            assertEquals(420L, records.first().getLong("duration_ms"))
            assertEquals(6, records.last().length())
            assertEquals("generic", records.last().getString("outcome"))
            assertEquals("relayFailed", records.last().getString("reason"))
            assertEquals("timeout", records.last().getString("failure"))
        } finally {
            root.deleteRecursively()
        }
    }
}
