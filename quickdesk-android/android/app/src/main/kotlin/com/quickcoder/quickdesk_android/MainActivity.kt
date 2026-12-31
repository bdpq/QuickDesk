package com.quickcoder.quickdesk_android

import android.app.ActivityManager
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.display.DisplayManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.Manifest
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import android.text.TextUtils
import android.util.Log
import android.view.Display
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.webrtc.PeerConnectionFactory
import rikka.shizuku.Shizuku
import java.io.File

/**
 * 注册平台通道：
 *   quickdesk/host_network   —— 默认网络恢复后提示被控端提前重试
 *   quickdesk/screen_capture —— 屏幕采集前台服务的启停
 *   quickdesk/host_identity  —— Chromium SPAKE2 Host 证书（见 HostIdentity）
 *   quickdesk/input          —— 被控端输入注入（见 InputRouter）+ 权限引导
 *   quickdesk/webrtc_config  —— 注入 WebRTC field trials（被控端 playout-delay）
 *   quickdesk/file_store     —— 被控端接收文件发布到系统下载目录
 *   quickdesk/file_picker    —— 被控端"下载文件"时挑选本地文件
 */
class MainActivity : FlutterActivity() {
    private var transfer: TransferBridge? = null

    // 被控端"下载文件"选择结果：每次请求独立登记，避免插件静态状态卡死。
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingPickTimeout: Runnable? = null
    private var pendingPickWatchdog: Runnable? = null
    private var pendingPickResumeCheck: Runnable? = null
    private var pendingPickLaunch: Runnable? = null
    private var pendingPickStage = PICK_STAGE_NONE
    private val mainHandler = Handler(Looper.getMainLooper())

