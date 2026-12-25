package com.srihari.tandem.app

import android.os.Looper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class TouchServiceTest {
    private val service = Robolectric.buildService(TouchService::class.java).get()
    private val sent get() = shadowOf(service).gesturesDispatched

    private fun settle() = shadowOf(Looper.getMainLooper()).idle()
    /** Android has finished drawing the newest gesture. */
    private fun finish() { sent.last().let { it.callback().onCompleted(it.description()) }; settle() }

    @Test fun `a tap presses and lifts`() {
        service.touch(0, .5f, .5f); service.touch(2, .5f, .5f); settle()
        assertEquals(1, sent.size)
        finish()
        assertEquals(2, sent.size)
        assertFalse(sent.last().description().getStroke(0).willContinue())
    }

    @Test fun `a tap during a scroll happens after it`() {
        service.scroll(.5f, .5f, 0f, 200f); settle()
        service.touch(0, .2f, .2f); service.touch(2, .2f, .2f); settle()
        assertEquals(1, sent.size)
        finish()
        assertEquals("the tap was lost", 2, sent.size)
        assertTrue(sent.last().description().getStroke(0).willContinue())
        finish()
        assertEquals(3, sent.size)
        assertFalse(sent.last().description().getStroke(0).willContinue())
    }

    @Test fun `the owner touching the screen cancels a tap that waits`() {
        service.scroll(.5f, .5f, 0f, 200f); settle()
        service.touch(0, .2f, .2f); service.touch(2, .2f, .2f); settle()
        sent.last().let { it.callback().onCancelled(it.description()) }; settle()
        assertEquals(1, sent.size)
    }
}
