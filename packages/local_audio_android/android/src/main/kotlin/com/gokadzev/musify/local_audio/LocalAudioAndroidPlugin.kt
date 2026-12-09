/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

package com.gokadzev.musify.local_audio

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry.ActivityResultListener
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class LocalAudioAndroidPlugin :
    FlutterPlugin,
    MethodCallHandler,
    ActivityAware,
    ActivityResultListener {

    companion object {
        private const val TAG = "LocalAudioAndroid"
        private const val CHANNEL_NAME = "musify/local_audio"
        private const val PICK_AUDIO_REQUEST_CODE = 0x4D55
        private const val MAX_COVER_BYTES = 8 * 1024 * 1024
        private const val PERSISTED_URI_LIMIT_LEGACY = 128
        private const val PERSISTED_URI_LIMIT_API_30 = 512
    }

    private fun persistedUriLimit(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            PERSISTED_URI_LIMIT_API_30
        } else {
            PERSISTED_URI_LIMIT_LEGACY
        }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var executor: ExecutorService? = null
    private var appContext: Context? = null
    private var channel: MethodChannel? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var activity: Activity? = null
    private var pendingPickResult: Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        executor = Executors.newCachedThreadPool()
        channel = MethodChannel(binding.binaryMessenger, CHANNEL_NAME).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        pendingPickResult = null
        executor?.shutdownNow()
        executor = null
        appContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
        pendingPickResult?.success(emptyList<Map<String, Any?>>())
        pendingPickResult = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "pickAudioFiles" -> handlePickAudioFiles(result)
            "readMetadata" -> handleReadMetadata(call, result)
            "canReadUri" -> handleCanReadUri(call, result)
            "releaseUriPermission" -> handleReleaseUriPermission(call, result)
            "getPersistedGrantQuota" -> handleGetPersistedGrantQuota(result)
            else -> result.notImplemented()
        }
    }

    private fun handlePickAudioFiles(result: Result) {
        val currentActivity = activity
        if (currentActivity == null) {
            result.error("no_activity", "No foreground activity available.", null)
            return
        }
        if (pendingPickResult != null) {
            result.error("already_active", "Audio picker is already active.", null)
            return
        }

        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }

        pendingPickResult = result
        try {
            currentActivity.startActivityForResult(intent, PICK_AUDIO_REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            pendingPickResult = null
            result.error("no_picker", "No document picker available on this device.", e.message)
        } catch (e: Exception) {
            pendingPickResult = null
            result.error("pick_failed", e.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_AUDIO_REQUEST_CODE) return false
        val result = pendingPickResult ?: return false
        pendingPickResult = null

        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(emptyList<Map<String, Any?>>())
            return true
        }

        val uris = ArrayList<Uri>()
        val clipData = data.clipData
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                clipData.getItemAt(i)?.uri?.let { uris.add(it) }
            }
        } else {
            data.data?.let { uris.add(it) }
        }

        if (uris.isEmpty()) {
            result.success(emptyList<Map<String, Any?>>())
            return true
        }

        val context = appContext
        val worker = executor
        if (context == null || worker == null) {
            result.success(emptyList<Map<String, Any?>>())
            return true
        }

        worker.execute {
            val limit = persistedUriLimit()
            val persistedUris = try {
                context.contentResolver.persistedUriPermissions
                    .mapTo(HashSet()) { it.uri }
            } catch (_: Exception) {
                HashSet()
            }
            val picked = ArrayList<Map<String, Any?>>(uris.size)
            for (uri in uris) {
                val persisted = when {
                    persistedUris.contains(uri) -> true
                    persistedUris.size >= limit -> false
                    else -> try {
                        context.contentResolver.takePersistableUriPermission(
                            uri,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION
                        )
                        persistedUris.add(uri)
                        true
                    } catch (e: SecurityException) {
                        Log.w(TAG, "Could not persist read permission for $uri: ${e.message}")
                        false
                    }
                }
                val name = queryDisplayName(context, uri)
                val mimeType = try {
                    context.contentResolver.getType(uri)
                } catch (_: Exception) {
                    null
                }
                picked.add(
                    mapOf(
                        "uri" to uri.toString(),
                        "name" to name,
                        "mimeType" to mimeType,
                        "persisted" to persisted
                    )
                )
            }
            mainHandler.post { result.success(picked) }
        }
        return true
    }

    private fun handleReadMetadata(call: MethodCall, result: Result) {
        val uriString = call.argument<String>("uri")
        val coverPath = call.argument<String>("coverPath")
        val context = appContext
        val worker = executor
        if (uriString.isNullOrEmpty() || context == null || worker == null) {
            result.success(null)
            return
        }

        worker.execute {
            val uri = try {
                Uri.parse(uriString)
            } catch (_: Exception) {
                null
            }
            if (uri == null || !canOpenUri(context, uri)) {
                mainHandler.post { result.success(null) }
                return@execute
            }

            var title: String? = null
            var artist: String? = null
            var hasArtwork = false

            val retriever = MediaMetadataRetriever()
            try {
                retriever.setDataSource(context, uri)
                title = retriever
                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)
                    ?.trim()
                    ?.takeIf { it.isNotEmpty() }
                artist = retriever
                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST)
                    ?.trim()
                    ?.takeIf { it.isNotEmpty() }

                if (!coverPath.isNullOrEmpty()) {
                    val artwork = retriever.embeddedPicture
                    if (artwork != null && artwork.isNotEmpty() && artwork.size <= MAX_COVER_BYTES) {
                        hasArtwork = writeCoverAtomically(coverPath, artwork)
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Could not read audio metadata for $uriString: ${e.message}")
            } finally {
                try {
                    retriever.release()
                } catch (_: Exception) {
                }
            }

            val payload = mapOf(
                "title" to title,
                "artist" to artist,
                "hasArtwork" to hasArtwork
            )
            mainHandler.post { result.success(payload) }
        }
    }

    private fun handleCanReadUri(call: MethodCall, result: Result) {
        val uriString = call.argument<String>("uri")
        val context = appContext
        val worker = executor
        if (uriString.isNullOrEmpty() || context == null || worker == null) {
            result.success(false)
            return
        }

        worker.execute {
            val readable = try {
                canOpenUri(context, Uri.parse(uriString))
            } catch (_: Exception) {
                false
            }
            mainHandler.post { result.success(readable) }
        }
    }

    private fun handleReleaseUriPermission(call: MethodCall, result: Result) {
        val uriString = call.argument<String>("uri")
        val context = appContext
        val worker = executor
        if (uriString.isNullOrEmpty() || context == null || worker == null) {
            result.success(null)
            return
        }

        worker.execute {
            try {
                context.contentResolver.releasePersistableUriPermission(
                    Uri.parse(uriString),
                    Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
            } catch (_: Exception) {
                // Grant may already have been released or revoked.
            }
            mainHandler.post { result.success(null) }
        }
    }

    private fun handleGetPersistedGrantQuota(result: Result) {
        val context = appContext
        val worker = executor
        if (context == null || worker == null) {
            result.success(null)
            return
        }

        worker.execute {
            val used = try {
                context.contentResolver.persistedUriPermissions.size
            } catch (_: Exception) {
                0
            }
            val payload = mapOf(
                "used" to used,
                "limit" to persistedUriLimit()
            )
            mainHandler.post { result.success(payload) }
        }
    }

    private fun canOpenUri(context: Context, uri: Uri): Boolean {
        return try {
            context.contentResolver.openAssetFileDescriptor(uri, "r")?.use { true } ?: false
        } catch (_: Exception) {
            false
        }
    }

    private fun queryDisplayName(context: Context, uri: Uri): String {
        try {
            context.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        val name = cursor.getString(idx)
                        if (!name.isNullOrBlank()) return name
                    }
                }
            }
        } catch (_: Exception) {
        }
        return uri.lastPathSegment?.substringAfterLast('/')?.trim().orEmpty()
    }

    private fun writeCoverAtomically(coverPath: String, bytes: ByteArray): Boolean {
        val target = File(coverPath)
        val partial = File("$coverPath.${System.nanoTime()}.part")
        return try {
            target.parentFile?.mkdirs()
            partial.writeBytes(bytes)
            if (partial.renameTo(target)) {
                true
            } else {
                target.writeBytes(bytes)
                partial.delete()
                target.exists()
            }
        } catch (_: Exception) {
            partial.delete()
            false
        }
    }
}
