package io.github.kailian5922.agy_go.runtime

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class KernelWakeLockTest {

    @Before
    fun setUp() {
        KernelWakeLock.resetForTesting()
    }

    @After
    fun tearDown() {
        KernelWakeLock.resetForTesting()
    }

    @Test
    fun buildAcquireShellCommand_includesBoundedTimeoutAndFallback() {
        val cmd = KernelWakeLock.buildAcquireShellCommand()
        assertTrue(cmd.contains(KernelWakeLock.WAKE_LOCK_PATH))
        assertTrue(cmd.contains(KernelWakeLock.LOCK_NAME))
        assertTrue(cmd.contains(KernelWakeLock.DEFAULT_TIMEOUT_NS.toString()))
        assertTrue(cmd.contains("||"))
    }

    @Test
    fun buildReleaseShellCommand_writesToWakeUnlockPath() {
        val cmd = KernelWakeLock.buildReleaseShellCommand()
        assertTrue(cmd.contains(KernelWakeLock.WAKE_UNLOCK_PATH))
        assertTrue(cmd.contains(KernelWakeLock.LOCK_NAME))
    }

    @Test
    fun setHeld_acquiresOnceAndReleasesImmediatelyWhenIdle() {
        val calls = mutableListOf<String>()
        KernelWakeLock.rootAvailableProvider = { true }
        KernelWakeLock.commandRunner = { cmd ->
            calls.add(cmd)
            true
        }

        // Releasing before any acquire should be a zero-cost no-op.
        KernelWakeLock.setHeld(false)
        KernelWakeLock.flushForTesting()
        assertEquals(0, calls.size)

        // Acquiring twice while already held only writes once.
        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        assertEquals(1, calls.size)
        assertTrue(calls[0].contains(KernelWakeLock.WAKE_LOCK_PATH))

        // Releasing writes wake_unlock immediately.
        KernelWakeLock.setHeld(false)
        KernelWakeLock.flushForTesting()
        assertEquals(2, calls.size)
        assertTrue(calls[1].contains(KernelWakeLock.WAKE_UNLOCK_PATH))
    }

    @Test
    fun setHeld_entersCooldownWhenRootUnavailable() {
        var now = 1_000L
        var probeCount = 0
        val calls = mutableListOf<String>()
        KernelWakeLock.nowMsProvider = { now }
        KernelWakeLock.rootAvailableProvider = {
            probeCount++
            false
        }
        KernelWakeLock.commandRunner = { cmd ->
            calls.add(cmd)
            true
        }

        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        assertEquals(1, probeCount)
        assertEquals(0, calls.size)

        // Repeated acquire within cooldown does not re-probe su.
        KernelWakeLock.setHeld(false)
        now += 10_000L
        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        assertEquals(1, probeCount)
        assertEquals(0, calls.size)

        // After cooldown expires, probing resumes.
        KernelWakeLock.setHeld(false)
        now += 6L * 60L * 1000L
        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        assertEquals(2, probeCount)
    }

    @Test
    fun releaseSync_unlocksSynchronouslyAfterAcquire() {
        val calls = mutableListOf<String>()
        KernelWakeLock.rootAvailableProvider = { true }
        KernelWakeLock.commandRunner = { cmd ->
            calls.add(cmd)
            true
        }

        KernelWakeLock.setHeld(true)
        KernelWakeLock.flushForTesting()
        assertEquals(1, calls.size)

        KernelWakeLock.releaseSync()
        assertEquals(2, calls.size)
        assertTrue(calls[1].contains(KernelWakeLock.WAKE_UNLOCK_PATH))
    }
}
