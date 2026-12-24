package com.airgrid.airgrid

import android.app.ActivityManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.google.android.play.core.appupdate.AppUpdateManagerFactory
import com.google.android.play.core.install.model.UpdateAvailability
import java.util.concurrent.TimeUnit

/**
 * Tells the user about a new version while AirGrid is closed.
 *
 * AirGrid has no server to push from, so once a day, when the phone is online,
 * this asks the Play Store app whether a newer version is out. Each version is
 * announced once. While AirGrid is on screen it stays quiet, because the app
 * offers the update itself.
 */
class UpdateCheckJobService : JobService() {

    companion object {
        private const val TAG = "UpdateCheckJobService"
        private const val JOB_ID = 3001
        private const val NOTIFICATION_ID = 3001
        private const val CHANNEL_ID = "airgrid_updates"
        private const val PREFS = "airgrid_update_check"
        private const val KEY_ANNOUNCED_VERSION = "announced_version"

        /** Sets up the daily check. Does nothing if it is already set up. */
        fun schedule(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (scheduler.getPendingJob(JOB_ID) != null) return
            val job = JobInfo.Builder(
                JOB_ID,
                ComponentName(context, UpdateCheckJobService::class.java),
            )
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setPeriodic(TimeUnit.DAYS.toMillis(1))
                .setPersisted(true)
                .build()
            try {
                scheduler.schedule(job)
            } catch (e: RuntimeException) {
                // Never worth failing app start over.
                Log.w(TAG, "Could not schedule the update check", e)
            }
        }

        fun cancelNotification(context: Context) {
            NotificationManagerCompat.from(context).cancel(NOTIFICATION_ID)
        }
    }

    override fun onStartJob(params: JobParameters): Boolean {
        AppUpdateManagerFactory.create(applicationContext).appUpdateInfo
            .addOnCompleteListener { task ->
                // Fails when offline or not installed from Play. Nothing to
                // tell the user; the next daily run asks again.
                if (task.isSuccessful) {
                    val info = task.result
                    if (info.updateAvailability() == UpdateAvailability.UPDATE_AVAILABLE) {
                        announce(info.availableVersionCode())
                    }
                }
                jobFinished(params, false)
            }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean = false

    private fun announce(versionCode: Int) {
        val prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getInt(KEY_ANNOUNCED_VERSION, 0) >= versionCode) return
        if (isAppOnScreen()) return

        createChannel()
        val notifications = NotificationManagerCompat.from(this)
        if (!notifications.areNotificationsEnabled()) return

        val openPlay = Intent(
            Intent.ACTION_VIEW,
            Uri.parse("https://play.google.com/store/apps/details?id=$packageName"),
        ).setPackage("com.android.vending")
        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle("AirGrid update available")
            .setContentText("Tap to update on Google Play.")
            .setContentIntent(
                PendingIntent.getActivity(
                    this,
                    3,
                    openPlay,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .setAutoCancel(true)
            .build()
        try {
            notifications.notify(NOTIFICATION_ID, notification)
        } catch (e: SecurityException) {
            Log.w(TAG, "Notification permission was withdrawn", e)
            return
        }
        prefs.edit().putInt(KEY_ANNOUNCED_VERSION, versionCode).apply()
    }

    /** False while only the mesh service is keeping the process alive. */
    private fun isAppOnScreen(): Boolean {
        val state = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(state)
        return state.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                "App updates",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply { description = "Tells you when a new AirGrid version is out" },
        )
    }
}
