package com.sharecare.sharecare// <-- change to your app's package (see MainActivity.kt)

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

/** Lists launchable apps and returns their APK paths and icons to Dart. */
class InstalledAppsChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "list" -> run(result) { listApps() }
            "icon" -> {
                val pkg = call.argument<String>("packageName")
                if (pkg == null) result.error("bad_args", "packageName missing", null)
                else run(result) { icon(pkg) }
            }
            else -> result.notImplemented()
        }
    }

    private fun run(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val value = block()
                main.post { result.success(value) }
            } catch (e: Exception) {
                main.post { result.error("failed", e.message, null) }
            }
        }
    }

    private fun listApps(): List<Map<String, Any?>> {
        val pm = context.packageManager
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val seen = HashSet<String>()
        val out = ArrayList<Map<String, Any?>>()

        for (info in pm.queryIntentActivities(launcher, 0)) {
            val app = info.activityInfo.applicationInfo
            val pkg = app.packageName
            if (pkg == context.packageName || !seen.add(pkg)) continue

            val paths = ArrayList<String>()
            app.sourceDir?.let { paths.add(it) }
            app.splitSourceDirs?.let { paths.addAll(it) }
            if (paths.isEmpty()) continue

            var size = 0L
            for (p in paths) size += File(p).length()

            val version = try {
                pm.getPackageInfo(pkg, 0).versionName ?: ""
            } catch (e: Exception) { "" }

            val isSystem = (app.flags and ApplicationInfo.FLAG_SYSTEM) != 0 &&
                (app.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) == 0

            out.add(mapOf(
                "packageName" to pkg,
                "name" to app.loadLabel(pm).toString(),
                "versionName" to version,
                "apkPaths" to paths,
                "size" to size,
                "isSystem" to isSystem,
            ))
        }
        return out
    }

    private fun icon(pkg: String): ByteArray? {
        val drawable = context.packageManager.getApplicationIcon(pkg)
        val px = 96
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        drawable.setBounds(0, 0, px, px)
        drawable.draw(canvas)
        val stream = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 100, stream)
        return stream.toByteArray()
    }
}
