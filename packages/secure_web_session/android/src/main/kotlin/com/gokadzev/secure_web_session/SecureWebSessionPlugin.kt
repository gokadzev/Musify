package com.gokadzev.secure_web_session

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.webkit.CookieManager
import android.webkit.WebStorage
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Two things Flutter's WebView plugin does not offer:
 * - reading the cookies of a URL, HttpOnly ones included, from the WebView
 *   cookie store (what a sign-in in the WebView left);
 * - keeping small secrets encrypted with a key that never leaves the
 *   Android Keystore. The encrypted values live in their own
 *   SharedPreferences file, which the app excludes from backups.
 */
class SecureWebSessionPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
  private lateinit var channel: MethodChannel
  private lateinit var context: Context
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

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      // The WebView cookie store must be used from the main thread.
      "getCookies" -> {
        val url = call.argument<String>("url")
        if (url == null) {
          result.error("bad_args", "url is required", null)
          return
        }
        result.success(CookieManager.getInstance().getCookie(url))
      }
      "clearWebViewData" -> {
        WebStorage.getInstance().deleteAllData()
        CookieManager.getInstance().removeAllCookies {
          CookieManager.getInstance().flush()
          result.success(null)
        }
      }
      "read", "write", "delete" -> {
        val key = call.argument<String>("key")
        if (key == null) {
          result.error("bad_args", "key is required", null)
          return
        }
        val value = call.argument<String>("value")
        worker.execute {
          try {
            val answer: String? = when (call.method) {
              "read" -> read(key)
              "write" -> {
                write(key, value ?: "")
                null
              }
              else -> {
                prefs().edit().remove(key).commit()
                null
              }
            }
            main.post { result.success(answer) }
          } catch (e: Exception) {
            main.post { result.error("storage", e.message, null) }
          }
        }
      }
      else -> result.notImplemented()
    }
  }

  private fun prefs() = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

  private fun read(key: String): String? {
    val stored = prefs().getString(key, null) ?: return null
    val bytes = Base64.decode(stored, Base64.NO_WRAP)
    if (bytes.size <= IV_LENGTH) return null
    val cipher = Cipher.getInstance(TRANSFORMATION)
    cipher.init(
      Cipher.DECRYPT_MODE,
      secretKey(),
      GCMParameterSpec(TAG_BITS, bytes, 0, IV_LENGTH),
    )
    val plain = cipher.doFinal(bytes, IV_LENGTH, bytes.size - IV_LENGTH)
    return String(plain, Charsets.UTF_8)
  }

  private fun write(key: String, value: String) {
    val cipher = Cipher.getInstance(TRANSFORMATION)
    cipher.init(Cipher.ENCRYPT_MODE, secretKey())
    val iv = cipher.iv
    val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
    val stored = Base64.encodeToString(iv + encrypted, Base64.NO_WRAP)
    if (!prefs().edit().putString(key, stored).commit()) {
      throw IllegalStateException("Could not save $key")
    }
  }

  private fun secretKey(): SecretKey {
    val keyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }
    (keyStore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }

    val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
    generator.init(
      KeyGenParameterSpec.Builder(
        KEY_ALIAS,
        KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
      )
        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
        .setKeySize(256)
        .build(),
    )
    return generator.generateKey()
  }

  private companion object {
    const val CHANNEL = "com.gokadzev.musify/secure_web_session"
    const val PREFS = "secure_web_session"
    const val KEYSTORE = "AndroidKeyStore"
    const val KEY_ALIAS = "secure_web_session"
    const val TRANSFORMATION = "AES/GCM/NoPadding"
    const val IV_LENGTH = 12
    const val TAG_BITS = 128
  }
}
