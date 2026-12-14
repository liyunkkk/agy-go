package io.github.kailian5922.agy_go.runtime

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LaunchStartTest {

    @Test
    fun isLocalActiveHost_treatsMissingOrLocalAsLocalAndSshAsRemote() {
        assertTrue(LaunchStart.isLocalActiveHost(null))
        assertTrue(LaunchStart.isLocalActiveHost(""))
        assertTrue(LaunchStart.isLocalActiveHost("""{"kind":"local","id":"local"}"""))
        assertFalse(LaunchStart.isLocalActiveHost("""{"kind":"ssh","id":"host-1"}"""))
    }

    @Test
    fun shouldEarlyStart_onlyTriggersWhenEnabledLocalAndIdle() {
        assertTrue(LaunchStart.shouldEarlyStart(true, true, "installed"))
        assertTrue(LaunchStart.shouldEarlyStart(true, true, "notInstalled"))
        assertTrue(LaunchStart.shouldEarlyStart(true, true, "error"))
        assertFalse(LaunchStart.shouldEarlyStart(false, true, "installed"))
        assertFalse(LaunchStart.shouldEarlyStart(true, false, "installed"))
        assertFalse(LaunchStart.shouldEarlyStart(true, true, "running"))
        assertFalse(LaunchStart.shouldEarlyStart(true, true, "starting"))
        assertFalse(LaunchStart.shouldEarlyStart(true, true, "installing"))
    }

    @Test
    fun shouldShowOverlay_requiresColdLaunchEnabledAndNotAlreadyRunning() {
        assertTrue(LaunchStart.shouldShowOverlay(true, true, false))
        assertFalse(LaunchStart.shouldShowOverlay(false, true, false))
        assertFalse(LaunchStart.shouldShowOverlay(true, false, false))
        assertFalse(LaunchStart.shouldShowOverlay(true, true, true))
    }
}
