package dev.anvil

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.content.ContextCompat
import dev.anvil.anvil.R
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * Ringing, message notifications and missed calls.
 *
 * Flutter decides what deserves attention (`lib/services/alerts.dart`); this
 * decides how to show it. Every sound is the one the user picked for the device.
 *
 * There is no push server, so nothing arrives once Android freezes or kills the
 * app in the background.
 *
 * Main thread only.
 */
class AnvilAlerts(
    private val activity: Activity,
    private val permissions: PermissionQueue,
) {

    private data class Status(val kind: String, val title: String, val target: String)

    private val manager = NotificationManagerCompat.from(activity)
    private var channel: MethodChannel? = null
    private var status = IDLE
    private var inFront = false

    /** The user turned the call down, so it was not missed. */
    private var declined = false

    /** Answering starts the microphone, which Android only allows in front. */
    private var pendingAnswer: String? = null

    private var ringtone: Ringtone? = null
    private var vibrator: Vibrator? = null

    /** What each conversation's notification is showing. */
    private val unread = mutableMapOf<String, List<String>>()

    private val declineReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            declined = true
            send("decline", intent.getStringExtra(EXTRA_TARGET).orEmpty())
        }
    }

    fun connect(messenger: BinaryMessenger) {
        createChannels()
        // Left behind if the app was killed while it was ringing.
        manager.cancel(CALL)
        ContextCompat.registerReceiver(
            activity,
            declineReceiver,
            IntentFilter(ACTION_DECLINE),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        channel = MethodChannel(messenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                if (onCall(call)) result.success(null) else result.notImplemented()
            }
        }
    }

    fun disconnect() {
        channel?.setMethodCallHandler(null)
        channel = null
        activity.unregisterReceiver(declineReceiver)
        changeStatus(IDLE)
    }

    // --- from Flutter --------------------------------------------------------

    private fun onCall(call: MethodCall): Boolean {
        fun text(name: String) = call.argument<String>(name).orEmpty()
        when (call.method) {
            "requestPermission" ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    !manager.areNotificationsEnabled()
                ) {
                    permissions.request(Manifest.permission.POST_NOTIFICATIONS, REQUEST_NOTIFICATIONS)
                }
            "status" -> changeStatus(Status(text("kind"), text("title"), text("target")))
            "message" -> showMessage(text("key"), text("title"), text("body"))
            "clear" -> {
                unread.remove(text("key"))
                manager.cancel(text("key"), MESSAGE)
            }
            else -> return false
        }
        return true
    }

    private fun changeStatus(new: Status) {
        val old = status
        status = new
        showOverLockScreen(new.kind == "ringing" || new.kind == "call")

        val sameCall = old.kind == new.kind && old.target == new.target
        if (new.kind == "ringing") {
            if (sameCall) return
            declined = false
            ring()
        } else if (old.kind == "ringing") {
            stopRinging()
            pendingAnswer = null
            if (new.kind == "idle" && !inFront && !declined) showMissed(old.title)
        }
    }

    // --- from the activity ---------------------------------------------------

    fun onStart() {
        inFront = true
        if (status.kind == "ringing") ring()
    }

    fun onResume() {
        pendingAnswer?.let { send("accept", it) }
        pendingAnswer = null
    }

    fun onStop() {
        inFront = false
        if (status.kind != "ringing") return
        // The power button silences a ringing phone. A notification would light
        // the screen straight back up.
        if (activity.getSystemService(PowerManager::class.java).isInteractive) ring() else stopRinging()
    }

    /**
     * An alert was tapped. The activity is exported, so any app can send it an
     * intent; without the token, another app could answer a call and open the
     * microphone.
     */
    fun onIntent(intent: Intent?) {
        if (intent?.getStringExtra(EXTRA_TOKEN) != TOKEN) return
        val target = intent.getStringExtra(EXTRA_TARGET).orEmpty()
        when (intent.action) {
            ACTION_ACCEPT -> pendingAnswer = target
            ACTION_OPEN -> send("open", target)
        }
    }

    private fun send(action: String, target: String) {
        channel?.invokeMethod("action", mapOf("action" to action, "target" to target))
    }

    // --- ringing -------------------------------------------------------------

    /**
     * In front, the call screen is already up, so only the sound is missing.
     * Anywhere else the call has to bring its own buttons.
     */
    private fun ring() {
        stopRinging()
        if (inFront) ringAloud() else showIncoming()
    }

    private fun stopRinging() {
        ringtone?.stop()
        ringtone = null
        vibrator?.cancel()
        vibrator = null
        manager.cancel(CALL)
    }

    private fun ringAloud() {
        // Notifications get this for free; a sound played directly does not.
        val notifications = activity.getSystemService(NotificationManager::class.java)
        if (notifications.currentInterruptionFilter > NotificationManager.INTERRUPTION_FILTER_ALL) return

        ringtone = RingtoneManager.getRingtone(activity, RINGTONE)?.apply {
            audioAttributes = RINGING
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) isLooping = true
            play()
        }

        val audio = activity.getSystemService(AudioManager::class.java)
        if (audio.ringerMode == AudioManager.RINGER_MODE_SILENT) return
        vibrator = systemVibrator().apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrate(VibrationEffect.createWaveform(BUZZ, 0), RINGING)
            } else {
                @Suppress("DEPRECATION")
                vibrate(BUZZ, 0, RINGING)
            }
        }
    }

    private fun systemVibrator(): Vibrator =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            activity.getSystemService(VibratorManager::class.java).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            activity.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }

    private fun showIncoming() {
        val caller = Person.Builder().setName(status.title.ifEmpty { "Anvil" }).setImportant(true).build()
        val decline = PendingIntent.getBroadcast(
            activity,
            0,
            Intent(ACTION_DECLINE).setPackage(activity.packageName).putExtra(EXTRA_TARGET, status.target),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val screen = open(ACTION_SHOW, status.target)
        val notification = NotificationCompat.Builder(activity, CALLS)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentText("Incoming call")
            .setStyle(
                NotificationCompat.CallStyle.forIncomingCall(
                    caller, decline, open(ACTION_ACCEPT, status.target),
                ),
            )
            .setContentIntent(screen)
            .setFullScreenIntent(screen, true)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setSound(RINGTONE, AudioManager.STREAM_RING)
            .setVibrate(BUZZ)
            .setOngoing(true)
            // If the app is killed nobody is left to take this down.
            .setTimeoutAfter(LONGEST_RING_MS)
            .build()
        // Keep ringing until it is dealt with, rather than sounding once.
        notification.flags = notification.flags or Notification.FLAG_INSISTENT
        post(null, CALL, notification)
    }

    private fun showMissed(name: String) {
        post(
            UUID.randomUUID().toString(),
            MISSED_CALL,
            NotificationCompat.Builder(activity, MISSED)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(name)
                .setContentText("Missed call")
                .setContentIntent(open(ACTION_SHOW, ""))
                .setCategory(NotificationCompat.CATEGORY_MISSED_CALL)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setAutoCancel(true)
                .build(),
        )
    }

    /**
     * Only while there is a call to show. Otherwise this would put
     * conversations in front of whoever picks up a locked phone.
     */
    private fun showOverLockScreen(show: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            activity.setShowWhenLocked(show)
            activity.setTurnScreenOn(show)
        } else {
            @Suppress("DEPRECATION")
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (show) activity.window.addFlags(flags) else activity.window.clearFlags(flags)
        }
    }

    // --- messages ------------------------------------------------------------

    private fun showMessage(key: String, title: String, body: String) {
        val showing = manager.activeNotifications.any { it.id == MESSAGE && it.tag == key }
        val lines = (if (showing) unread[key].orEmpty() else emptyList()).plus(body).takeLast(MOST_LINES)
        unread[key] = lines
        post(
            key,
            MESSAGE,
            NotificationCompat.Builder(activity, MESSAGES)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(lines.joinToString("\n")))
                .setContentIntent(open(ACTION_OPEN, key))
                .setCategory(NotificationCompat.CATEGORY_MESSAGE)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setDefaults(NotificationCompat.DEFAULT_SOUND or NotificationCompat.DEFAULT_VIBRATE)
                .setAutoCancel(true)
                .build(),
        )
    }

    // --- plumbing ------------------------------------------------------------

    /**
     * Opens the app and says why. Answering has to go this way too: Android
     * does not let a background receiver start an activity.
     */
    private fun open(action: String, target: String): PendingIntent = PendingIntent.getActivity(
        activity,
        0,
        Intent(activity, activity.javaClass)
            .setAction(action)
            // Extras do not tell two pending intents apart, but this does.
            .setData(Uri.fromParts("anvil-alert", target, null))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(EXTRA_TARGET, target)
            .putExtra(EXTRA_TOKEN, TOKEN),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    // Without permission Android drops the notification, which is what the user chose.
    @SuppressLint("MissingPermission")
    private fun post(tag: String?, id: Int, notification: Notification) =
        manager.notify(tag, id, notification)

    private fun createChannels() {
        manager.createNotificationChannelsCompat(
            listOf(
                NotificationChannelCompat.Builder(CALLS, NotificationManagerCompat.IMPORTANCE_HIGH)
                    .setName("Calls")
                    .setSound(RINGTONE, RINGING)
                    .setVibrationEnabled(true)
                    .setVibrationPattern(BUZZ)
                    .build(),
                NotificationChannelCompat.Builder(MESSAGES, NotificationManagerCompat.IMPORTANCE_HIGH)
                    .setName("Messages")
                    .setSound(
                        Settings.System.DEFAULT_NOTIFICATION_URI,
                        Notification.AUDIO_ATTRIBUTES_DEFAULT,
                    )
                    .setVibrationEnabled(true)
                    .build(),
                NotificationChannelCompat.Builder(MISSED, NotificationManagerCompat.IMPORTANCE_LOW)
                    .setName("Missed calls")
                    .build(),
            ),
        )
    }

    private companion object {
        const val CHANNEL = "dev.anvil/alerts"
        const val REQUEST_NOTIFICATIONS = 4103

        const val CALLS = "calls"
        const val MESSAGES = "messages"
        const val MISSED = "missed"

        const val CALL = 1
        const val MESSAGE = 2
        const val MISSED_CALL = 3

        const val ACTION_ACCEPT = "dev.anvil.alerts.ACCEPT"
        const val ACTION_DECLINE = "dev.anvil.alerts.DECLINE"
        const val ACTION_OPEN = "dev.anvil.alerts.OPEN"
        const val ACTION_SHOW = "dev.anvil.alerts.SHOW"
        const val EXTRA_TARGET = "target"
        const val EXTRA_TOKEN = "token"

        const val LONGEST_RING_MS = 60_000L
        const val MOST_LINES = 5
        val BUZZ = longArrayOf(0, 1_000, 1_000)

        val IDLE = Status("idle", "", "")

        /** Follows whatever ringtone the user has picked. */
        val RINGTONE: Uri = Settings.System.DEFAULT_RINGTONE_URI
        val RINGING: AudioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        /** Known only to this process and the alerts it posted. */
        val TOKEN: String = UUID.randomUUID().toString()
    }
}
