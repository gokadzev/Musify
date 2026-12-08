package com.gokadzev.musify

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import java.io.File
import java.io.FileNotFoundException

/**
 * Serves the artwork of downloaded songs, read-only, to Android Auto.
 *
 * Android Auto runs in its own process and cannot open the `file://` paths
 * of the app's private storage, so a song listed in the car showed no cover.
 * Only files directly inside the artworks folder are reachable, by name.
 */
class ArtworkProvider : ContentProvider() {
  override fun onCreate() = true

  override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
    if (mode != "r") throw SecurityException("Artwork is read-only")
    val name = uri.lastPathSegment
    if (uri.pathSegments.size != 1 || name == null || !NAME.matches(name)) {
      throw FileNotFoundException(uri.toString())
    }
    val context = context ?: throw FileNotFoundException(uri.toString())
    // Same folder as FilePaths.getArtworkPath, under path_provider's
    // application documents directory.
    val file = File(context.getDir("flutter", 0), "Musify/artworks/$name")
    if (!file.isFile) throw FileNotFoundException(uri.toString())
    return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
  }

  override fun getType(uri: Uri) = "image/jpeg"

  override fun query(
    uri: Uri,
    projection: Array<out String>?,
    selection: String?,
    selectionArgs: Array<out String>?,
    sortOrder: String?,
  ): Cursor? = null

  override fun insert(uri: Uri, values: ContentValues?): Uri? = null

  override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0

  override fun update(
    uri: Uri,
    values: ContentValues?,
    selection: String?,
    selectionArgs: Array<out String>?,
  ) = 0

  private companion object {
    val NAME = Regex("[A-Za-z0-9_-]+[.]jpg")
  }
}
