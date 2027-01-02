package com.gokadzev.backup_folder

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.concurrent.Executors

/**
 * A folder picked once with ACTION_OPEN_DOCUMENT_TREE, whose permission is
 * kept across restarts. Any documents provider shows up in the picker, so the
 * folder can be on the device or in a cloud app (Google Drive, OneDrive,
 * Nextcloud...): Musify itself needs no account or API key.
 */
class BackupFolderPlugin :
  FlutterPlugin,
  ActivityAware,
  MethodChannel.MethodCallHandler,
  PluginRegistry.ActivityResultListener {
  private lateinit var channel: MethodChannel
  private lateinit var context: Context
  private var activity: ActivityPluginBinding? = null
  private var pendingPick: MethodChannel.Result? = null
  private val worker = Executors.newSingleThreadExecutor()
  private val main = Handler(Looper.getMainLooper())

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    context = binding.applicationContext
    channel = MethodChannel(binding.binaryMessenger, CHANNEL)
    channel.setMethodCallHandler(this)
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    channel.setMethodCallHandler(null)
  }

  override fun onAttachedToActivity(binding: ActivityPluginBinding) {
    activity = binding
    binding.addActivityResultListener(this)
  }

  override fun onDetachedFromActivity() {
    activity?.removeActivityResultListener(this)
    activity = null
  }

  override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
    onAttachedToActivity(binding)

  override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "pick" -> pick(result)
      "write", "list", "read", "delete", "describe", "release" -> background(result) {
        when (call.method) {
          "write" -> write(
            Uri.parse(call.argument<String>("folder")!!),
            call.argument<String>("name")!!,
            call.argument<ByteArray>("bytes")!!,
          )
          "list" -> list(Uri.parse(call.argument<String>("folder")!!))
          "read" -> read(Uri.parse(call.argument<String>("file")!!))
          "delete" -> DocumentsContract.deleteDocument(
            context.contentResolver,
            Uri.parse(call.argument<String>("file")!!),
          )
          "describe" -> describe(Uri.parse(call.argument<String>("folder")!!))
          else -> release(Uri.parse(call.argument<String>("folder")!!))
        }
      }
      else -> result.notImplemented()
    }
  }

  private fun pick(result: MethodChannel.Result) {
    val current = activity?.activity
    if (current == null || pendingPick != null) {
      result.error("busy", "no activity or a pick is already running", null)
      return
    }
    pendingPick = result
    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
      Intent.FLAG_GRANT_READ_URI_PERMISSION or
        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
    )
    current.startActivityForResult(intent, REQUEST_PICK)
  }

  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
    if (requestCode != REQUEST_PICK) return false
    val result = pendingPick ?: return true
    pendingPick = null
    val uri = data?.data
    if (resultCode != Activity.RESULT_OK || uri == null) {
      result.success(null)
      return true
    }
    try {
      context.contentResolver.takePersistableUriPermission(
        uri,
        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
      )
      background(result) { describe(uri) }
    } catch (e: Exception) {
      result.error("pick_failed", e.message, null)
    }
    return true
  }

  /** The folder's display name, or null once its permission is gone. */
  private fun describe(folder: Uri): Map<String, Any?>? {
    val granted = context.contentResolver.persistedUriPermissions.any {
      it.uri == folder && it.isWritePermission
    }
    if (!granted) return null
    val doc = DocumentsContract.buildDocumentUriUsingTree(
      folder,
      DocumentsContract.getTreeDocumentId(folder),
    )
    val name = context.contentResolver.query(
      doc,
      arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
      null,
      null,
      null,
    )?.use { if (it.moveToFirst()) it.getString(0) else null }
    return mapOf("uri" to folder.toString(), "name" to (name ?: folder.lastPathSegment))
  }

  private fun write(folder: Uri, name: String, bytes: ByteArray): String {
    val parent = DocumentsContract.buildDocumentUriUsingTree(
      folder,
      DocumentsContract.getTreeDocumentId(folder),
    )
    val file = DocumentsContract.createDocument(
      context.contentResolver,
      parent,
      "application/octet-stream",
      name,
    ) ?: throw IllegalStateException("The folder refused a new file")
    try {
      context.contentResolver.openOutputStream(file, "w")!!.use { it.write(bytes) }
    } catch (e: Exception) {
      // Never leave a half-written backup next to the good ones.
      runCatching { DocumentsContract.deleteDocument(context.contentResolver, file) }
      throw e
    }
    return file.toString()
  }

  private fun list(folder: Uri): List<Map<String, Any?>> {
    val children = DocumentsContract.buildChildDocumentsUriUsingTree(
      folder,
      DocumentsContract.getTreeDocumentId(folder),
    )
    val columns = arrayOf(
      DocumentsContract.Document.COLUMN_DOCUMENT_ID,
      DocumentsContract.Document.COLUMN_DISPLAY_NAME,
      DocumentsContract.Document.COLUMN_SIZE,
      DocumentsContract.Document.COLUMN_LAST_MODIFIED,
    )
    val files = mutableListOf<Map<String, Any?>>()
    context.contentResolver.query(children, columns, null, null, null)?.use {
      while (it.moveToNext()) {
        files.add(
          mapOf(
            "uri" to DocumentsContract.buildDocumentUriUsingTree(folder, it.getString(0))
              .toString(),
            "name" to it.getString(1),
            "size" to it.getLong(2),
            "modified" to it.getLong(3),
          ),
        )
      }
    }
    return files
  }

  private fun read(file: Uri): ByteArray =
    context.contentResolver.openInputStream(file)!!.use { it.readBytes() }

  private fun release(folder: Uri) {
    runCatching {
      context.contentResolver.releasePersistableUriPermission(
        folder,
        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
      )
    }
  }

  /** Storage providers may hit the network: never on the main thread. */
  private fun background(result: MethodChannel.Result, action: () -> Any?) {
    worker.execute {
      try {
        val value = action()
        main.post { result.success(if (value is Unit) null else value) }
      } catch (e: Exception) {
        main.post { result.error("io", e.message ?: e.javaClass.simpleName, null) }
      }
    }
  }

  companion object {
    private const val CHANNEL = "com.gokadzev.musify/backup_folder"
    private const val REQUEST_PICK = 0x4d42
  }
}
