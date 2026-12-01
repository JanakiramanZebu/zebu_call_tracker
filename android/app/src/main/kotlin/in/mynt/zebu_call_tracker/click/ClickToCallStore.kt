package `in`.mynt.zebu_call_tracker.click

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * What the phone remembers about browser click-to-call requests.
 *
 *  - **handled ids**, so a PLACE_CALL that FCM delivers twice (it can) is
 *    acted on once;
 *  - **pending matches**: a request the phone acted on, waiting for the
 *    outgoing call it started to show up in the call log. The ingestor
 *    claims it ([claimForOutgoingCall]) and sends its id as
 *    `metadata.dial_request_id`, which is how the server links the call
 *    back to the click.
 *
 * Small and bounded: a handful of entries, pruned on every write.
 */
object ClickToCallStore {

    private const val PREFS = "click_to_call_store"
    private const val KEY_HANDLED = "handled_ids"
    private const val KEY_PENDING = "pending_matches"

    private const val MAX_HANDLED = 50
    private const val PENDING_MAX_AGE_MILLIS = 10L * 60L * 1000L

    /** A call log row's start may precede our own timestamp by clock jitter. */
    private const val MATCH_BEFORE_MILLIS = 15_000L

    /** The agent may take a while to tap Call in the dialer. */
    private const val MATCH_AFTER_MILLIS = 3L * 60L * 1000L

    private val lock = Any()

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** True the first time [requestId] is seen; false for a duplicate delivery. */
    fun markHandled(context: Context, requestId: String): Boolean = synchronized(lock) {
        val prefs = prefs(context)
        val ids = JSONArray(prefs.getString(KEY_HANDLED, "[]"))
        for (i in 0 until ids.length()) {
            if (ids.optString(i) == requestId) return false
        }
        val next = JSONArray()
        val start = maxOf(0, ids.length() - (MAX_HANDLED - 1))
        for (i in start until ids.length()) next.put(ids.optString(i))
        next.put(requestId)
        prefs.edit().putString(KEY_HANDLED, next.toString()).apply()
        true
    }

    fun rememberPending(context: Context, requestId: String, number: String, atMillis: Long) =
        synchronized(lock) {
            val kept = livePending(context, System.currentTimeMillis())
            kept.put(JSONObject().put("id", requestId).put("number", number).put("at", atMillis))
            prefs(context).edit().putString(KEY_PENDING, kept.toString()).apply()
        }

    /**
     * The request an outgoing call to [number] starting at [startedAtMillis]
     * came from, or null. Claimed requests are removed so one click can only
     * ever name one call.
     */
    fun claimForOutgoingCall(context: Context, number: String?, startedAtMillis: Long?): String? {
        if (number.isNullOrBlank() || startedAtMillis == null) return null
        val key = matchKey(number) ?: return null
        synchronized(lock) {
            val pending = livePending(context, System.currentTimeMillis())
            var claimed: String? = null
            val rest = JSONArray()
            for (i in 0 until pending.length()) {
                val entry = pending.optJSONObject(i) ?: continue
                val at = entry.optLong("at")
                val fits = claimed == null &&
                    matchKey(entry.optString("number")) == key &&
                    startedAtMillis >= at - MATCH_BEFORE_MILLIS &&
                    startedAtMillis <= at + MATCH_AFTER_MILLIS
                if (fits) claimed = entry.optString("id") else rest.put(entry)
            }
            if (claimed != null) prefs(context).edit().putString(KEY_PENDING, rest.toString()).apply()
            return claimed?.takeIf { it.isNotBlank() }
        }
    }

    private fun livePending(context: Context, now: Long): JSONArray {
        val all = try {
            JSONArray(prefs(context).getString(KEY_PENDING, "[]"))
        } catch (_: Exception) {
            JSONArray()
        }
        val kept = JSONArray()
        for (i in 0 until all.length()) {
            val entry = all.optJSONObject(i) ?: continue
            if (now - entry.optLong("at") <= PENDING_MAX_AGE_MILLIS) kept.put(entry)
        }
        return kept
    }

    /**
     * Last ten digits: the server sends E.164 (+919840012345) while the call
     * log may hold 09840012345 or 9840012345 for the same call.
     */
    internal fun matchKey(number: String): String? {
        val digits = number.filter { it.isDigit() }
        if (digits.length < 6) return null
        return digits.takeLast(10)
    }
}
