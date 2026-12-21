package ai.soloflux.muxagent

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.OutputStream
import java.util.concurrent.Executors

// ACTION_CREATE_DOCUMENT grants access to the single document the user creates.
class DownloadDestination(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "muxagent/download")
    private val worker = Executors.newSingleThreadExecutor()
    private var picker: MethodChannel.Result? = null
    private val resolver = activity.contentResolver
    private var uri: Uri? = null
    private var output: OutputStream? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pick" -> {
                    if (picker != null) {
                        result.error("busy", "Picker already open", null)
                    } else {
                        picker = result
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("application/octet-stream")
                            .putExtra(Intent.EXTRA_TITLE, call.arguments as String)
                        try {
                            activity.startActivityForResult(intent, REQUEST)
                        } catch (e: Exception) {
                            picker = null
                            result.error("picker", e.message, null)
                        }
                    }
                }
                "write" -> run(result) {
                    checkNotNull(output).write(call.arguments as ByteArray)
                }
                "finish" -> run(result) {
                    checkNotNull(output).close()
                    output = null
                    uri = null
                }
                "abort" -> run(result) { abort() }
                else -> result.notImplemented()
            }
        }
    }

    fun selected(code: Int, data: Intent?) {
        val result = picker ?: return
        picker = null
        val target = data?.data
        if (code != Activity.RESULT_OK || target == null) {
            result.success(false)
            return
        }
        run(result, true) {
            uri = target
            output = checkNotNull(resolver.openOutputStream(target, "w"))
        }
    }

    private fun run(result: MethodChannel.Result, value: Boolean? = null, block: () -> Unit) {
        worker.execute {
            try {
                block()
                result.success(value)
            } catch (e: Exception) {
                abort()
                result.error("write", e.message, null)
            }
        }
    }

    private fun abort() {
        runCatching { output?.close() }
        output = null
        uri?.let { runCatching { DocumentsContract.deleteDocument(resolver, it) } }
        uri = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        picker?.success(false)
        picker = null
        worker.execute { abort() }
        worker.shutdown()
    }

    companion object { const val REQUEST = 9173 }
}
