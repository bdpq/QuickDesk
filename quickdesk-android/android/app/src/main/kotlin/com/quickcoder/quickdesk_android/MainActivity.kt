package com.quickcoder.quickdesk_android

import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import android.text.TextUtils
import android.view.Display
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.webrtc.PeerConnectionFactory
import rikka.shizuku.Shizuku
import java.io.File

/**
 * 注册六个平台通道：
 *   quickdesk/screen_capture —— 屏幕采集前台服务的启停
 *   quickdesk/host_identity  —— Chromium SPAKE2 Host 证书（见 HostIdentity）
 *   quickdesk/input          —— 被控端输入注入（见 InputRouter）+ 权限引导
 *   quickdesk/webrtc_config  —— 注入 WebRTC field trials（被控端 playout-delay）
 *   quickdesk/file_store     —— 被控端接收文件发布到系统下载目录
 *   quickdesk/file_picker    —— 被控端"下载文件"时挑选本地文件
 */
class MainActivity : FlutterActivity() {

    private var inputChannel: MethodChannel? = null
    private var screenChannel: MethodChannel? = null
    private var displayManager: DisplayManager? = null

    // 被控端"下载文件"选择结果：每次请求独立登记，避免插件静态状态卡死。
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingPickTimeout: Runnable? = null
    private var pendingPickWatchdog: Runnable? = null
    private var pendingPickResumeCheck: Runnable? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    // 本页是否可见。只有前台才能可靠弹出系统选择器：后台/锁屏时系统会拦截
    // Activity 启动，选择页停在任务栈里永不返回——旧实现"无法选中"的根因。
    private var activityResumed = false

