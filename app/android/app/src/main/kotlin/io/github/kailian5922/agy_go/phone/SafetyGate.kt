package io.github.kailian5922.agy_go.phone

import java.text.Normalizer
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Three-tier safety gate for MCP phone control actions.
 *
 * Security invariants:
 * - Protected financial/security packages and sensitive keywords ALWAYS require explicit confirmation,
 *   including screen reads/screenshots inside protected apps or sensitive screens.
 * - Any timeout, disconnect, or emergency stop fails closed (denies the action).
 */
class SafetyGate(
    private val onApprovalRequested: (ApprovalPrompt) -> Unit,
    private val onApprovalFinished: ((String) -> Unit)?,
) {
    constructor(onApprovalRequested: (ApprovalPrompt) -> Unit) : this(onApprovalRequested, null)
    enum class Mode(val wire: String) {
        CONFIRM_ALL("confirm_all"),
        CONFIRM_SENSITIVE("confirm_sensitive"),
        AUTO_NON_FINANCIAL("auto_non_financial");

        companion object {
            fun parse(raw: String?): Mode =
                entries.firstOrNull { it.wire == raw } ?: CONFIRM_ALL
        }
    }

    /**
     * Per-package override rules. Protected financial/security packages and sensitive
     * keywords can NEVER be downgraded to auto-allow even if set to [ALLOW_NON_SENSITIVE].
     */
    enum class AppRule(val wire: String) {
        DEFAULT("default"),
        ALWAYS_ASK("always_ask"),
        ALWAYS_DENY("always_deny"),
        ALLOW_NON_SENSITIVE("allow_non_sensitive");

        companion object {
            fun parse(raw: String?): AppRule =
                entries.firstOrNull { it.wire == raw?.trim()?.lowercase(Locale.ROOT) } ?: DEFAULT
        }
    }

    data class ApprovalPrompt(
        val id: String,
        val tool: String,
        val summary: String,
        val riskLevel: String, // "normal" | "sensitive" | "protected"
        val foregroundPackage: String?,
        val reason: String,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "id" to id,
            "tool" to tool,
            "summary" to summary,
            "riskLevel" to riskLevel,
            "foregroundPackage" to foregroundPackage,
            "reason" to reason,
        )
    }

    data class Decision(
        val allowed: Boolean,
        val reason: String,
    )

    private class PendingApproval(
        val prompt: ApprovalPrompt,
    ) {
        val latch = CountDownLatch(1)
        private val resolved = AtomicBoolean(false)
        @Volatile var approved: Boolean = false
            private set
        @Volatile var reason: String = "Timed out waiting for user confirmation"
            private set

        fun complete(allow: Boolean, detail: String): Boolean {
            if (!resolved.compareAndSet(false, true)) return false
            approved = allow
            reason = detail
            latch.countDown()
            return true
        }
    }

    @Volatile var mode: Mode = Mode.CONFIRM_ALL
    private val appRules = ConcurrentHashMap<String, AppRule>()
    private val pending = ConcurrentHashMap<String, PendingApproval>()
    private val stopEpoch = AtomicLong(0L)

    fun setAppRule(packageName: String, rule: AppRule) {
        val norm = packageName.trim().lowercase(Locale.ROOT)
        if (norm.isEmpty()) return
        if (rule == AppRule.DEFAULT) {
            appRules.remove(norm)
        } else {
            appRules[norm] = rule
        }
    }

    fun setAppRules(rules: Map<String, AppRule>) {
        appRules.clear()
        for ((pkg, rule) in rules) {
            setAppRule(pkg, rule)
        }
    }

    fun getAppRules(): Map<String, String> =
        appRules.entries.associate { (k, v) -> k to v.wire }

    private fun resolveAppRule(pkg: String?): AppRule {
        val norm = pkg?.trim()?.lowercase(Locale.ROOT) ?: return AppRule.DEFAULT
        return appRules[norm] ?: AppRule.DEFAULT
    }

    fun evaluateAndAwait(
        tool: String,
        isMutating: Boolean,
        summary: String,
        foregroundPackage: String?,
        screenSnippet: String = "",
        timeoutSeconds: Long = 90,
        targetPackage: String? = null,
        targetSnippet: String = "",
    ): Decision {
        val fgRule = resolveAppRule(foregroundPackage)
        val targetRule = resolveAppRule(targetPackage)
        if (fgRule == AppRule.ALWAYS_DENY || targetRule == AppRule.ALWAYS_DENY) {
            val deniedPkg = if (targetRule == AppRule.ALWAYS_DENY) targetPackage else foregroundPackage
            return Decision(false, "已按分应用规则禁止操控 ($deniedPkg)")
        }

        val protectedFg = isProtectedPackage(foregroundPackage)
        val protectedTarget = isProtectedPackage(targetPackage)
        val protectedPkg = protectedFg || protectedTarget
        val sensitiveHit = findSensitiveKeyword("$summary $targetSnippet")
            ?: findHighSeverityScreenKeyword(screenSnippet)

        val riskLevel = when {
            protectedPkg -> "protected"
            sensitiveHit != null -> "sensitive"
            else -> "normal"
        }

        val effectiveAppRule = when {
            fgRule == AppRule.ALWAYS_ASK || targetRule == AppRule.ALWAYS_ASK -> AppRule.ALWAYS_ASK
            targetRule != AppRule.DEFAULT -> targetRule
            else -> fgRule
        }

        val needsPrompt = when {
            // Protected apps and sensitive screens/keywords ALWAYS require explicit confirmation
            // across all safety modes and per-app rules (unbypassable bottom line).
            protectedPkg -> true
            sensitiveHit != null -> true
            effectiveAppRule == AppRule.ALWAYS_ASK -> true
            effectiveAppRule == AppRule.ALLOW_NON_SENSITIVE -> false
            mode == Mode.CONFIRM_ALL -> isMutating || tool == "phone_screenshot" || tool == "phone_get_screen"
            mode == Mode.CONFIRM_SENSITIVE -> isMutating
            mode == Mode.AUTO_NON_FINANCIAL -> false
            else -> true
        }

        if (!needsPrompt) {
            val viaRule = if (effectiveAppRule == AppRule.ALLOW_NON_SENSITIVE) "app rule" else mode.wire
            return Decision(true, "Auto-allowed by safety policy ($viaRule)")
        }

        val effectivePkg = if (protectedTarget && !protectedFg) targetPackage else foregroundPackage
        val promptReason = when {
            protectedPkg -> "当前涉及受保护的金融/安全应用 ($effectivePkg)"
            sensitiveHit != null -> "检测到敏感操作关键词「$sensitiveHit」"
            effectiveAppRule == AppRule.ALWAYS_ASK -> "该应用已设为「始终人工确认」($effectivePkg)"
            else -> "安全模式要求人工确认"
        }

        val id = "phone_req_${UUID.randomUUID().toString().take(8)}"
        val prompt = ApprovalPrompt(
            id = id,
            tool = tool,
            summary = summary,
            riskLevel = riskLevel,
            foregroundPackage = effectivePkg,
            reason = promptReason,
        )
        val holder = PendingApproval(prompt)
        val epochBefore = stopEpoch.get()
        pending[id] = holder
        if (stopEpoch.get() != epochBefore) {
            pending.remove(id, holder)
            return Decision(false, "Cancelled by emergency stop")
        }
        try {
            onApprovalRequested(prompt)
            val completed = holder.latch.await(timeoutSeconds, TimeUnit.SECONDS)
            if (!completed) {
                holder.complete(false, "Confirmation timed out (${timeoutSeconds}s); denied fail-closed.")
                return Decision(false, holder.reason)
            }
            return Decision(holder.approved, holder.reason)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            holder.complete(false, "Interrupted while awaiting user confirmation.")
            return Decision(false, holder.reason)
        } finally {
            pending.remove(id, holder)
            onApprovalFinished?.invoke(id)
        }
    }

    fun resolve(id: String, approved: Boolean, reason: String? = null): Boolean {
        val holder = pending.remove(id) ?: return false
        val detail = reason ?: if (approved) "Approved by user" else "Rejected by user"
        return holder.complete(approved, detail)
    }

    fun emergencyStop() {
        stopEpoch.incrementAndGet()
        val snapshot = pending.keys.toList()
        for (key in snapshot) {
            val holder = pending.remove(key) ?: continue
            holder.complete(false, "Cancelled by emergency stop")
        }
    }

    fun pendingPrompts(): List<Map<String, Any?>> =
        pending.values.map { it.prompt.toMap() }

    companion object {
        private val ZERO_WIDTH_REGEX = Regex("[\\u200B-\\u200F\\uFEFF\\u00AD]")
        private val WHITESPACE_REGEX = Regex("\\s+")

        private val PROTECTED_PACKAGES = setOf(
            "com.eg.android.alipaygphone",
            "com.tencent.mm",
            "com.unionpay",
            "com.icbc",
            "com.chinamworld.main",
            "com.chinamworld.bocmbci",
            "cmb.pb",
            "com.android.bankabc",
            "com.google.android.apps.walletnfcrel",
            "com.agilebits.onepassword",
            "com.x8bit.bitwarden",
            "keepass2android.keepass2android",
            "com.kunzisoft.keepass.free",
            "proton.android.pass",
            "com.lastpass.lpandroid",
            "com.dashlane",
            "com.authy.authy",
            "com.duosecurity.duomobile",
            "com.coinbase.android",
            "com.binance.dev",
            "com.android.packageinstaller",
            "com.google.android.packageinstaller",
            "com.android.settings",
            "com.android.vending",
        )

        private val SENSITIVE_KEYWORDS = listOf(
            "支付", "付款", "确认付款", "转账", "提现", "充值",
            "密码", "验证码", "指纹", "面容", "卸载", "删除", "格式化", "恢复出厂",
            "payment", "checkout", "transfer", "password", "passcode", "otp", "uninstall", "factory reset",
        )

        /**
         * High-severity keywords checked against ambient non-targeted screen text so unrelated
         * decorative labels (e.g. a search-history "删除" icon or VIP "充值" badge on Bilibili)
         * do not false-trigger confirmation when tapping/typing elsewhere, while real checkout,
         * payment, transfer, password, and factory-reset screens ALWAYS require confirmation.
         */
        private val HIGH_SEVERITY_SCREEN_KEYWORDS = listOf(
            "确认付款", "立即支付", "确认支付", "输入支付密码", "免密支付",
            "转账", "提现", "格式化", "恢复出厂",
            "confirm payment", "checkout", "transfer", "password", "passcode", "factory reset",
        )

        fun isProtectedPackage(pkg: String?): Boolean {
            if (pkg.isNullOrBlank()) return false
            val lower = pkg.trim().lowercase(Locale.ROOT)
            return lower in PROTECTED_PACKAGES ||
                lower.contains("bank") ||
                lower.contains("wallet") ||
                lower.contains("pay") ||
                lower.contains("keychain") ||
                lower.contains("authenticator")
        }

        fun findSensitiveKeyword(text: String): String? = matchKeyword(text, SENSITIVE_KEYWORDS)

        fun findHighSeverityScreenKeyword(text: String): String? =
            matchKeyword(text, HIGH_SEVERITY_SCREEN_KEYWORDS)

        private fun matchKeyword(text: String, keywords: List<String>): String? {
            if (text.isBlank()) return null
            val normalized = Normalizer.normalize(text, Normalizer.Form.NFKC)
                .replace(ZERO_WIDTH_REGEX, "")
                .lowercase(Locale.ROOT)
            val compact = normalized.replace(WHITESPACE_REGEX, "")
            return keywords.firstOrNull { kw ->
                normalized.contains(kw) || compact.contains(kw.replace(" ", ""))
            }
        }
    }
}
