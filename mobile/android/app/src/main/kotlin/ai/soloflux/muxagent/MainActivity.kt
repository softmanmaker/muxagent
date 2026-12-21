package ai.soloflux.muxagent

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import io.flutter.plugin.common.MethodChannel
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

class MainActivity : FlutterActivity() {
    private var download: DownloadDestination? = null

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == DownloadDestination.REQUEST) {
            download?.selected(resultCode, data)
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private var callback: ConnectivityManager.NetworkCallback? = null

    private var verification: MethodChannel? = null
    private val verificationChannel = "muxagent.verification"

    private fun takeVerification(intent: Intent?): Map<String, String>? {
        if (intent?.action != verificationChannel) return null
        val machine = intent.getStringExtra("machine_id") ?: return null
        val ref = intent.getStringExtra("ref")?.split('.') ?: return null
        if (ref.size != 2) return null
        intent.action = null
        return mapOf("machine_id" to machine, "nonce" to ref[0], "encrypted_id" to ref[1])
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        takeVerification(intent)?.let { verification?.invokeMethod("open", it) }
    }

    private fun showVerification(machine: String, ref: String, tag: String, text: String) {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val manager = getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                verificationChannel, "Device verification", NotificationManager.IMPORTANCE_HIGH))
            Notification.Builder(this, verificationChannel)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val tap = Intent(this, MainActivity::class.java).setAction(verificationChannel)
            .putExtra("machine_id", machine).putExtra("ref", ref)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val pending = PendingIntent.getActivity(this, ref.hashCode(), tap,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        manager.notify(tag, 1, builder.setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("MuxAgent").setContentText(text).setContentIntent(pending)
            .setAutoCancel(true).setVisibility(Notification.VISIBILITY_PRIVATE).build())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        download = DownloadDestination(this, flutterEngine.dartExecutor.binaryMessenger)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        verification = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, verificationChannel).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "init" -> {
                        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 913)
                        }
                        result.success(takeVerification(intent))
                    }
                    "show" -> {
                        showVerification(call.argument<String>("machine")!!, call.argument<String>("ref")!!,
                            call.argument<String>("tag")!!, call.argument<String>("text")!!)
                        result.success(null)
                    }
                    "cancel" -> {
                        getSystemService(NotificationManager::class.java).cancel(call.argument<String>("tag"), 1)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        val manager = getSystemService(ConnectivityManager::class.java)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "muxagent/network")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    onCancel(null)
                    val listener = object : ConnectivityManager.NetworkCallback() {
                        private fun update() {
                            runOnUiThread {
                                if (callback === this) events.success(manager.activeNetwork?.toString() ?: "offline")
                            }
                        }
                        override fun onAvailable(network: Network) = update()
                        override fun onLost(network: Network) = update()
                    }
                    callback = listener
                    manager.registerDefaultNetworkCallback(listener)
                    events.success(manager.activeNetwork?.toString() ?: "offline")
                }
                override fun onCancel(arguments: Any?) {
                    callback?.let { manager.unregisterNetworkCallback(it) }
                    callback = null
                }
            })
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        callback?.let { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) }
        callback = null
        download?.dispose()
        download = null
        verification?.setMethodCallHandler(null)
        verification = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
