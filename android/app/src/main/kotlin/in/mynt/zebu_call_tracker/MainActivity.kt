package `in`.mynt.zebu_call_tracker

import android.content.Intent
import android.os.Bundle
import `in`.mynt.zebu_call_tracker.background.BackgroundScheduler
import `in`.mynt.zebu_call_tracker.background.CallTrackingService
import `in`.mynt.zebu_call_tracker.background.NetworkRecoveryReceiver
import `in`.mynt.zebu_call_tracker.click.BrowserLinkIntent
import `in`.mynt.zebu_call_tracker.overlay.PostCallData
import `in`.mynt.zebu_call_tracker.platform.NativeBridge
import `in`.mynt.zebu_call_tracker.update.AppUpdateChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {

    private var bridge: NativeBridge? = null
    private var appUpdate: AppUpdateChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        
        // The always-on tracking service runs for every signed-in handset
        // unless the server's sync policy switches it off. reconcile starts it
        // (only with a session) and STOPS it when the policy says off. A
        // launch is a foreground moment, so the start is always allowed here.
        CallTrackingService.reconcile(applicationContext)

        // Re-arm on every launch: the hourly safety net and the content
        // trigger. A no-op without a session -- ensurePeriodic refuses to
        // schedule capture for a signed-out phone, and sign-in arms it through
        // startBackgroundTracking instead.
        BackgroundScheduler.ensurePeriodic(this)
        
        // Register network restoration callback listener
        NetworkRecoveryReceiver.registerNetworkCallback(applicationContext)

        // No sync is kicked off here any more, and the omission is deliberate.
        //
        // This ran on Dispatchers.IO from onCreate, which is BEFORE Flutter has
        // built AuthController and reconciled the token pair. A run that
        // started here could refresh — rotating the pair in IngestStore — and
        // then have Dart's about-to-arrive restore write the pre-rotation token
        // back over it milliseconds later. The next 401 replayed a dead token
        // and the server revoked the session chain.
        //
        // AuthController.build() now triggers the startup sync itself, once the
        // stores agree. Nothing is lost by waiting: the WorkManager schedule
        // armed above is the durable trigger, and this was only ever the
        // fast path.

        // Handle the case where the app was launched cold by the overlay tap.
        handleOverlayIntent(intent)
        // Or by the browser extension's QR code; Dart collects it on start.
        BrowserLinkIntent.capture(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleOverlayIntent(intent)
        // Already running: Dart collects it on the resume that follows.
        BrowserLinkIntent.capture(intent)
    }

    private fun handleOverlayIntent(intent: Intent?) {
        val startedAt = intent?.getLongExtra(PostCallData.EXTRA_OPEN_CALL, -1L) ?: -1L
        if (startedAt != -1L) {
            val openOutcome = intent?.getBooleanExtra(PostCallData.EXTRA_OPEN_OUTCOME, false) ?: false
            bridge?.handleOverlayOpenCall(startedAt, openOutcome)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bridge = NativeBridge(applicationContext).also {
            it.attach(flutterEngine.dartExecutor.binaryMessenger)
        }
        // In-app updates: install-permission check, the hand-off to the
        // system installer, and the APP_UPDATE push flag.
        appUpdate = AppUpdateChannel(this).also {
            it.attach(flutterEngine.dartExecutor.binaryMessenger)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        bridge?.detach()
        bridge = null
        appUpdate?.detach()
        appUpdate = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}