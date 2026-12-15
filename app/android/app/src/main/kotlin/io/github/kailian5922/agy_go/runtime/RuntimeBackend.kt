package io.github.kailian5922.agy_go.runtime

/**
 * Local on-device runtime backends supported by AGY Go on Android.
 *
 * All three backends share the exact same host `homeDir` (`~/.gemini`, OAuth tokens,
 * `settings.json`, `mcp_config.json`, `workspace/`, SQLite conversation history), so users
 * can switch between them (or fall back to PRoot / Native Bionic) at any time without
 * losing login state or workspace files.
 */
enum class RuntimeBackend(val wireValue: String) {
    /** Appine in-process userspace Linux kernel + ARM64 DBT with Debian 13 (trixie) and Host-FUSE bind mounts. */
    APPINE("appine"),

    /** Direct Android Bionic execution of the official `android_arm64` `agy` binary. */
    NATIVE_BIONIC("native_bionic"),

    /** PRoot + Ubuntu 24.04 Base Linux container (kept intact as full fallback). */
    PROOT("proot");

    /** True when the backend executes inside a full Linux userspace rootfs (`appine` or `proot`). */
    val isLinuxContainer: Boolean
        get() = this == APPINE || this == PROOT

    companion object {
        fun fromWireOrNull(value: String?): RuntimeBackend? = when (value?.trim()?.lowercase()) {
            "appine" -> APPINE
            "proot" -> PROOT
            "native_bionic", "native" -> NATIVE_BIONIC
            else -> null
        }

        fun fromWire(value: String?): RuntimeBackend = fromWireOrNull(value) ?: APPINE
    }
}
