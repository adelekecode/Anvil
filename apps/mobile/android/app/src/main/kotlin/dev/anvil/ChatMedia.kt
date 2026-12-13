package dev.anvil

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.math.log10
import kotlin.math.max

/** Its own class, so it cannot clash with a provider declared by a plugin. */
class AnvilFileProvider : FileProvider()

/**
 * Records and plays voice notes, and opens files people send.
 *
 * Separate from [AudioAdapter], which carries live calls. Both want the
 * microphone, so the Dart side never uses this during a call or in a room.
 */
class ChatMedia(
    private val activity: Activity,
    private val permissions: PermissionQueue,
) {
    private val main = Handler(Looper.getMainLooper())
    private val audio = activity.getSystemService(AudioManager::class.java)
    private var channel: MethodChannel? = null

    private var recorder: MediaRecorder? = null
    private var recording: File? = null
    private var recordingSince = 0L

    private var player: MediaPlayer? = null
    private var playingPath: String? = null
    private var focus: AudioFocusRequest? = null
    private var ticking: Runnable? = null

    private val onFocusChange = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS ||
            change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
        ) {
            channel?.invokeMethod("interrupted", null)
        }
    }

    fun connect(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "dev.anvil/media").apply {
            setMethodCallHandler(::handle)
        }
    }

    fun disconnect() {
        channel?.setMethodCallHandler(null)
        channel = null
        stopRecording()
        player?.release()
        player = null
        stopTicking()
        releaseFocus()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path").orEmpty()
        when (call.method) {
            "startRecording" -> result.success(startRecording())
            "stopRecording" -> result.success(stopRecording())
            "play" -> result.success(play(path, call.argument<Int>("positionMs") ?: 0))
            "pause" -> {
                pause()
                result.success(null)
            }
            "open" -> result.success(open(path))
            else -> result.notImplemented()
        }
    }

    // --- recording ----------------------------------------------------------

    private fun startRecording(): String {
        if (!Permissions.hasMicrophone(activity)) {
            // Whoever was holding the button lets go to answer, so do not start.
            permissions.request(Manifest.permission.RECORD_AUDIO, REQUEST_MICROPHONE)
            return "asked"
        }
        pause()
        val file = File(activity.cacheDir, "voice-${UUID.randomUUID()}.m4a")
        @Suppress("DEPRECATION")
        val recorder =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(activity)
            else MediaRecorder()
        try {
            recorder.setAudioSource(MediaRecorder.AudioSource.MIC)
            recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            recorder.setAudioChannels(1)
            recorder.setAudioSamplingRate(44_100)
            recorder.setAudioEncodingBitRate(48_000)
            recorder.setOutputFile(file.path)
            recorder.prepare()
            requestFocus()
            recorder.start()
        } catch (error: Exception) {
            Log.e(TAG, "could not record a voice note", error)
            recorder.release()
            file.delete()
            releaseFocus()
            return "failed"
        }
        this.recorder = recorder
        recording = file
        recordingSince = System.nanoTime()
        every(100) {
            val loudest = max(recorder.maxAmplitude, 1) / Short.MAX_VALUE.toDouble()
            channel?.invokeMethod("level", 20 * log10(loudest))
        }
        return "recording"
    }

    private fun stopRecording(): Map<String, Any>? {
        val recorder = recorder ?: return null
        val file = recording ?: return null
        this.recorder = null
        recording = null
        stopTicking()
        val duration = (System.nanoTime() - recordingSince) / 1_000_000
        val finished = try {
            recorder.stop()
            true
        } catch (error: RuntimeException) {
            // Stopped before anything was captured.
            file.delete()
            false
        }
        recorder.release()
        releaseFocus()
        return if (finished) mapOf("path" to file.path, "durationMs" to duration) else null
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQUEST_MICROPHONE) return
        if (grantResults.firstOrNull() != PackageManager.PERMISSION_GRANTED) {
            channel?.invokeMethod("denied", null)
        }
    }

    // --- playback -----------------------------------------------------------

    private fun play(path: String, positionMs: Int): Boolean {
        if (playingPath != path || player == null) {
            player?.release()
            player = null
            val fresh = MediaPlayer()
            try {
                fresh.setAudioAttributes(ATTRIBUTES)
                fresh.setDataSource(path)
                fresh.prepare()
            } catch (error: IOException) {
                Log.w(TAG, "could not play a voice note", error)
                fresh.release()
                return false
            } catch (error: IllegalStateException) {
                Log.w(TAG, "could not play a voice note", error)
                fresh.release()
                return false
            }
            fresh.setOnCompletionListener {
                stopTicking()
                releaseFocus()
                channel?.invokeMethod("finished", null)
            }
            player = fresh
            playingPath = path
        }
        val player = player ?: return false
        requestFocus()
        player.seekTo(positionMs)
        player.start()
        every(50) {
            if (player.isPlaying) channel?.invokeMethod("position", player.currentPosition)
        }
        return true
    }

    private fun pause() {
        val player = player ?: return
        if (!player.isPlaying) return
        player.pause()
        stopTicking()
        releaseFocus()
    }

    private fun requestFocus() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || focus != null) return
        focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(ATTRIBUTES)
            .setOnAudioFocusChangeListener(onFocusChange, main)
            .build()
            .also(audio::requestAudioFocus)
    }

    /** Lets music that was playing carry on. */
    private fun releaseFocus() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        focus?.let(audio::abandonAudioFocusRequest)
        focus = null
    }

    private fun every(millis: Long, action: () -> Unit) {
        stopTicking()
        ticking = object : Runnable {
            override fun run() {
                action()
                main.postDelayed(this, millis)
            }
        }.also { main.postDelayed(it, millis) }
    }

    private fun stopTicking() {
        ticking?.let(main::removeCallbacks)
        ticking = null
    }

    // --- opening files ------------------------------------------------------

    private fun open(path: String): Boolean {
        val file = File(path)
        val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
        return try {
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.files", file)
            activity.startActivity(
                Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, type ?: "*/*")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
            )
            true
        } catch (error: ActivityNotFoundException) {
            Log.w(TAG, "nothing can open a ${file.extension} file", error)
            false
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "file is outside the shared folder", error)
            false
        }
    }

    private companion object {
        const val TAG = "AnvilChatMedia"
        const val REQUEST_MICROPHONE = 4104
        val ATTRIBUTES: AudioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
    }
}
