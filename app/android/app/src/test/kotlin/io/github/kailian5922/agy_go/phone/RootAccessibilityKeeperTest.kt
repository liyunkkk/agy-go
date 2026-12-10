package io.github.kailian5922.agy_go.phone

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RootAccessibilityKeeperTest {

    private val pkg = "io.github.kailian5922.agy_go"

    @Test
    fun mergeAccessibilityServices_handlesEmptyNullAndPreservesOthers() {
        val expected = "$pkg/io.github.kailian5922.agy_go.phone.AgyAccessibilityService"
        assertEquals(expected, RootAccessibilityKeeper.mergeAccessibilityServices(null, pkg))
        assertEquals(expected, RootAccessibilityKeeper.mergeAccessibilityServices("null", pkg))
        assertEquals(expected, RootAccessibilityKeeper.mergeAccessibilityServices("", pkg))

        val withOthers = "com.example.a/.SvcA:com.example.b/com.example.b.SvcB"
        assertEquals(
            "$withOthers:$expected",
            RootAccessibilityKeeper.mergeAccessibilityServices(withOthers, pkg),
        )
    }

    @Test
    fun mergeAccessibilityServices_avoidsDuplicateShortAndFullEntries() {
        val shortEntry = "$pkg/.phone.AgyAccessibilityService"
        val existing = "com.other/.Svc:$shortEntry"
        assertEquals(existing, RootAccessibilityKeeper.mergeAccessibilityServices(existing, pkg))
    }

    @Test
    fun removeAccessibilityService_removesBothShortAndFullWithoutTouchingOthers() {
        val raw = "com.a/.One:$pkg/.phone.AgyAccessibilityService:com.b/.Two"
        assertEquals("com.a/.One:com.b/.Two", RootAccessibilityKeeper.removeAccessibilityService(raw, pkg))
        assertTrue(RootAccessibilityKeeper.isSameServiceEntry("$pkg/.phone.AgyAccessibilityService", pkg))
        assertFalse(RootAccessibilityKeeper.isSameServiceEntry("com.other/.Svc", pkg))
    }
}
