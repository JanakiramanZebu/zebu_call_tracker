package `in`.mynt.zebu_call_tracker.click

import android.content.Intent

/**
 * Holds the code from a `zebuecho://link-browser?code=…` link (the QR code the
 * browser extension shows) until Dart asks for it on start or resume.
 *
 * Only a code is kept, never acted on: linking still takes the employee's tap
 * on the confirmation screen, so a link opened by mistake does nothing.
 */
object BrowserLinkIntent {

    @Volatile
    private var pendingCode: String? = null

    /** True when [intent] was a browser-link deep link. */
    fun capture(intent: Intent?): Boolean {
        val data = intent?.data ?: return false
        if (data.scheme != "zebuecho" || data.host != "link-browser") return false
        val code = data.getQueryParameter("code")
            ?.uppercase()
            ?.filter { it.isLetterOrDigit() }
            ?.take(16)
            ?.takeIf { it.length >= 4 }
            ?: return false
        pendingCode = code
        return true
    }

    fun take(): String? {
        val code = pendingCode
        pendingCode = null
        return code
    }
}
