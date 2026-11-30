package `in`.mynt.zebu_call_tracker.click

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.telecom.TelecomManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import `in`.mynt.zebu_call_tracker.R
import java.time.OffsetDateTime

/**
 * `PLACE_CALL` (Mobile API Guide, "Browser click-to-call"): the employee
 * clicked a number in their browser and wants *this* phone to call it.
 *
 * Order of checks, each answered with an ack so the browser can say why:
 *
 *  1. late or duplicate → dropped (`expired`). A call must never start long
 *     after the click; FCM can also deliver the same message twice;
 *  2. already on a call → `failed: busy`;
 *  3. then launch:
 *     - mode `auto` with CALL_PHONE granted → ACTION_CALL, the call starts;
 *     - otherwise ACTION_DIAL, the dialer opens with the number filled in;
 *     - with no "Display over other apps" permission Android 10+ refuses to
 *       start either from the background, so a high-priority notification
 *       ("Tap to call …") carries the same intent instead.
 *
 * Whichever happened, the request is remembered so the call it produces is
 * tagged with `metadata.dial_request_id` when the ingestor picks it up.
 */
object ClickToCallHandler {

    private const val TAG = "ClickToCall"
    private const val CHANNEL_ID = "click_to_call"
    private const val NOTIF_ID = 1008
    private const val ZEBU_BLUE = 0xFF0037B7.toInt()

    const val STATUS_DIALED = "dialed"
    const val STATUS_FAILED = "failed"
    const val STATUS_EXPIRED = "expired"

    fun handle(context: Context, data: Map<String, String>) {
        val app = context.applicationContext
        val requestId = data["request_id"]?.takeIf { it.isNotBlank() } ?: run {
            Log.w(TAG, "PLACE_CALL without request_id; ignored.")
            return
        }
        val number = data["phone_number"]?.trim()?.takeIf { it.isNotEmpty() } ?: run {
            DialAckWorker.enqueue(app, requestId, STATUS_FAILED, "no_number")
            return
        }
        if (!ClickToCallStore.markHandled(app, requestId)) {
            Log.i(TAG, "PLACE_CALL $requestId delivered again; already handled.")
            return
        }
        if (isLate(data["expires_at"])) {
            Log.i(TAG, "PLACE_CALL $requestId arrived after it expired; not dialling.")
            DialAckWorker.enqueue(app, requestId, STATUS_EXPIRED, "arrived_late")
            return
        }
        if (isInCall(app)) {
            DialAckWorker.enqueue(app, requestId, STATUS_FAILED, "busy")
            return
        }

        val wantsAuto = data["mode"] == "auto"
        val canCall = wantsAuto && hasCallPermission(app)
        val intent = Intent(
            if (canCall) Intent.ACTION_CALL else Intent.ACTION_DIAL,
            Uri.parse("tel:${Uri.encode(number)}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        ClickToCallStore.rememberPending(app, requestId, number, System.currentTimeMillis())

        val result = when {
            canDrawOverlays(app) && start(app, intent) -> if (canCall) "call" else "dialer"
            notify(app, intent, number, data["contact_name"]) -> "notification"
            else -> null
        }
        when {
            result == null -> DialAckWorker.enqueue(app, requestId, STATUS_FAILED, "cannot_open_dialer")
            // Asked for auto but the permission is missing: say so, so the
            // browser can tell the agent how to get auto-calling back.
            wantsAuto && !canCall -> DialAckWorker.enqueue(app, requestId, STATUS_DIALED, "$result:no_call_permission")
            else -> DialAckWorker.enqueue(app, requestId, STATUS_DIALED, result)
        }
        Log.i(TAG, "PLACE_CALL $requestId handled: ${result ?: "failed"}.")
    }

    fun hasCallPermission(context: Context): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.CALL_PHONE) ==
            PackageManager.PERMISSION_GRANTED

    private fun canDrawOverlays(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(context)

    private fun isLate(expiresAt: String?): Boolean {
        if (expiresAt.isNullOrBlank()) return false
        return try {
            OffsetDateTime.parse(expiresAt).toInstant().toEpochMilli() < System.currentTimeMillis()
        } catch (_: Exception) {
            false
        }
    }

    private fun isInCall(context: Context): Boolean = try {
        (context.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager)?.isInCall == true
    } catch (_: SecurityException) {
        false
    }

    private fun start(context: Context, intent: Intent): Boolean = try {
        if (intent.resolveActivity(context.packageManager) == null) {
            false
        } else {
            context.startActivity(intent)
            true
        }
    } catch (e: Exception) {
        // SecurityException (CALL_PHONE withdrawn), ActivityNotFound, or a
        // background-start refusal on an OEM build that ignores the overlay exemption.
        Log.w(TAG, "Could not start the call: ${e.javaClass.simpleName}")
        false
    }

    private fun notify(context: Context, intent: Intent, number: String, contactName: String?): Boolean {
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) return false
        ensureChannel(context)
        val pending = PendingIntent.getActivity(
            context,
            NOTIF_ID,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val who = contactName?.takeIf { it.isNotBlank() } ?: number
        val public = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setColor(ZEBU_BLUE)
            .setContentTitle("Call from your browser")
            .setContentText("Tap to call")
            .build()
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setColor(ZEBU_BLUE)
            .setContentTitle("Tap to call $who")
            .setContentText("You clicked this number in your browser")
            .setContentIntent(pending)
            .setAutoCancel(true)
            .setTimeoutAfter(2L * 60L * 1000L)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(public)
            .build()
        return try {
            manager.notify(NOTIF_ID, notification)
            true
        } catch (e: SecurityException) {
            Log.w(TAG, "Could not post the tap-to-call notification: ${e.message}")
            false
        }
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Calls from your browser", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Shown when the phone cannot open the dialer by itself."
                setShowBadge(false)
            },
        )
    }
}
