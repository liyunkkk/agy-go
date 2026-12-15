package io.github.kailian5922.agy_go.runtime

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Receives Android [android.app.AlarmManager] triggers for local scheduled `agy` tasks,
 * executes the headless prompt on a background thread via [RuntimeController], records
 * the result for UI reconciliation, and reschedules recurring tasks.
 */
class ScheduledTaskReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != ScheduledTaskRunner.ACTION_RUN_SCHEDULE) return
        val taskId = intent.getStringExtra(ScheduledTaskRunner.EXTRA_TASK_ID) ?: return
        val name = intent.getStringExtra(ScheduledTaskRunner.EXTRA_NAME) ?: "定时任务"
        val prompt = intent.getStringExtra(ScheduledTaskRunner.EXTRA_PROMPT) ?: return
        val workspace = intent.getStringExtra(ScheduledTaskRunner.EXTRA_WORKSPACE) ?: ""
        val permission = intent.getStringExtra(ScheduledTaskRunner.EXTRA_PERMISSION) ?: "request-review"
        val frequency = intent.getStringExtra(ScheduledTaskRunner.EXTRA_FREQUENCY) ?: "daily"
        val hour = intent.getIntExtra(ScheduledTaskRunner.EXTRA_HOUR, 9)
        val minute = intent.getIntExtra(ScheduledTaskRunner.EXTRA_MINUTE, 0)
        val weekday = intent.getIntExtra(ScheduledTaskRunner.EXTRA_WEEKDAY, 1)
        val intervalHours = intent.getIntExtra(ScheduledTaskRunner.EXTRA_INTERVAL_HOURS, 6)

        val pending = goAsync()
        val appCtx = context.applicationContext ?: context
        Thread({
            try {
                val res = RuntimeController.get(appCtx).runScheduledPromptSync(
                    taskId = taskId,
                    name = name,
                    prompt = prompt,
                    workspacePath = workspace,
                    permissionWire = permission,
                )
                ScheduledTaskRunner.recordBackgroundRun(appCtx, taskId, res)
                val nextAt = ScheduledTaskRunner.computeNextTriggerMs(
                    frequency = frequency,
                    nowMs = System.currentTimeMillis(),
                    hour = hour,
                    minute = minute,
                    weekday = weekday,
                    intervalHours = intervalHours,
                )
                if (nextAt != null) {
                    ScheduledTaskRunner.rescheduleAlarm(appCtx, intent, nextAt)
                }
            } finally {
                pending.finish()
            }
        }, "agy-schedule-alarm").apply { isDaemon = true }.start()
    }
}
