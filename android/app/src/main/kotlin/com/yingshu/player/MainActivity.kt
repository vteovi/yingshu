package com.yingshu.player

import android.app.PictureInPictureParams
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.util.Rational
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val externalChannelName = "com.yingshu.player/external_player"
    private val pipChannelName = "com.yingshu.player/pip"
    private val filesChannelName = "com.yingshu.player/files"
    private val screenChannelName = "com.yingshu.player/screen"
    private var pipChannel: MethodChannel? = null
    private var filesChannel: MethodChannel? = null

    /** 系统「保存到文件」流程的挂起内容：等用户选完目录再写盘。 */
    private var pendingText: String? = null
    private var pendingResult: MethodChannel.Result? = null
    private val exportRequestCode = 5001

    /** 系统「打开文件」流程的挂起回调：等用户选完文件再读文本。 */
    private var importResult: MethodChannel.Result? = null
    private val importRequestCode = 5002

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, externalChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> {
                        val url = call.argument<String>("url")
                        val title = call.argument<String>("title") ?: "用其他播放器打开"
                        val pkg = call.argument<String>("package") ?: ""
                        if (url.isNullOrBlank()) {
                            result.error("bad_args", "url is empty", null)
                        } else {
                            try {
                                result.success(openExternal(url, title, pkg))
                            } catch (e: Exception) {
                                result.error("failed", e.message ?: "no player found", null)
                            }
                        }
                    }
                    // 设置页要列出「能接住视频地址」的应用，供用户预先指定
                    "listExternalPlayers" -> result.success(listExternalPlayers())
                    else -> result.notImplemented()
                }
            }

        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, pipChannelName)
        pipChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "isSupported" -> result.success(pipSupported())
                "enter" -> {
                    val aspect = call.argument<Double>("aspectRatio") ?: (16.0 / 9.0)
                    result.success(enterPip(aspect))
                }
                "updateAspect" -> {
                    val aspect = call.argument<Double>("aspectRatio") ?: (16.0 / 9.0)
                    result.success(updatePipAspect(aspect))
                }
                else -> result.notImplemented()
            }
        }

        // 导出文件：走系统的「另存为」界面（SAF），用户自己挑目录。
        filesChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, filesChannelName)
        filesChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "exportText" -> {
                    val content = call.argument<String>("content")
                    val fileName = call.argument<String>("fileName") ?: "export.json"
                    val mime = call.argument<String>("mime") ?: "application/octet-stream"
                    if (content == null) {
                        result.error("bad_args", "content is empty", null)
                    } else {
                        startExport(fileName, mime, content, result)
                    }
                }
                "importText" -> {
                    val mime = call.argument<String>("mime") ?: "application/json"
                    startImport(mime, result)
                }
                else -> result.notImplemented()
            }
        }

        // 播放时保持屏幕常亮，避免系统自动锁屏。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, screenChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "keepOn" -> {
                        val on = call.argument<Boolean>("on") ?: false
                        runOnUiThread {
                            if (on) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun startExport(
        fileName: String,
        mime: String,
        content: String,
        result: MethodChannel.Result
    ) {
        val previous = pendingResult
        pendingResult?.success(null)
        pendingResult = result
        pendingText = content
        if (previous != null) return
        try {
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mime
                putExtra(Intent.EXTRA_TITLE, fileName)
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            }
            startActivityForResult(intent, exportRequestCode)
        } catch (e: Exception) {
            pendingResult = null
            pendingText = null
            result.error("failed", e.message ?: "cannot open system file picker", null)
        }
    }

    /** 打开系统文件选择器读一个文本文件（备份恢复用）。 */
    private fun startImport(mime: String, result: MethodChannel.Result) {
        importResult?.success(null)
        importResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                // 有些文件管理器给 json 文件打的 MIME 是 octet-stream，放宽成任意类型
                type = "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(mime, "text/plain", "application/json"))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivityForResult(intent, importRequestCode)
        } catch (e: Exception) {
            importResult = null
            result.error("failed", e.message ?: "cannot open system file picker", null)
        }
    }

    @Deprecated("用于兼容旧版 Activity 结果回调")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == importRequestCode) {
            val callback = importResult
            importResult = null
            if (callback == null) return
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                callback.success(null) // 用户取消
                return
            }
            try {
                val text = contentResolver.openInputStream(uri)?.use { input ->
                    input.readBytes().toString(Charsets.UTF_8)
                }
                if (text == null) {
                    callback.error("failed", "无法读取这个文件", null)
                } else {
                    callback.success(text)
                }
            } catch (e: Exception) {
                callback.error("failed", e.message ?: "read failed", null)
            }
            return
        }
        if (requestCode != exportRequestCode) return
        val callback = pendingResult
        val text = pendingText
        pendingResult = null
        pendingText = null
        if (callback == null) return
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null || text == null) {
            callback.success(null) // 用户取消
            return
        }
        try {
            contentResolver.openOutputStream(uri, "wt")?.use { out ->
                out.write(text.toByteArray(Charsets.UTF_8))
                out.flush()
            }
            callback.success(uri.toString())
        } catch (e: Exception) {
            callback.error("failed", e.message ?: "write failed", null)
        }
    }

    private fun pipSupported(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
            packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    }

    /** 进入系统画中画。ratio 为视频宽高比，小于 1 即竖屏小窗。 */
    private fun enterPip(aspect: Double): Boolean {
        if (!pipSupported()) return false
        // Android 允许的范围约 1/2.39 ~ 2.39，先夹一下再转 Rational
        val clamped = aspect.coerceIn(1.0 / 2.39, 2.39)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val params = PictureInPictureParams.Builder()
                    .setAspectRatio(Rational((clamped * 1000).toInt(), 1000))
                    .build()
                enterPictureInPictureMode(params)
                true
            } else {
                @Suppress("DEPRECATION")
                enterPictureInPictureMode()
                true
            }
        } catch (e: Exception) {
            false
        }
    }

    /**
     * 播放中途画面比例变了（16:9 片头广告 → 9:16 正片）时同步画中画窗口的比例。
     *
     * 系统只会在 [PictureInPictureParams] 变化时重算小窗尺寸，所以正片来了要主动
     * 重新 setPictureInPictureParams，小窗才能从横的变成竖的，而不是在 16:9 的窗口里
     * 给竖屏画面留两条黑边。不在画中画里调用也无害：那只是把「下次进入时」的比例更新掉。
     */
    private fun updatePipAspect(aspect: Double): Boolean {
        if (!pipSupported()) return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                // Android 允许的范围约 1/2.39 ~ 2.39，先夹一下再转 Rational
                val clamped = aspect.coerceIn(1.0 / 2.39, 2.39)
                val builder = PictureInPictureParams.Builder()
                    .setAspectRatio(Rational((clamped * 1000).toInt(), 1000))
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    // Android 12+ 支持小窗动画式重排，横→竖不会闪一下
                    builder.setSeamlessResizeEnabled(true)
                }
                setPictureInPictureParams(builder.build())
                true
            } else {
                false
            }
        } catch (e: Exception) {
            false
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipChannel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }

    /** 交给系统选播放器：VLC / MX Player / 系统播放器都会出现在候选里。 */
    private fun openExternal(url: String, title: String, targetPackage: String): String {
        val intents = videoViewIntents(url, title)

        // 用户在设置里指定了播放器：直接调起它，不再弹系统选择器
        if (targetPackage.isNotBlank()) {
            if (targetPackage == packageName) return "no_player"
            for (intent in intents) {
                @Suppress("DEPRECATION")
                val matched = packageManager.queryIntentActivities(intent, 0)
                    .any { it.activityInfo.packageName == targetPackage }
                if (!matched) continue
                return try {
                    startActivity(Intent(intent).apply { setPackage(targetPackage) })
                    "ok"
                } catch (e: Exception) {
                    "no_player"
                }
            }
            // 指定了但接不住这个地址：明确告诉用户去设置里重选，不静默退回选择器
            return "no_player"
        }

        for (intent in intents) {
            @Suppress("DEPRECATION")
            val matched = packageManager.queryIntentActivities(intent, 0).isNotEmpty()
            if (!matched) continue
            return try {
                startActivity(Intent.createChooser(intent, "选择播放器"))
                "ok"
            } catch (e: Exception) {
                "error"
            }
        }
        return "no_app"
    }

    /**
     * 多种 mime 组合：正规播放器声明 video 通配 mime，m3u8 播放器常只声明
     * application/x-mpegURL，浏览器之类只认 scheme，所以都试一遍。
     */
    private fun videoViewIntents(url: String, title: String): List<Intent> {
        val uri = Uri.parse(url)
        val mimes = listOf(
            "video/*",
            "application/x-mpegURL",
            "application/vnd.apple.mpegurl",
            "*/*"
        )
        val intents = mimes.map { mime ->
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (title.isNotBlank()) putExtra("title", title)
            }
        }.toMutableList()
        intents.add(
            Intent(Intent.ACTION_VIEW).apply {
                setData(uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (title.isNotBlank()) putExtra("title", title)
            }
        )
        return intents
    }

    /**
     * 列出设备上能接住视频地址的应用（设置页「外部播放器」用）。
     * Android 11+ 的包可见性靠 manifest 的 queries 放行；这里按同一组
     * mime / scheme 查询并去重，按应用名排序。
     */
    private fun listExternalPlayers(): List<Map<String, String>> {
        val found = LinkedHashMap<String, String>()
        val sample = "http://example.com/video.m3u8"
        for (intent in videoViewIntents(sample, "")) {
            @Suppress("DEPRECATION")
            val matches = packageManager.queryIntentActivities(intent, 0)
            for (info in matches) {
                val pkg = info.activityInfo.packageName
                if (pkg.isBlank() || pkg == packageName || found.containsKey(pkg)) continue
                val label = try {
                    info.loadLabel(packageManager).toString()
                } catch (e: Exception) {
                    ""
                }
                found[pkg] = label.ifBlank { pkg }
            }
        }
        return found.entries
            .sortedBy { it.value.lowercase() }
            .map { mapOf("package" to it.key, "label" to it.value) }
    }
}
