package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

class PushWakeFallbackTest {
    private fun fallback(
        posted: Boolean = false,
        incomplete: Boolean = false,
        ordinaryIncomplete: Boolean = false,
        unreported: Boolean = false,
        relayBusy: Boolean = false,
    ) = genericFallback(posted, incomplete, ordinaryIncomplete, unreported, relayBusy)

    @Test
    fun mainsOrdinaryResultsKeepTheirFallback() {
        assertEquals(GenericFallback.REMOVE, fallback())
        assertEquals(GenericFallback.REMOVE, fallback(posted = true))
        assertEquals(GenericFallback.SHOW, fallback(incomplete = true, ordinaryIncomplete = true))
        assertEquals(GenericFallback.REMOVE, fallback(posted = true, incomplete = true))
        assertEquals(GenericFallback.SHOW_QUIETLY, fallback(posted = true, relayBusy = true))
        assertEquals(GenericFallback.KEEP_LOST, fallback(unreported = true))
        assertEquals(GenericFallback.KEEP_LOST_QUIETLY, fallback(posted = true, unreported = true))
    }

    @Test
    fun aGroupMentionPostedNeverSilencesTheOrdinaryFallback() {
        // The ordinary passes found nothing and couldn't read everywhere; a group
        // mention was posted. The generic shows with its sound, as main's would.
        assertEquals(
            GenericFallback.SHOW,
            fallback(posted = true, incomplete = true, ordinaryIncomplete = true),
        )
        assertEquals(
            GenericFallback.SHOW,
            fallback(posted = true, incomplete = true, ordinaryIncomplete = true, relayBusy = true),
        )
        assertEquals(
            GenericFallback.KEEP_LOST,
            fallback(posted = true, incomplete = true, ordinaryIncomplete = true, unreported = true),
        )
    }
}
