package `in`.mynt.zebu_call_tracker.update

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import `in`.mynt.zebu_call_tracker.MainActivity
import `in`.mynt.zebu_call_tracker.R

/**
 * The server's `APP_UPDATE` push: a new APK has been published.
 *
 * Native, like every other push, because the Flutter engine is usually dead
 * when it arrives. It does two things and nothing else:
 *   - posts one notification whose tap opens the app, and
 *   - leaves a flag the Dart updater reads on its next start or resume
 *     ([consumePending]), so that check runs at once instead of waiting out
 *     its throttle.
 *
 * It never downloads or installs anything. The download, checksum and the
 * hand-off to the system installer all happen in Dart, in the foreground,
 * with the employee looking at the screen (lib/features/app_update/).
 */
object AppUpdatePush {

    private const val TAG = "AppUpdatePush"
    private const val CHANNEL_ID = "app_updates"

    // 1001-1009 belong to ingest, sync, the tracking service, the
    // coordinator's legacy notification, the push sync, requested recording
    // uploads, the post-call card and browser click-to-call.
    private const val NOTIF_ID = 1010

    private const val PREFS = "zebu_app_update"
    private const val KEY_PENDING = "push_pending"
    private const val KEY_VERSION_CODE = "push_version_code"

    private const val ZEBU_BLUE = 0xFF0037B7.toInt()

    fun handle(context: Context, data: Map<String, String>) {
        val app = context.applicationContext
        val target = data["package_name"]
        if (target != null && target != app.packageName) {
            Log.i(TAG, "APP_UPDATE for another package ($target); ignored.")
            return
        }
        val versionCode = data["version_code"]?.toLongOrNull()
        if (versionCode != null && versionCode <= installedVersionCode(app)) {
            // A late or repeated push for a version this phone already has.
            Log.i(TAG, "APP_UPDATE for version $versionCode, already installed; ignored.")
            return
        }
        Log.i(TAG, "APP_UPDATE received (version=$versionCode, mandatory=${data["mandatory"]}).")

        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_PENDING, true)
            .putLong(KEY_VERSION_CODE, versionCode ?: -1L)
            .apply()

        val versionName = data["version_name"]?.takeIf { it.isNotBlank() }
        val title = data["title"]?.takeIf { it.isNotBlank() }
            ?: if (data["mandatory"] == "true") "Zebu Echo update required" else "Zebu Echo update available"
        val body = data["body"]?.takeIf { it.isNotBlank() }
            ?: (if (versionName != null) "Version $versionName is ready. " else "") + "Tap to update."
        notify(app, title, body)
    }

    /**
     * True once per push: reading clears it. Called by the Dart updater over
     * the `app_update` channel.
     */
    fun consumePending(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val pending = prefs.getBoolean(KEY_PENDING, false)
        if (pending) prefs.edit().remove(KEY_PENDING).remove(KEY_VERSION_CODE).apply()
        return pending
    }

    @Suppress("DEPRECATION")
    private fun installedVersionCode(context: Context): Long = try {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()
    } catch (e: PackageManager.NameNotFoundException) {
        0L
    }

    private fun notify(context: Context, title: String, body: String) {
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) {
            // The flag above still makes the next app open check at once.
            Log.i(TAG, "Notifications are off; the update will be offered when the app is opened.")
            return
        }
        ensureChannel(context)

        val open = (context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: Intent(context, MainActivity::class.java))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val pending = PendingIntent.getActivity(
            context,
            NOTIF_ID,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setColor(ZEBU_BLUE)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setContentIntent(pending)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .build()

        try {
            manager.notify(NOTIF_ID, notification)
        } catch (e: SecurityException) {
            // POST_NOTIFICATIONS withdrawn between the check and the post.
            Log.w(TAG, "Could not post the update notification: ${e.message}")
        }
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "App updates", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "Says when a new version of Zebu Echo is ready to install."
                setShowBadge(true)
            },
        )
    }
}
