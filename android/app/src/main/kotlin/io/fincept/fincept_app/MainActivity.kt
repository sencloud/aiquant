package io.fincept.fincept_app

import android.content.ActivityNotFoundException
import android.content.Intent
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class XiArtifactFileProvider : FileProvider()

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "cn.singzquant.aiquant/doc_preview"
        ).setMethodCallHandler { call, result ->
            if (call.method == "openFile") {
                result.success(openFile(call.argument("path"), call.argument("mimeType")))
            } else {
                result.notImplemented()
            }
        }
    }

    private fun openFile(path: String?, mimeType: String?): Boolean {
        if (path.isNullOrBlank() || mimeType.isNullOrBlank()) return false
        val file = File(path)
        if (!file.isFile) return false

        return try {
            val uri = FileProvider.getUriForFile(this, "$packageName.xi_artifacts", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mimeType)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            // 直接启动，避免 Android 11+ 的包可见性限制导致误判没有阅读器。
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        }
    }
}
