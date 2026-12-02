package `in`.mynt.zebu_call_tracker.update

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * The in-app updater's platform side: `in.mynt.zebu_call_tracker/app_update`.
 *
 * Kept apart from [in.mynt.zebu_call_tracker.platform.NativeBridge] on purpose:
 * it is foreground-only, needs an [Activity] to start the installer and the
 * settings screen from, and has nothing to do with call capture.
 *
 * Nothing here installs anything by itself. [installApk] hands a verified APK
 * to the Android package installer, which asks the employee to confirm; the
 * app never attempts a silent install.
 */
class AppUpdateChannel(private val activity: Activity) : MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "canRequestPackageInstalls" -> result.success(canRequestPackageInstalls())
                "openInstallPermissionSettings" -> result.success(openInstallPermissionSettings())
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("BAD_ARGUMENT", "installApk needs a path.", null)
                    } else {
                        installApk(path)
                        result.success(true)
                    }
                }
                "consumeUpdatePushFlag" -> result.success(AppUpdatePush.consumePending(activity))
                else -> result.notImplemented()
            }
        } catch (e: ActivityNotFoundException) {
            result.error("NO_ACTIVITY", e.message, null)
        } catch (e: IllegalArgumentException) {
            // FileProvider refuses a path outside app_update_paths.xml.
            result.error("BAD_ARGUMENT", e.message, null)
        } catch (e: Exception) {
            result.error("PLATFORM_ERROR", e.message, e::class.java.simpleName)
        }
    }

    /**
     * Below Android 8 there is no per-app grant: the global "Unknown sources"
     * switch applies and the installer itself walks the user to it.
     */
    private fun canRequestPackageInstalls(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            activity.packageManager.canRequestPackageInstalls()
        } else {
            true
        }

    private fun openInstallPermissionSettings(): Boolean {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}"),
            )
        } else {
            Intent(Settings.ACTION_SECURITY_SETTINGS)
        }
        return try {
            activity.startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            // Some OEM builds lack the per-app screen; the general list is
            // the next best place to send the user.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES))
                true
            } else {
                throw e
            }
        }
    }

    private fun installApk(path: String) {
        val file = File(path)
        require(file.isFile) { "No APK at $path" }
        val uri = FileProvider.getUriForFile(activity, authority(), file)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, APK_MIME)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(intent)
    }

    private fun authority() = "${activity.packageName}.appupdate.fileprovider"

    companion object {
        const val CHANNEL = "in.mynt.zebu_call_tracker/app_update"
        private const val APK_MIME = "application/vnd.android.package-archive"
    }
}

/**
 * Serves only the downloaded update APKs (see `res/xml/app_update_paths.xml`)
 * to the package installer.
 *
 * A subclass rather than `androidx.core.content.FileProvider` itself, so a
 * plugin that declares the stock FileProvider later can never collide with
 * this entry in the merged manifest.
 */
class AppUpdateFileProvider : FileProvider()