    // 本页是否可见。只有前台才能可靠弹出系统选择器。
    private var activityResumed = false

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_PICK_FILE) {
            pickTrace("result code=$resultCode data=${data?.data}")
            val uri = if (resultCode == android.app.Activity.RESULT_OK) data?.data else null
            handlePickedUri(uri)
            return
        }
        if (transfer?.folderResult(requestCode, resultCode, data) != true) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    private var inputChannel: MethodChannel? = null
    private var screenChannel: MethodChannel? = null
    private var displayManager: DisplayManager? = null
    private var captureId: String? = null
    private var captureDisplay: Int? = null
    private var networkChannel: MethodChannel? = null
    private var connectivityManager: ConnectivityManager? = null
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        private var validated: Network? = null

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                if (validated == network) validated = null
                return
            }
            if (validated == network) return
            validated = network
            runOnUiThread {
                networkChannel?.invokeMethod("available", null)
            }
        }

        override fun onLost(network: Network) {
            if (validated == network) validated = null
        }
    }

    private fun captureEnded(displayId: Int) {
        if (displayId != captureDisplay) return
        val id = captureId ?: return
        captureId = null
        captureDisplay = null
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        screenChannel?.invokeMethod("captureEnded", id)
    }

    // 屏幕旋转/分辨率变化 → 通知 Dart 重发 VideoLayout（被控端坐标系随之更新）
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {
            // flutter_webrtc 1.8.0 未转发 MediaProjection.onStop，仅跟踪
            // 本次授权后由 OrientationAwareScreenCapturer 创建的虚拟屏。
            if (captureId == null || captureDisplay != null) return
            val display = displayManager?.getDisplay(displayId) ?: return
            if (display.name == "WebRTC_ScreenCapture" &&
                display.flags and Display.FLAG_PRESENTATION != 0
            ) {
                captureDisplay = displayId
            }
        }

        override fun onDisplayRemoved(displayId: Int) {
            captureEnded(displayId)
        }

        override fun onDisplayChanged(displayId: Int) {
            if (displayId == captureDisplay &&
                displayManager?.getDisplay(displayId)?.state == Display.STATE_OFF
            ) {
                captureEnded(displayId)
            }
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
        transfer = TransferBridge(this, messenger)
        networkChannel = MethodChannel(messenger, CHANNEL_NETWORK)
        try {
            val manager = getSystemService(ConnectivityManager::class.java)
            manager?.registerDefaultNetworkCallback(networkCallback)
            connectivityManager = manager
        } catch (error: RuntimeException) {
            // 注册失败时仍使用 Dart 定时退避。
            Log.w("QuickDesk", "Network callback unavailable", error)
        }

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
                            captureId = call.arguments as? String
                            captureDisplay = null
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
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
                    captureId = null
                    captureDisplay = null
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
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

        MethodChannel(messenger, "quickdesk/lan_keys").setMethodCallHandler { call, result ->
            val handle = call.argument<String>("handle")
            if (handle == null || !setOf("open", "agree", "close").contains(call.method)) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val peer = call.argument<ByteArray>("peer")
            Thread({
                try {
                    val data: ByteArray? = when (call.method) {
                        "open" -> LanKeyExchange.open(handle)
                        "agree" -> LanKeyExchange.agree(handle, peer)
                        else -> { LanKeyExchange.close(handle); null }
                    }
                    runOnUiThread { result.success(data) }
                } catch (_: Exception) {
                    runOnUiThread { result.error("KEY_EXCHANGE_FAILED", "LAN key exchange failed", null) }
                }
            }, "quickdesk-lan-keys").start()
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

        val fileAccessCh = MethodChannel(messenger, CHANNEL_FILE_ACCESS)
        fileAccessCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "isGranted" -> result.success(hasFileAccess())
                "openSettings" -> {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                Uri.parse("package:$packageName"),
                            )
                            startActivity(intent)
                        } else {
                            requestPermissions(
                                arrayOf(
                                    Manifest.permission.READ_EXTERNAL_STORAGE,
                                    Manifest.permission.WRITE_EXTERNAL_STORAGE,
                                ),
                                REQUEST_FILE_ACCESS,
                            )
                        }
                        result.success(true)
                    } catch (error: Throwable) {
                        result.error(
                            "FILE_ACCESS_SETTINGS_FAILED",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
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
    }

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

    private fun hasFileAccess(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestPickFile(result: MethodChannel.Result) {
        pickTrace("request pending=${pendingPickResult != null} ${pickEnvironment()}")
        if (pendingPickResult != null) {
            pickTrace("reject already_active")
            result.error("already_active", "上一次文件选择仍在等待结果", null)
            return
        }
        pendingPickResult = result
        pendingPickStage = PICK_STAGE_WAITING_FOREGROUND
        val timeout = Runnable {
            val pending = pendingPickResult ?: return@Runnable
            val waiting = pendingPickStage == PICK_STAGE_WAITING_FOREGROUND
            pickTrace("timeout waiting=$waiting ${pickEnvironment()}")
            clearPendingPick()
            if (waiting) {
                pending.error(
                    "foreground_required",
                    "未能打开文件选择器，请在手机上解锁并保持 QuickDesk 在前台",
                    null,
                )
            } else {
                pending.error("timeout", "选择文件超时", null)
            }
        }
        pendingPickTimeout = timeout
        mainHandler.postDelayed(timeout, PICK_TIMEOUT_MS)
        if (activityResumed) {
            launchSystemPicker()
        } else {
            pickTrace("waiting foreground ${pickEnvironment()}")
            requestForegroundForPick()
        }
    }

    /** 被控页在后台时，尝试把自己的任务带回前台；系统拦截则挂通知由用户点按。 */
    private fun requestForegroundForPick() {
        try {
            val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            am?.appTasks?.firstOrNull()?.moveToFront()
        } catch (error: Throwable) {
            pickTrace("moveTaskToFront failed: $error")
        }
        try {
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
            }
            startActivity(intent)
            pickTrace("bring to front requested")
        } catch (error: Throwable) {
            pickTrace("bring to front failed: $error")
        }
        postPickNotification()
    }

    private fun postPickNotification() {
        try {
            val manager =
                getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            val channelId = CHANNEL_PICK_REQUEST
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    channelId,
                    "QuickDesk 文件请求",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "控制端请求下载文件时提醒打开 QuickDesk"
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
            }
            val pendingIntent = PendingIntent.getActivity(
                this,
                REQUEST_PICK_FILE,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, channelId)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notification = builder
                .setContentTitle("控制端请求下载文件")
                .setContentText("点按打开 QuickDesk 并选择要发送的文件")
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setPriority(Notification.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(pendingIntent)
                .build()
            manager.notify(PICK_NOTIFICATION_ID, notification)
        } catch (error: Throwable) {
            pickTrace("post notification failed: $error")
        }
    }

    private fun cancelPickNotification() {
        try {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            manager?.cancel(PICK_NOTIFICATION_ID)
        } catch (_: Throwable) {
        }
    }

    private fun launchSystemPicker() {
        val pending = pendingPickResult ?: return
        if (!activityResumed) {
            pendingPickStage = PICK_STAGE_WAITING_FOREGROUND
            requestForegroundForPick()
            return
        }
        if (pendingPickStage == PICK_STAGE_LAUNCHING) return
        pendingPickStage = PICK_STAGE_LAUNCHING
        cancelPickNotification()
        pendingPickLaunch?.let { mainHandler.removeCallbacks(it) }
        pendingPickLaunch = null
        val watchdog = Runnable {
            val current = pendingPickResult ?: return@Runnable
            if (activityResumed && hasWindowFocus()) {
                pickTrace("picker not shown ${pickEnvironment()}")
                clearPendingPick()
                current.error(
                    "picker_blocked",
                    "无法弹出系统文件选择器，请解锁手机并将 QuickDesk 切到前台后重试",
                    null,
                )
            }
        }
        pendingPickWatchdog?.let { mainHandler.removeCallbacks(it) }
        pendingPickWatchdog = watchdog
        mainHandler.postDelayed(watchdog, PICK_LAUNCH_CHECK_MS)
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivityForResult(intent, REQUEST_PICK_FILE)
            pickTrace("launched ${pickEnvironment()}")
        } catch (error: Throwable) {
            pickTrace("launch failed: $error")
            clearPendingPick()
            pending.error(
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
        if (pendingPickResult != null) {
            if (pendingPickStage == PICK_STAGE_WAITING_FOREGROUND) {
                pendingPickLaunch?.let { mainHandler.removeCallbacks(it) }
                val launch = Runnable {
                    pendingPickLaunch = null
                    if (pendingPickResult != null &&
                        pendingPickStage == PICK_STAGE_WAITING_FOREGROUND
                    ) {
                        pickTrace("foreground acquired, launching picker")
                        launchSystemPicker()
                    }
                }
                pendingPickLaunch = launch
                mainHandler.postDelayed(launch, PICK_FOREGROUND_SETTLE_MS)
                return
            }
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
        pendingPickLaunch?.let { mainHandler.removeCallbacks(it) }
        pendingPickLaunch = null
        pendingPickStage = PICK_STAGE_NONE
        cancelPickNotification()
    }

    /** 把 SAF 返回的 content:// 复制到 cache，供 Dart 侧按普通文件路径读取。 */
    private fun copyPickedFileToCache(uri: Uri): String? {
        val dir = File(cacheDir, "host_pick").apply { mkdirs() }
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
        val expected = "$packageName/$packageName.InputAccessibilityService"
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
        }
        return false
    }

    override fun onDestroy() {
        pickTrace("onDestroy pending=${pendingPickResult != null}")
        pendingPickResult?.error("activity_destroyed", "页面已关闭", null)
        clearPendingPick()
        networkChannel = null
        connectivityManager?.unregisterNetworkCallback(networkCallback)
        connectivityManager = null
        transfer?.dispose()
        transfer = null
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
        private const val CHANNEL_NETWORK = "quickdesk/host_network"
        private const val CHANNEL_SCREEN = "quickdesk/screen_capture"
        private const val CHANNEL_HOST_IDENTITY = "quickdesk/host_identity"
        private const val CHANNEL_INPUT = "quickdesk/input"
        private const val CHANNEL_WEBRTC_CONFIG = "quickdesk/webrtc_config"
        private const val CHANNEL_FILE_STORE = "quickdesk/file_store"
        private const val CHANNEL_FILE_PICKER = "quickdesk/file_picker"
        private const val CHANNEL_FILE_ACCESS = "quickdesk/file_access"
        private const val REQUEST_FILE_ACCESS = 4703
        private const val CHANNEL_PICK_REQUEST = "quickdesk_pick_request"
        private const val PICK_NOTIFICATION_ID = 4702
        private const val PICK_STAGE_NONE = 0
        private const val PICK_STAGE_WAITING_FOREGROUND = 1
        private const val PICK_STAGE_LAUNCHING = 2
        private const val PICK_FOREGROUND_SETTLE_MS = 120L

        /** 选择文件的最长等待时间。Host 传输的空闲计时在此期间会暂停。 */
        private const val PICK_TIMEOUT_MS = 120_000L
        private const val PICK_LAUNCH_CHECK_MS = 3_000L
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
