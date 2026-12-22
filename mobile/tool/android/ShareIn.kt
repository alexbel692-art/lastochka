package app.lastochka.lastochka

import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File

/**
 * «Поделиться → Ласточка». Копирует присланное в cache/shared (доступ к чужому файлу действует, только пока
 * открыто окно) и передаёт пути в Dart (lib/chat/share_in.dart), где человек выбирает чат.
 *
 * Принимаются только ссылки content:// чужих приложений: по file:// или ссылке на собственные файлы Ласточки
 * другое приложение могло бы подсунуть её базу или ключи как «файл для отправки».
 */
object ShareIn {
    private const val MAX_FILES = 30
    private const val DONE = "lastochka.shared"

    fun take(a: Activity, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        // открыто из «недавних»: это прошлое «Поделиться», второй раз не предлагаем
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        if (intent.getBooleanExtra(DONE, false)) return
        intent.putExtra(DONE, true)

        val text = try { intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString() ?: "" } catch (_: Throwable) { "" }
        val uris = try { uris(intent, action) } catch (_: Throwable) { emptyList() }
        val app = a.applicationContext
        val type = intent.type
        Thread {
            val dir = File(app.cacheDir, "shared")
            clean(dir)
            val files = uris.take(MAX_FILES).mapNotNull { copy(app, it, dir, type) }
            if (files.isNotEmpty() || text.isNotBlank()) {
                MainApplication.shared(mapOf("text" to text.take(20000), "files" to files))
            }
        }.start()
    }

    @Suppress("DEPRECATION")
    private fun uris(intent: Intent, action: String): List<Uri> {
        if (action == Intent.ACTION_SEND) {
            val u = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri
            return listOfNotNull(u)
        }
        val l = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
        return l?.filterNotNull() ?: emptyList()
    }

    private fun foreign(ctx: Context, u: Uri): Boolean {
        if (u.scheme != ContentResolver.SCHEME_CONTENT) return false
        // «0@имя» — тот же поставщик от имени другого пользователя телефона
        val host = (u.authority ?: return false).substringAfterLast('@')
        val owner = try { ctx.packageManager.resolveContentProvider(host, 0)?.packageName } catch (_: Throwable) { null }
        return owner != ctx.packageName && !host.startsWith(ctx.packageName)
    }

    private fun copy(ctx: Context, u: Uri, dir: File, intentType: String?): String? {
        if (!foreign(ctx, u)) return null
        var out: File? = null
        return try {
            var name = ""
            ctx.contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) name = it.getString(0) ?: ""
            }
            name = name.replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_").trim().trimStart('.').takeLast(120)
            if (name.isEmpty()) name = "file"
            if (!name.contains('.')) {
                val mime = ctx.contentResolver.getType(u) ?: intentType
                MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)?.let { name = "$name.$it" }
            }
            // у каждого файла своя папка: одинаковые имена не затирают друг друга
            val sub = File(dir, java.util.UUID.randomUUID().toString())
            sub.mkdirs()
            val f = File(sub, name)
            out = f
            val input = ctx.contentResolver.openInputStream(u) ?: return null
            input.use { i -> f.outputStream().use { o -> i.copyTo(o) } }
            f.absolutePath
        } catch (_: Throwable) {
            out?.delete()
            null
        }
    }

    /** Забытые копии (Ласточку закрыли, не выбрав чат) — старше суток удаляем. */
    private fun clean(dir: File) {
        val old = System.currentTimeMillis() - 24 * 3600 * 1000L
        dir.listFiles()?.forEach { if (it.lastModified() < old) it.deleteRecursively() }
        dir.mkdirs()
    }
}
