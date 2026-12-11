package io.github.kailian5922.agy_go.phone

import org.junit.Assert.assertTrue
import org.junit.Test

class ShellGuardTest {

    @Test
    fun originalModeAlwaysDenies() {
        val v = ShellGuard.judge(ShellMode.ORIGINAL, "ls /sdcard/Download", ShellCommands.SAFE_DEFAULT)
        assertTrue(v is ShellVerdict.Deny)
    }

    @Test
    fun safeModeAllowsReadOnlyAndBlocksDataDataAndSubst() {
        val ok = ShellGuard.judge(ShellMode.SAFE, "dumpsys battery | head -n 10", ShellCommands.SAFE_DEFAULT)
        assertTrue(ok is ShellVerdict.Allow)

        val blockedPrivate = ShellGuard.judge(
            ShellMode.SAFE,
            "ls /data/data/com.tencent.mm/databases",
            ShellCommands.SAFE_DEFAULT,
        )
        assertTrue(blockedPrivate is ShellVerdict.Deny)

        val blockedSubst = ShellGuard.judge(
            ShellMode.SAFE,
            "echo \$(pm list packages)",
            ShellCommands.SAFE_DEFAULT,
        )
        assertTrue(blockedSubst is ShellVerdict.Deny)

        val blockedPhotoWrite = ShellGuard.judge(
            ShellMode.SAFE,
            "echo hi > /storage/emulated/0/DCIM/a.txt",
            ShellCommands.SAFE_DEFAULT,
            sdcardOn = true,
        )
        assertTrue(blockedPhotoWrite is ShellVerdict.Deny)
    }

    @Test
    fun safeModeRespectsSdcardToggle() {
        val deniedWithoutToggle = ShellGuard.judge(
            ShellMode.SAFE,
            "ls /storage/emulated/0/Documents",
            ShellCommands.SAFE_DEFAULT,
            sdcardOn = false,
        )
        assertTrue(deniedWithoutToggle is ShellVerdict.Deny)

        val allowedWithToggle = ShellGuard.judge(
            ShellMode.SAFE,
            "ls /storage/emulated/0/Documents",
            ShellCommands.SAFE_DEFAULT,
            sdcardOn = true,
        )
        assertTrue(allowedWithToggle is ShellVerdict.Allow)
    }

    @Test
    fun fullModeAllowsArbitraryRootCommands() {
        val v = ShellGuard.judge(
            ShellMode.FULL,
            "sqlite3 /data/data/com.example.app/databases/main.db 'SELECT 1;'",
            ShellCommands.DEFAULT_ALLOWED,
        )
        assertTrue(v is ShellVerdict.Allow)
    }
}
