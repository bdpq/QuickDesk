package com.quickcoder.quickdesk_android

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.util.Log
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.File

/**
 * 公共「下载」目录发布。
 *
 * Android 10+ 通过 MediaStore.Downloads 写入，无需存储权限：
 *   - subDir 为空 → /sdcard/Download（根目录，主控端从被控电脑下载时使用）
 *   - subDir 非空 → /sdcard/Download/<subDir>（被控端接收上传时沿用 QuickDesk 子目录）
 * 旧版本没有该集合，返回 null，由 Dart 侧使用 app 私有外部目录兜底。
 */
object FileStore {
    private const val TAG = "QuickDesk.FileStore"

    fun publishToDownloads(
        context: Context,
        sourcePath: String,
        displayName: String,
        subDir: String? = null,
    ): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val source = File(sourcePath)
        if (!source.isFile) return null

        // 语义：null = 被控端沿用历史 Download/QuickDesk 子目录；
        // "" = 主控端下载到 Download 根目录；其他 = 指定子目录。
        val directory = when {
            subDir == null ->
                Environment.DIRECTORY_DOWNLOADS + "/QuickDesk"
            subDir.isEmpty() -> Environment.DIRECTORY_DOWNLOADS
            else -> Environment.DIRECTORY_DOWNLOADS + "/" + subDir.trim('/')
        }
        val resolver = context.contentResolver
        val name = uniqueDisplayName(resolver, directory, displayName)

        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, mimeTypeOf(name))
            put(MediaStore.Downloads.RELATIVE_PATH, directory)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: run {
                Log.w(TAG, "insert returned null dir=$directory name=$name")
                return null
            }
        return try {
            val out = resolver.openOutputStream(uri)
                ?: throw IllegalStateException("MediaStore output stream unavailable")
            out.use { stream -> source.inputStream().use { it.copyTo(stream) } }
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            Log.i(TAG, "published dir=$directory name=$name uri=$uri")
            "/sdcard/$directory/$name"
        } catch (t: Throwable) {
            Log.w(TAG, "publish failed dir=$directory name=$name: ${t.javaClass.simpleName}: ${t.message}")
            try {
                resolver.delete(uri, null, null)
            } catch (_: Throwable) {
            }
            null
        }
    }

    /** 同名文件追加 (1)/(2) 后缀，避免覆盖公共目录里已有的下载。 */
    private fun uniqueDisplayName(
        resolver: android.content.ContentResolver,
        directory: String,
        displayName: String,
    ): String {
        val projection = arrayOf(MediaStore.Downloads.DISPLAY_NAME)
        val selection = "${MediaStore.Downloads.RELATIVE_PATH}=? AND ${MediaStore.Downloads.DISPLAY_NAME}=?"
        val dot = displayName.lastIndexOf('.')
        val base = if (dot > 0) displayName.substring(0, dot) else displayName
        val ext = if (dot > 0) displayName.substring(dot) else ""

        var candidate = displayName
        var index = 1
        while (exists(resolver, projection, selection, directory, candidate)) {
            candidate = "$base ($index)$ext"
            index++
        }
        return candidate
    }

    private fun exists(
        resolver: android.content.ContentResolver,
        projection: Array<String>,
        selection: String,
        directory: String,
        name: String,
    ): Boolean {
        val cursor: Cursor? = resolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            arrayOf(directory, name),
            null,
        )
        return cursor?.use { it.count > 0 } ?: false
    }

    private fun mimeTypeOf(name: String): String {
        val ext = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: "application/octet-stream"
    }
}