    // 屏幕旋转/分辨率变化 → 通知 Dart 重发 VideoLayout（被控端坐标系随之更新）
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {}
        override fun onDisplayChanged(displayId: Int) {
            if (displayId != Display.DEFAULT_DISPLAY) return
            val (w, h) = realScreenSize()
            screenChannel?.invokeMethod("displayChanged", mapOf("width" to w, "height" to h))
        }
    }

    private val permissionListener =
        Shizuku.OnRequestPermissionResultListener { _, grantResult ->
            if (grantResult == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                ShizukuInputInjector.bind()
            }
            inputChannel?.invokeMethod("shizukuPermissionResult", grantResult == 0)
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        ShizukuInputInjector.init(applicationContext)
        try {
            Shizuku.addRequestPermissionResultListener(permissionListener)
        } catch (_: Throwable) {
        }

        val screenCh = MethodChannel(messenger, CHANNEL_SCREEN)
        screenChannel = screenCh
        displayManager = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
        displayManager?.registerDisplayListener(displayListener, null)
        screenCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "startService" -> {
                    ScreenCaptureService.start(applicationContext) { errorMessage ->
                        if (errorMessage == null) {
                            result.success(true)
                        } else {
                            result.error(
                                "SCREEN_CAPTURE_SERVICE_START_FAILED",
                                errorMessage,
                                null,
                            )
                        }
                    }
                }
                "stopService" -> {
                    ScreenCaptureService.stop(applicationContext)
                    result.success(true)
                }
                "getScreenSize" -> {
                    val (w, h) = realScreenSize()
                    result.success(mapOf("width" to w, "height" to h))
                }
                else -> result.notImplemented()
            }
        }

        val webrtcConfigCh = MethodChannel(messenger, CHANNEL_WEBRTC_CONFIG)
        webrtcConfigCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "applyFieldTrials" -> {
                    try {
                        // 前置条件：flutter_webrtc 已完成 PeerConnectionFactory.initialize
                        // （由 Dart 侧 WebRTC.initialize() 保证，它同时加载了 native 库，
                        // 但会把 field trials 重置为空串）。这里重新注入，且必须发生在
                        // 首个视频发送流创建（媒体协商）之前。
                        PeerConnectionFactory.initializeFieldTrials(WEBRTC_FIELD_TRIALS)
                        result.success(true)
                    } catch (error: Throwable) {
                        result.error(
                            "FIELD_TRIALS_FAILED",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
                else -> result.notImplemented()
            }
        }

        val identityCh = MethodChannel(messenger, CHANNEL_HOST_IDENTITY)
        identityCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "getCertificate" -> {
                    Thread({
                        try {
                            val certificate = HostIdentity.getOrCreateCertificate()
                            runOnUiThread { result.success(certificate) }
                        } catch (error: Throwable) {
                            runOnUiThread {
                                result.error(
                                    "HOST_IDENTITY_UNAVAILABLE",
                                    error.message ?: error.javaClass.simpleName,
                                    null,
                                )
                            }
                        }
                    }, "quickdesk-host-identity").start()
                }
                else -> result.notImplemented()
            }
        }

        val fileStoreCh = MethodChannel(messenger, CHANNEL_FILE_STORE)
        fileStoreCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "publishToDownloads" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val displayName = call.argument<String>("displayName")
                    // null → 被控端沿用 Download/QuickDesk；"" → 主控端下载到 Download 根目录
                    val subDir = call.argument<String>("subDir")
                    if (sourcePath.isNullOrEmpty() || displayName.isNullOrEmpty()) {
                        result.success(null)
                    } else {
                        Thread({
                            val published = try {
                                FileStore.publishToDownloads(
                                    applicationContext,
                                    sourcePath,
                                    displayName,
                                    subDir,
                                )
                            } catch (_: Throwable) {
                                null
                            }
                            runOnUiThread { result.success(published) }
                        }, "quickdesk-file-store").start()
                    }
                }
                else -> result.notImplemented()
            }
        }

        val filePickerCh = MethodChannel(messenger, CHANNEL_FILE_PICKER)
        filePickerCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFile" -> requestPickFile(result)
                else -> result.notImplemented()
            }
        }

        val inputCh = MethodChannel(messenger, CHANNEL_INPUT)
        inputChannel = inputCh
        inputCh.setMethodCallHandler { call, result ->
            when (call.method) {
                // ---- 无障碍 ----
                "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled())
                "openAccessibilitySettings" -> {
                    startActivity(
                        Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                    result.success(true)
                }
                // ---- Shizuku ----
                "isShizukuRunning" -> result.success(ShizukuInputInjector.isShizukuRunning())
                "hasShizukuPermission" -> result.success(ShizukuInputInjector.hasPermission())
                "isShizukuAvailable" -> result.success(ShizukuInputInjector.isAvailable())
                "requestShizukuPermission" -> {
                    ShizukuInputInjector.requestPermission()
                    result.success(true)
                }
                "bindShizuku" -> {
                    ShizukuInputInjector.bind()
                    result.success(true)
                }
                // ---- 注入（自动选后端）----
                "injectMouse" -> {
                    InputRouter.routeMouse(
                        call.argument<Int>("x") ?: 0,
                        call.argument<Int>("y") ?: 0,
                        call.argument<Int>("button") ?: 0,
                        call.argument<Int>("buttonDown") ?: -1,
                        (call.argument<Double>("wheelDeltaY") ?: 0.0).toFloat(),
                        result,
                    )
                }
                "injectKey" -> {
                    InputRouter.routeKey(
                        call.argument<Int>("usbKeycode") ?: 0,
                        call.argument<Boolean>("pressed") ?: false,
                        result,
                    )
                }
                "injectText" -> {
                    InputRouter.routeText(call.argument<String>("text") ?: "", result)
                }
                "globalAction" -> {
                    val svc = InputAccessibilityService.instance
                    if (svc == null) {
                        result.error("NO_A11Y", "Accessibility service not running", null)
                    } else {
                        when (call.argument<String>("action")) {
                            "back" -> svc.performBack()
                            "home" -> svc.performHome()
                            "recents" -> svc.performRecents()
                        }
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 处理被控端发起的"挑选本地文件"请求。
     *
     * 前台检查是必要的前置条件：Android 会拦截后台 Activity 启动，锁屏时也
     * 无法展示选择页。此时若仍然 launch，选择页会停留在后台任务栈且永远不
     * 返回结果——正是旧实现"无法选中"的根因。直接返回明确错误，由 Dart 层
     * 提示用户先把 QuickDesk 切到前台并解锁。
     */
    /**
     * 选文件链路的原生诊断日志。
     *
     * vivo 等 ROM 会屏蔽 logcat，这里同时写入应用私有文件，可用以下命令读取：
     * `adb shell run-as com.quickcoder.quickdesk_android.dev cat files/quickdesk_pick.log`
     */
    private fun pickTrace(message: String) {
        try {
            val file = File(filesDir, "quickdesk_pick.log")
            if (file.length() > 256 * 1024) file.writeText("")
            file.appendText("${System.currentTimeMillis()} $message\n")
        } catch (_: Throwable) {
        }
    }

    /** 记录前台/亮屏/锁屏状态，用于判断系统为何拦截选择页启动。 */
    private fun pickEnvironment(): String {
        val interactive = try {
            (getSystemService(Context.POWER_SERVICE) as? PowerManager)?.isInteractive
        } catch (_: Throwable) {
            null
        }
        val keyguardLocked = try {
            (getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager)?.isKeyguardLocked
        } catch (_: Throwable) {
            null
        }
        return "resumed=$activityResumed focus=${hasWindowFocus()} " +
            "interactive=$interactive keyguardLocked=$keyguardLocked"
    }

    private fun requestPickFile(result: MethodChannel.Result) {
        pickTrace("request pending=${pendingPickResult != null} ${pickEnvironment()}")
        if (pendingPickResult != null) {
            pickTrace("reject already_active")
            result.error("already_active", "上一次文件选择仍在等待结果", null)
            return
        }
        if (!activityResumed) {
            pickTrace("reject not_foreground ${pickEnvironment()}")
            result.error("not_foreground", "手机端 QuickDesk 不在前台或已锁屏", null)
            return
        }
        pendingPickResult = result
        val timeout = Runnable {
            val pending = pendingPickResult ?: return@Runnable
            pickTrace("timeout ${pickEnvironment()}")
            clearPendingPick()
            pending.error("timeout", "选择文件超时", null)
        }
        pendingPickTimeout = timeout
        mainHandler.postDelayed(timeout, PICK_TIMEOUT_MS)
        // 启动看门狗：若 3 秒后本页仍持有焦点，说明选择页被系统静默拦截
        // （后台/锁屏启动限制），立即返回明确错误，避免用户面对无限等待。
        val watchdog = Runnable {
            val pending = pendingPickResult ?: return@Runnable
            if (activityResumed && hasWindowFocus()) {
                pickTrace("picker not shown ${pickEnvironment()}")
                clearPendingPick()
                pending.error(
                    "picker_blocked",
                    "无法弹出系统文件选择器，请解锁手机并将 QuickDesk 切到前台后重试",
                    null,
                )
            }
        }
        pendingPickWatchdog = watchdog
        mainHandler.postDelayed(watchdog, PICK_LAUNCH_CHECK_MS)
        try {
            // 用 ACTION_OPEN_DOCUMENT（SAF 文档浏览）而非 GET_CONTENT：
            // 前者会展示完整的文件夹层级，可在 Download/内部存储等目录里浏览；
            // GET_CONTENT 在部分 ROM 上默认停在“最近/云端”，不方便选文件夹里的文件。
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
            }
            startActivityForResult(intent, REQUEST_PICK_FILE)
            pickTrace("launched ${pickEnvironment()}")
        } catch (error: Throwable) {
            pickTrace("launch failed: $error")
            clearPendingPick()
            result.error(
                "launch_failed",
                error.message ?: error.javaClass.simpleName,
                null,
            )
        }
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        pickTrace("onResume ${pickEnvironment()}")
        // 选择页关闭时正常情况下先回调 onActivityResult、再 onResume。若本页
        // 恢复后挂起请求仍在（个别 ROM 直接恢复页面而不回调结果），延迟确认
        // 后主动清理，否则后续每次请求都会永远收到 already_active。
        if (pendingPickResult != null) {
            val check = Runnable {
                val pending = pendingPickResult ?: return@Runnable
                pickTrace("pending not resolved after resume ${pickEnvironment()}")
                clearPendingPick()
                pending.error("picker_closed", "文件选择已关闭，请重试", null)
            }
            pendingPickResumeCheck?.let { mainHandler.removeCallbacks(it) }
            pendingPickResumeCheck = check
            mainHandler.postDelayed(check, PICK_RESULT_GRACE_MS)
        }
    }

    override fun onPause() {
        pickTrace("onPause ${pickEnvironment()}")
        activityResumed = false
        super.onPause()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_PICK_FILE) {
            pickTrace("result code=$resultCode data=${data?.data}")
            val uri = if (resultCode == android.app.Activity.RESULT_OK) data?.data else null
            handlePickedUri(uri)
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun handlePickedUri(uri: Uri?) {
        val pending = pendingPickResult
        pickTrace("handlePicked pending=${pending != null} uri=$uri")
        if (pending == null) return
        clearPendingPick()
        if (uri == null) {
            pending.success(null) // 用户取消
            return
        }
        Thread({
            val path = try {
                copyPickedFileToCache(uri)
            } catch (error: Throwable) {
                pickTrace("copy failed: $error")
                null
            }
            pickTrace("copied path=$path")
            runOnUiThread {
                if (path == null) {
                    pending.error("copy_failed", "无法读取所选文件", null)
                } else {
                    pending.success(path)
                }
            }
        }, "quickdesk-file-pick").start()
    }

    private fun clearPendingPick() {
        pendingPickResult = null
        pendingPickTimeout?.let { mainHandler.removeCallbacks(it) }
        pendingPickTimeout = null
        pendingPickWatchdog?.let { mainHandler.removeCallbacks(it) }
        pendingPickWatchdog = null
        pendingPickResumeCheck?.let { mainHandler.removeCallbacks(it) }
        pendingPickResumeCheck = null
    }

    /** 把 SAF 返回的 content:// 复制到 cache，供 Dart 侧按普通文件路径读取。 */
    private fun copyPickedFileToCache(uri: Uri): String? {
        val dir = File(cacheDir, "host_pick").apply { mkdirs() }
        // 每次选择前清掉上一次的副本，避免缓存无限增长。
        dir.listFiles()?.forEach { file -> runCatching { file.delete() } }
        val displayName = queryDisplayName(uri) ?: "picked_${System.currentTimeMillis()}"
        val safeName = displayName.replace(Regex("[\\\\/:*?\"<>|]"), "_")
        val target = File(dir, safeName)
        contentResolver.openInputStream(uri)?.use { input ->
            target.outputStream().use { output -> input.copyTo(output) }
        } ?: return null
        return target.absolutePath
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0) cursor.getString(index) else null
            }
        } catch (_: Throwable) {
            null
        }
    }

    /** 真实屏幕像素尺寸（含旋转），供 flutter_webrtc 采集尺寸缺失时兜底。 */
    private fun realScreenSize(): Pair<Int, Int> {
        return try {
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
                val bounds = windowManager.currentWindowMetrics.bounds
                Pair(bounds.width(), bounds.height())
            } else {
                val metrics = android.util.DisplayMetrics()
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay.getRealMetrics(metrics)
                Pair(metrics.widthPixels, metrics.heightPixels)
            }
        } catch (_: Throwable) {
            Pair(0, 0)
        }
    }

    /** 检查本应用的无障碍服务是否已被用户启用。 */
    private fun isAccessibilityEnabled(): Boolean {
        // 不能用 "$packageName/$packageName.InputAccessibilityService"：
        // Manifest 里的相对类名按 namespace 展开，Kotlin 类始终在
        // com.quickcoder.quickdesk_android 包下。dev 并行包把 applicationId
        // 改成 ...dev 后，拼出来的组件名与系统记录的不一致，会永远返回 false。
        val serviceClass = InputAccessibilityService::class.java
        val expected = ComponentName(packageName, serviceClass.name).flattenToString()
        val shortForm = "$packageName/.${serviceClass.simpleName}"
        val enabled = try {
            Settings.Secure.getInt(contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED)
        } catch (e: Settings.SettingNotFoundException) {
            0
        }
        if (enabled != 1) return false
        val services = Settings.Secure.getString(
            contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ) ?: return false
        val splitter = TextUtils.SimpleStringSplitter(':')
        splitter.setString(services)
        for (component in splitter) {
            if (component.equals(expected, ignoreCase = true)) return true
            if (component.equals(shortForm, ignoreCase = true)) return true
        }
        return false
    }

    override fun onDestroy() {
        pickTrace("onDestroy pending=${pendingPickResult != null}")
        // Activity 销毁时立刻结算挂起的选择请求，避免 Dart 侧永久等待。
        pendingPickResult?.error("activity_destroyed", "页面已关闭", null)
        clearPendingPick()
        try {
            Shizuku.removeRequestPermissionResultListener(permissionListener)
        } catch (_: Throwable) {
        }
        try {
            displayManager?.unregisterDisplayListener(displayListener)
        } catch (_: Throwable) {
        }
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_SCREEN = "quickdesk/screen_capture"
        private const val CHANNEL_HOST_IDENTITY = "quickdesk/host_identity"
        private const val CHANNEL_INPUT = "quickdesk/input"
        private const val CHANNEL_WEBRTC_CONFIG = "quickdesk/webrtc_config"
        private const val CHANNEL_FILE_STORE = "quickdesk/file_store"
        private const val CHANNEL_FILE_PICKER = "quickdesk/file_picker"

        /** 选择文件的最长等待时间。Host 传输的空闲计时在此期间会暂停。 */
        private const val PICK_TIMEOUT_MS = 120_000L

        /** 启动后多久检查选择页是否真的出现（仍聚焦说明被系统拦截）。 */
        private const val PICK_LAUNCH_CHECK_MS = 3_000L

        /** onResume 后等待 onActivityResult 的宽限期，超时则视为结果丢失。 */
        private const val PICK_RESULT_GRACE_MS = 1_000L

        private const val REQUEST_PICK_FILE = 4701

        /**
         * 强制视频发送端把 playout-delay RTP 扩展写为 {0,0}，对齐 Chromium
         * remoting host（webrtc_video_encoder_wrapper.cc 中
         * SetPlayoutDelay(VideoPlayoutDelay::Minimal())）。桌面 quickdesk_client
         * 的 WebrtcVideoRendererAdapter::OnFrame 断言帧渲染时间不得晚于当前
         * 时刻（致命 NOTREACHED）；不带该扩展时对端 jitter buffer 会排出
         * "未来"的渲染时间，首帧后客户端进程即崩溃断线。
         */
        private const val WEBRTC_FIELD_TRIALS =
            "WebRTC-ForceSendPlayoutDelay/min_ms:0,max_ms:0/"
    }
}
