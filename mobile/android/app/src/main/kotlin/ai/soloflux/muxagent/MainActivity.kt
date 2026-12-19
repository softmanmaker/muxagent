package ai.soloflux.muxagent

import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

class MainActivity : FlutterActivity() {
    private var callback: ConnectivityManager.NetworkCallback? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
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
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
