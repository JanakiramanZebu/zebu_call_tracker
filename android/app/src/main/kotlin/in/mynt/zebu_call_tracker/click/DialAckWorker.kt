package `in`.mynt.zebu_call_tracker.click

import android.content.Context
import android.util.Log
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import `in`.mynt.zebu_call_tracker.background.NativeApi
import `in`.mynt.zebu_call_tracker.background.ProgressNotification
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

/**
 * `POST /mobile/dial-requests/{id}/ack`: tells the browser what the phone did
 * with a PLACE_CALL (it shows "Calling on your phone…" until then).
 *
 * Expedited, because the agent is looking at the browser waiting for it. A
 * few retries and then it gives up: the server expires the request on its
 * own, and the synced call links back regardless.
 */
class DialAckWorker(
    context: Context,
    params: WorkerParameters,
) : CoroutineWorker(context, params) {

    // Expedited work runs as a foreground service below Android 12.
    override suspend fun getForegroundInfo(): ForegroundInfo =
        ProgressNotification.foregroundInfo(
            applicationContext,
            NOTIF_ID,
            "Placing a call from your browser…",
            android.R.drawable.stat_sys_upload,
        )

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val requestId = inputData.getString(KEY_REQUEST_ID) ?: return@withContext Result.success()
        val status = inputData.getString(KEY_STATUS) ?: return@withContext Result.success()
        val body = JSONObject().put("status", status)
        inputData.getString(KEY_RESULT)?.let { body.put("result", it) }

        val response = NativeApi.request(
            applicationContext,
            "POST",
            "/mobile/dial-requests/" + URLEncoder.encode(requestId, "UTF-8") + "/ack",
            body,
        )
        val code = response.status
        when {
            response.isSuccess -> Result.success()
            code == null || code == 429 || code >= 500 ->
                if (runAttemptCount + 1 >= MAX_ATTEMPTS) Result.success() else Result.retry()
            else -> {
                Log.w(TAG, "Dial ack answered $code (${response.errorCode}); not retrying.")
                Result.success()
            }
        }
    }

    companion object {
        private const val TAG = "DialAckWorker"
        private const val KEY_REQUEST_ID = "request_id"
        private const val KEY_STATUS = "status"
        private const val KEY_RESULT = "result"
        private const val MAX_ATTEMPTS = 4

        // 1001-1007 are taken (see PostCallNotifier); 1008 is the tap-to-call card.
        private const val NOTIF_ID = 1009

        fun enqueue(context: Context, requestId: String, status: String, result: String?) {
            val data = Data.Builder()
                .putString(KEY_REQUEST_ID, requestId)
                .putString(KEY_STATUS, status)
                .apply { if (result != null) putString(KEY_RESULT, result) }
                .build()
            val request = OneTimeWorkRequestBuilder<DialAckWorker>()
                .setInputData(data)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .setBackoffCriteria(BackoffPolicy.LINEAR, 10, TimeUnit.SECONDS)
                .build()
            WorkManager.getInstance(context.applicationContext)
                .enqueueUniqueWork("zebu.dial-ack.$requestId", ExistingWorkPolicy.REPLACE, request)
        }
    }
}
