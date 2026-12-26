package app.localdrop.localdrop

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private data class PendingNotification(
        val title: String,
        val body: String,
        val path: String?,
        val folder: String?,
        val fileName: String?,
        val id: Int
    )

    private val channelName = "localdrop/platform"
    private val sharedHandledExtra = "localdrop_share_handled"
    private val folderPickerRequest = 4401
    private val notificationPermissionRequest = 4402
    private val batteryOptimizationRequest = 4403
    private val sendFolderPickerRequest = 4404
    private val notificationChannelId = "localdrop_transfers"
    private val conflictChannelId = "localdrop_conflicts"
    private val sharedFileChunkSize = 100
    private val reservedClipboardPaths = HashSet<String>()
    private val clipboardSuffixCounters = HashMap<String, Int>()
    private val fileExecutor = Executors.newSingleThreadExecutor()
    private var folderPickerResult: MethodChannel.Result? = null
    private var sendFolderPickerResult: MethodChannel.Result? = null
    private var batteryOptimizationResult: MethodChannel.Result? = null
    private var notificationPermissionResult: MethodChannel.Result? = null
    private var notificationPermissionRequested = false
    private val pendingNotifications = mutableListOf<PendingNotification>()
    private val pendingSharedFiles = mutableListOf<String>()
    private var platformChannel: MethodChannel? = null
    private var pendingOpenPath: String? = null
    private var pendingOpenFolder: String? = null
    private var pendingOpenFileName: String? = null
    private var notificationTargetScheduled = false
    private var shareListenerReady = false
    private var shareNotificationPending = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        clearStaleSharedFiles()
        captureNotificationTarget(intent)
        captureSharedContent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureNotificationTarget(intent)
        captureSharedContent(intent)
    }

    override fun onResume() {
        super.onResume()
        flushNotificationTarget()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        platformChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelName
        ).also { channel ->
            conflictActionChannel = channel
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setBackgroundEnabled" -> setBackgroundEnabled(
                        call.argument<Boolean>("enabled") ?: false,
                        result
                    )
                    "getDeviceName" -> result.success(deviceName())
                    "getClipboard" -> getClipboard(result)
                    "getSharedFiles" -> getSharedFiles(result)
                    "shareReady" -> markShareListenerReady(result)
                    "ensureNotificationPermission" -> ensureNotificationPermission(result)
                    "showNotification" -> showNotification(call, result)
                    "showConflictNotification" -> showConflictNotification(call, result)
                    "cancelNotification" -> cancelNotification(call, result)
                    "pickSaveDirectory" -> pickSaveDirectory(result)
                    "pickSendFolder" -> pickSendFolder(result)
                    "saveFileToTree" -> saveFileToTree(call, result)
                    "fileExistsInTree" -> fileExistsInTree(call, result)
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun setBackgroundEnabled(enabled: Boolean, result: MethodChannel.Result) {
        if (!enabled) {
            result.success(false)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            result.success(true)
            return
        }

        val powerManager = getSystemService(PowerManager::class.java)
        if (powerManager.isIgnoringBatteryOptimizations(packageName)) {
            result.success(true)
            return
        }
        if (batteryOptimizationResult != null) {
            result.error(
                "background_busy",
                "A battery settings prompt is already open.",
                null
            )
            return
        }

        batteryOptimizationResult = result
        val request = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:$packageName")
        )
        try {
            startActivityForResult(request, batteryOptimizationRequest)
        } catch (error: Exception) {
            try {
                startActivityForResult(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
                    batteryOptimizationRequest
                )
            } catch (fallbackError: Exception) {
                batteryOptimizationResult = null
                result.error("background_settings_failed", fallbackError.message, null)
            }
        }
    }

    private fun deviceName(): String {
        // Prefer the name the user gave the device in Android settings. Older
        // releases only read Build.MODEL, which some Android 7 builds leave
        // blank, so the app fell back to the generic "Android device" label.
        val configured = try {
            Settings.Global.getString(contentResolver, "device_name")
                ?.trim()
                .orEmpty()
        } catch (_: Exception) {
            ""
        }
        if (configured.isNotEmpty()) return configured
        val model = Build.MODEL?.trim().orEmpty()
        return if (model.isEmpty()) "Android device" else model
    }

    private fun getSharedFiles(result: MethodChannel.Result) {
        if (pendingSharedFiles.isEmpty()) {
            shareNotificationPending = false
            result.success(null)
            return
        }
        val take = minOf(sharedFileChunkSize, pendingSharedFiles.size)
        val files = pendingSharedFiles.take(take)
        pendingSharedFiles.subList(0, take).clear()
        if (pendingSharedFiles.isEmpty()) {
            shareNotificationPending = false
        }
        result.success(
            mapOf(
                "files" to files,
                "temporary" to true
            )
        )
    }

    private fun markShareListenerReady(result: MethodChannel.Result) {
        shareListenerReady = true
        result.success(null)
        if (shareNotificationPending && pendingSharedFiles.isNotEmpty()) {
            shareNotificationPending = false
            notifySharedFilesAvailable()
        }
    }

    private fun notifySharedFilesAvailable() {
        if (!shareListenerReady) {
            shareNotificationPending = true
            return
        }
        val channel = platformChannel
        if (channel == null) {
            shareNotificationPending = true
            return
        }
        try {
            channel.invokeMethod("sharedFilesAvailable", null)
        } catch (error: Exception) {
            shareNotificationPending = true
            Log.w("LocalDrop", "Could not notify Flutter about shared files", error)
        }
    }

    private fun clearStaleSharedFiles() {
        try {
            val directory = File(cacheDir, "localdrop_shared")
            directory.listFiles()?.forEach { entry ->
                try {
                    entry.deleteRecursively()
                } catch (_: Exception) {
                    // A stale file may still be in use; it is removed next time.
                }
            }
        } catch (error: Exception) {
            Log.w("LocalDrop", "Could not clear old shared files", error)
        }
    }

    private fun captureSharedContent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) {
            return
        }
        if (intent.getBooleanExtra(sharedHandledExtra, false)) return
        intent.putExtra(sharedHandledExtra, true)

        val uris = collectSharedUris(intent)
        val text = collectSharedText(intent)
        if (uris.isEmpty() && text.isNullOrBlank()) return

        fileExecutor.execute {
            val session = File(
                cacheDir,
                "localdrop_shared/${System.currentTimeMillis()}"
            )
            reservedClipboardPaths.clear()
            clipboardSuffixCounters.clear()
            val pendingPublication = mutableListOf<String>()
            var lastPublishAt = 0L

            fun publishPending(force: Boolean) {
                if (pendingPublication.isEmpty()) return
                val now = System.currentTimeMillis()
                if (!force &&
                    lastPublishAt != 0L &&
                    pendingPublication.size < 20 &&
                    now - lastPublishAt < 250
                ) {
                    return
                }
                val batch = pendingPublication.toList()
                pendingPublication.clear()
                lastPublishAt = now
                runOnUiThread {
                    pendingSharedFiles.addAll(batch)
                    notifySharedFilesAvailable()
                }
            }

            try {
                if (!session.mkdirs() && !session.exists()) {
                    throw IllegalStateException(
                        "Could not create a temporary share folder."
                    )
                }
                for (uri in uris) {
                    copyClipboardUri(uri, session)?.let { path ->
                        pendingPublication.add(path)
                        publishPending(false)
                    }
                }
                if (!text.isNullOrBlank()) {
                    val target = uniqueClipboardFile(
                        session,
                        sanitizeClipboardName("Shared text.txt")
                    )
                    target.writeText(text)
                    pendingPublication.add(target.absolutePath)
                }
            } catch (error: Exception) {
                Log.w("LocalDrop", "Could not import shared content", error)
            } finally {
                // Publish files in small batches so very large shares show up
                // as they are imported instead of after every file is copied.
                publishPending(true)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun collectSharedUris(intent: Intent): List<Uri> {
        val uris = LinkedHashSet<Uri>()
        // EXTRA_STREAM is a Uri for ACTION_SEND and an ArrayList<Uri> for
        // ACTION_SEND_MULTIPLE, but some senders store strings or arrays in
        // the same extra. Read it as a plain Object so a mismatched type can
        // never raise a ClassCastException.
        addSharedExtra(intent.extras?.get(Intent.EXTRA_STREAM), uris)
        intent.data?.let { uri ->
            if (uri.isShareUri()) uris.add(uri)
        }
        val clip = intent.clipData
        if (clip != null) {
            for (index in 0 until clip.itemCount) {
                clip.getItemAt(index).uri?.let { uri ->
                    if (uri.isShareUri()) uris.add(uri)
                }
            }
        }
        return uris.toList()
    }

    private fun addSharedExtra(value: Any?, uris: MutableSet<Uri>) {
        when (value) {
            null -> return
            is Uri -> if (value.isShareUri()) uris.add(value)
            is String -> addShareUriValue(value, uris)
            is Array<*> -> value.forEach { addSharedExtra(it, uris) }
            is Iterable<*> -> value.forEach { addSharedExtra(it, uris) }
        }
    }

    private fun addShareUriValue(value: String, uris: MutableSet<Uri>) {
        if (value.isBlank()) return
        val uri = try {
            Uri.parse(value)
        } catch (_: Exception) {
            return
        }
        if (uri.isShareUri()) uris.add(uri)
    }

    private fun Uri.isShareUri(): Boolean {
        return scheme == "content" || scheme == "file"
    }

    @Suppress("DEPRECATION")
    private fun collectSharedText(intent: Intent): String? {
        intent.getStringExtra(Intent.EXTRA_TEXT)
            ?.takeIf { it.isNotBlank() }
            ?.let { return it }
        val clip = intent.clipData
        if (clip != null) {
            for (index in 0 until clip.itemCount) {
                val value = clip.getItemAt(index).text?.toString()
                if (!value.isNullOrBlank()) return value
            }
        }
        return null
    }

    private fun getClipboard(result: MethodChannel.Result) {
        val manager = getSystemService(ClipboardManager::class.java)
        val clip = try {
            manager.primaryClip
        } catch (_: Exception) {
            null
        }
        if (clip == null || clip.itemCount == 0) {
            result.success(mapOf("type" to "empty"))
            return
        }

        val uris = mutableListOf<Uri>()
        val texts = mutableListOf<String>()
        for (index in 0 until clip.itemCount) {
            val item = clip.getItemAt(index)
            val uri = item.uri
            if (uri != null) {
                uris.add(uri)
            } else {
                val text = item.text?.toString()
                if (!text.isNullOrEmpty()) texts.add(text)
            }
        }

        if (uris.isNotEmpty()) {
            fileExecutor.execute {
                try {
                    val session = File(
                        cacheDir,
                        "localdrop_clipboard/${System.currentTimeMillis()}"
                    )
                    reservedClipboardPaths.clear()
                    clipboardSuffixCounters.clear()
                    if (!session.mkdirs() && !session.exists()) {
                        throw IllegalStateException(
                            "Could not create a temporary clipboard folder."
                        )
                    }
                    val paths = mutableListOf<String>()
                    for (uri in uris) {
                        val path = copyClipboardUri(uri, session)
                        if (path != null) paths.add(path)
                    }
                    runOnUiThread {
                        if (paths.isEmpty()) {
                            result.success(mapOf("type" to "empty"))
                        } else {
                            result.success(
                                mapOf(
                                    "type" to "files",
                                    "files" to paths,
                                    "temporary" to true
                                )
                            )
                        }
                    }
                } catch (error: Exception) {
                    runOnUiThread {
                        result.error("clipboard_failed", error.message, null)
                    }
                }
            }
            return
        }

        if (texts.isNotEmpty()) {
            result.success(mapOf("type" to "text", "text" to texts.joinToString("\n")))
            return
        }
        result.success(mapOf("type" to "empty"))
    }

    private fun copyClipboardUri(uri: Uri, session: File): String? {
        if (uri.scheme == "file") {
            val path = uri.path ?: return null
            return if (File(path).exists()) path else null
        }
        if (uri.scheme != "content") return null

        val mime = try {
            contentResolver.getType(uri)
        } catch (_: Exception) {
            null
        }
        val isDirectory = mime == DocumentsContract.Document.MIME_TYPE_DIR ||
            mime == "vnd.android.document/directory"
        if (isDirectory) {
            val directory = uniqueClipboardFile(
                session,
                sanitizeClipboardName(clipboardDisplayName(uri) ?: "clipboard-folder")
            )
            if (!directory.mkdirs() && !directory.exists()) return null
            copyClipboardDocumentChildren(uri, directory)
            return directory.absolutePath
        }

        val target = uniqueClipboardFile(
            session,
            clipboardFileName(uri, mime)
        )
        try {
            contentResolver.openInputStream(uri)?.use { input ->
                target.outputStream().use { output -> input.copyTo(output) }
            } ?: return null
        } catch (_: Exception) {
            return null
        }
        return target.absolutePath
    }

    private fun copyClipboardDocumentChildren(uri: Uri, target: File) {
        val documentId = try {
            DocumentsContract.getDocumentId(uri)
        } catch (_: Exception) {
            try {
                DocumentsContract.getTreeDocumentId(uri)
            } catch (_: Exception) {
                return
            }
        }.takeIf { it.isNotEmpty() } ?: return
        val childrenUri = try {
            DocumentsContract.buildChildDocumentsUriUsingTree(uri, documentId)
        } catch (_: Exception) {
            try {
                DocumentsContract.buildChildDocumentsUri(
                    uri.authority ?: return,
                    documentId
                )
            } catch (_: Exception) {
                return
            }
        }

        try {
            contentResolver.query(
                childrenUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE
                ),
                null,
                null,
                null
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val childId = cursor.getString(0) ?: continue
                    val childName = sanitizeClipboardName(
                        cursor.getString(1) ?: "item"
                    )
                    val childMime = cursor.getString(2)
                    val childUri = try {
                        DocumentsContract.buildDocumentUriUsingTree(uri, childId)
                    } catch (_: Exception) {
                        val authority = uri.authority ?: continue
                        try {
                            DocumentsContract.buildDocumentUri(authority, childId)
                        } catch (_: Exception) {
                            continue
                        }
                    }
                    if (childMime == DocumentsContract.Document.MIME_TYPE_DIR) {
                        val childDirectory = uniqueClipboardFile(target, childName)
                        if (childDirectory.mkdirs() || childDirectory.exists()) {
                            copyClipboardDocumentChildren(childUri, childDirectory)
                        }
                    } else {
                        val childFile = uniqueClipboardFile(target, childName)
                        try {
                            contentResolver.openInputStream(childUri)?.use { input ->
                                childFile.outputStream().use { output ->
                                    input.copyTo(output)
                                }
                            }
                        } catch (_: Exception) {
                            // Skip children that cannot be read.
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Folder contents may need a persisted permission.
        }
    }

    private fun clipboardFileName(uri: Uri, mime: String?): String {
        val original = sanitizeClipboardName(
            clipboardDisplayName(uri) ?: "clipboard-item"
        )
        if (original.substringAfterLast('.', "").isNotEmpty()) return original
        val extension = MimeTypeMap.getSingleton()
            .getExtensionFromMimeType(mime)
            ?.takeIf { it.isNotBlank() }
            ?: mime
                ?.substringAfter('/', "")
                ?.takeIf { it.matches(Regex("[A-Za-z0-9]{1,8}")) }
            ?: "bin"
        return "$original.$extension"
    }

    private fun clipboardDisplayName(uri: Uri): String? {
        if (uri.scheme == "content") {
            try {
                contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val index = cursor.getColumnIndex(
                            OpenableColumns.DISPLAY_NAME
                        )
                        if (index >= 0) {
                            val value = cursor.getString(index)
                            if (!value.isNullOrBlank()) return value
                        }
                    }
                }
            } catch (_: Exception) {
                // Fall back to the URI's last segment.
            }
        }
        return uri.lastPathSegment
            ?.substringAfterLast('/')
            ?.takeIf { it.isNotBlank() }
    }

    private fun sanitizeClipboardName(value: String): String {
        val sanitized = value
            .replace(Regex("[\\\\/:*?\"<>|]"), "_")
            .replace(Regex("\\p{Cntrl}"), "_")
            .trim()
            .trimEnd('.', ' ')
        return sanitized.ifEmpty { "clipboard-item" }
    }

    private fun uniqueClipboardFile(parent: File, fileName: String): File {
        val dot = fileName.lastIndexOf('.')
        val stem = if (dot > 0) fileName.substring(0, dot) else fileName
        val extension = if (dot > 0) fileName.substring(dot) else ""
        val key = "${parent.absolutePath}\u0000$stem\u0000$extension"
        var suffix = clipboardSuffixCounters[key] ?: 1
        val base = File(parent, fileName)
        if (!base.exists() && reservedClipboardPaths.add(base.absolutePath)) {
            clipboardSuffixCounters[key] = suffix
            return base
        }
        var candidate: File
        do {
            candidate = File(parent, "$stem ($suffix)$extension")
            suffix += 1
        } while (
            candidate.exists() ||
            !reservedClipboardPaths.add(candidate.absolutePath)
        )
        clipboardSuffixCounters[key] = suffix
        return candidate
    }

    private fun hasNotificationPermission(): Boolean {
        return Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (hasNotificationPermission() || notificationPermissionRequested) return
        if (Build.VERSION.SDK_INT < 33) return
        notificationPermissionRequested = true
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            notificationPermissionRequest
        )
    }

    private fun ensureNotificationPermission(result: MethodChannel.Result) {
        if (hasNotificationPermission()) {
            result.success(true)
            return
        }
        if (notificationPermissionRequested || notificationPermissionResult != null) {
            result.success(false)
            return
        }
        notificationPermissionResult = result
        requestNotificationPermissionIfNeeded()
    }

    private fun showNotification(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result
    ) {
        val title = call.argument<String>("title")?.trim().orEmpty()
            .ifEmpty { "LocalDrop" }
        val body = call.argument<String>("body")?.trim().orEmpty()
        val path = call.argument<String>("path")?.takeIf { it.isNotBlank() }
        val folder = call.argument<String>("folder")?.takeIf { it.isNotBlank() }
        val fileName = call.argument<String>("fileName")?.takeIf { it.isNotBlank() }
        val id = call.argument<Int>("id")
            ?: (System.currentTimeMillis() % Int.MAX_VALUE).toInt()
        if (!hasNotificationPermission()) {
            pendingNotifications.add(
                PendingNotification(title, body, path, folder, fileName, id)
            )
            requestNotificationPermissionIfNeeded()
            result.success(false)
            return
        }
        postNotification(title, body, path, folder, fileName, id)
        result.success(true)
    }

    private fun cancelNotification(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result
    ) {
        val id = call.argument<Int>("id")
        if (id == null) {
            result.error("invalid_arguments", "A notification ID is required.", null)
            return
        }
        pendingNotifications.removeAll { it.id == id }
        getSystemService(NotificationManager::class.java).cancel(id)
        result.success(null)
    }

    private fun showConflictNotification(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result
    ) {
        val title = call.argument<String>("title")?.trim().orEmpty()
            .ifEmpty { "File already exists" }
        val body = call.argument<String>("body")?.trim().orEmpty()
        val suggestedName = call.argument<String>("suggestedName")
        val id = call.argument<Int>("id")
            ?: (System.currentTimeMillis() % Int.MAX_VALUE).toInt()
        if (!hasNotificationPermission()) {
            result.success(false)
            return
        }
        postConflictNotification(title, body, suggestedName, id)
        result.success(true)
    }

    private fun postConflictNotification(
        title: String,
        body: String,
        suggestedName: String?,
        notificationId: Int
    ) {
        ensureConflictChannel()
        val openApp = PendingIntent.getActivity(
            this,
            notificationId,
            appLaunchIntent(notificationId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val overwrite = conflictActionPendingIntent(
            notificationId,
            "overwrite",
            null
        )
        val rename = conflictActionPendingIntent(
            notificationId,
            "rename",
            suggestedName
        )
        val cancel = conflictActionPendingIntent(
            notificationId,
            "cancel",
            null
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, conflictChannelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_localdrop)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(false)
            .setOngoing(true)
            .setContentIntent(openApp)
            .addAction(0, "Overwrite", overwrite)
            .addAction(0, "Rename", rename)
            .addAction(0, "Cancel", cancel)
            .build()
        getSystemService(NotificationManager::class.java).notify(
            notificationId,
            notification
        )
    }

    private fun conflictActionPendingIntent(
        notificationId: Int,
        action: String,
        suggestedName: String?
    ): PendingIntent {
        val intent = Intent(this, ConflictActionReceiver::class.java).apply {
            this.action = "$packageName.CONFLICT_ACTION"
            putExtra("id", notificationId)
            putExtra("action", action)
            if (!suggestedName.isNullOrBlank()) {
                putExtra("suggestedName", suggestedName)
            }
        }
        val requestCode = notificationId * 10 + when (action) {
            "overwrite" -> 1
            "rename" -> 2
            else -> 3
        }
        return PendingIntent.getBroadcast(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun ensureConflictChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(conflictChannelId) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    conflictChannelId,
                    "File conflicts",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description =
                        "Lets you overwrite, rename, or cancel incoming files that already exist"
                }
            )
        }
    }

    private fun postNotification(
        title: String,
        body: String,
        path: String? = null,
        folder: String? = null,
        fileName: String? = null,
        notificationId: Int = (System.currentTimeMillis() % Int.MAX_VALUE).toInt()
    ) {
        ensureNotificationChannel()
        val openIntent = notificationIntent(path, folder, fileName, notificationId)
        val openApp = PendingIntent.getActivity(
            this,
            notificationId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, notificationChannelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_localdrop)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(openApp)
            .build()
        getSystemService(NotificationManager::class.java).notify(
            notificationId,
            notification
        )
    }

    /**
     * Tapping a received-file notification opens the file itself. Request and
     * sent notifications have no path, so they bring LocalDrop to the front.
     * Launching the viewer directly also keeps the LocalDrop window from
     * covering the file after the tap.
     */
    private fun notificationIntent(
        path: String?,
        folder: String?,
        fileName: String?,
        notificationId: Int
    ): Intent {
        if (path != null) {
            fileIntent(path, fileName)?.let { intent ->
                return intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            contentFolderIntent(path, folder)?.let { intent ->
                return intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        }
        return appLaunchIntent(notificationId)
    }

    private fun appLaunchIntent(notificationId: Int): Intent {
        // Reuse the launcher intent so an existing LocalDrop task is brought
        // back to the front instead of a second activity instance being
        // created. The fallback keeps older devices working if the launcher
        // activity cannot be resolved.
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        if (launch != null) {
            launch.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
            )
            return launch
        }
        return Intent(this, MainActivity::class.java).apply {
            action = "$packageName.OPEN_NOTIFICATION"
            data = Uri.parse("localdrop://notification/$notificationId")
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
    }

    private fun captureNotificationTarget(intent: Intent?) {
        val path = intent?.getStringExtra("openPath") ?: return
        intent.removeExtra("openPath")
        pendingOpenPath = path
        pendingOpenFolder = intent.getStringExtra("openFolder")
        intent.removeExtra("openFolder")
        pendingOpenFileName = intent.getStringExtra("openFileName")
        intent.removeExtra("openFileName")
        flushNotificationTarget()
    }

    private fun flushNotificationTarget() {
        val path = pendingOpenPath ?: return
        val folder = pendingOpenFolder
        val fileName = pendingOpenFileName
        pendingOpenPath = null
        pendingOpenFolder = null
        pendingOpenFileName = null
        if (notificationTargetScheduled) return
        notificationTargetScheduled = true
        window.decorView.post {
            notificationTargetScheduled = false
            openNotificationTarget(path, folder, fileName)
        }
    }

    private fun openNotificationTarget(
        path: String,
        folder: String?,
        fileName: String?
    ) {
        // Open the received file first. If no viewer accepts it, reveal the
        // folder that contains it instead of silently leaving only the app.
        val file = fileIntent(path, fileName)
        if (file != null && startActivitySafely(file)) return
        val contentFolder = contentFolderIntent(path, folder)
        if (contentFolder != null && startActivitySafely(contentFolder)) return
        Log.w("LocalDrop", "No app could open the received item at $path")
    }

    private fun startActivitySafely(intent: Intent): Boolean {
        return try {
            startActivity(intent)
            true
        } catch (error: Exception) {
            Log.w("LocalDrop", "Could not launch ${intent.action}", error)
            false
        }
    }

    private fun contentFolderIntent(path: String, folder: String?): Intent? {
        if (!path.startsWith("content://")) return null
        return try {
            val fileUri = Uri.parse(path)
            val treeUri = Uri.parse(
                folder?.takeIf { it.startsWith("content://") } ?: path
            )
            val documentId = DocumentsContract.getDocumentId(fileUri)
            val parentId = documentId.substringBeforeLast('/', "")
            val parentUri = if (parentId.isNotEmpty()) {
                DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId)
            } else {
                DocumentsContract.buildDocumentUriUsingTree(
                    treeUri,
                    DocumentsContract.getTreeDocumentId(treeUri)
                )
            }
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(
                    parentUri,
                    DocumentsContract.Document.MIME_TYPE_DIR
                )
                .addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
        } catch (error: Exception) {
            Log.w("LocalDrop", "Could not open the folder for $path", error)
            null
        }
    }

    private fun fileIntent(path: String, fileName: String?): Intent? {
        return try {
            val uri = Uri.parse(path)
            if (uri.scheme == "content") {
                val mime = contentResolver.getType(uri)
                    ?.takeIf { it.isNotBlank() }
                    ?: mimeTypeFor(fileName ?: uri.lastPathSegment.orEmpty())
                return Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, mime)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val file = if (uri.scheme == "file") {
                File(uri.path ?: path)
            } else {
                File(path)
            }
            if (!file.exists()) return null
            val shared = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file
            )
            val mime = contentResolver.getType(shared)
                ?.takeIf { it.isNotBlank() }
                ?: mimeTypeFor(fileName ?: file.name)
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(shared, mime)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (error: Exception) {
            Log.w("LocalDrop", "Could not open the received file $path", error)
            null
        }
    }

    private fun mimeTypeFor(fileName: String): String {
        val extension = fileName.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
            ?: "*/*"
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(notificationChannelId) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    notificationChannelId,
                    "File transfers",
                    NotificationManager.IMPORTANCE_DEFAULT
                ).apply {
                    description = "Notifications for sent and received files"
                }
            )
        }
    }

    private fun pickSaveDirectory(result: MethodChannel.Result) {
        if (folderPickerResult != null) {
            result.error("picker_busy", "A folder picker is already open.", null)
            return
        }

        folderPickerResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        intent.addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
        )
        try {
            startActivityForResult(intent, folderPickerRequest)
        } catch (error: Exception) {
            folderPickerResult = null
            result.error("folder_picker_failed", error.message, null)
        }
    }

    private fun pickSendFolder(result: MethodChannel.Result) {
        if (folderPickerResult != null || sendFolderPickerResult != null) {
            result.error("picker_busy", "A folder picker is already open.", null)
            return
        }

        sendFolderPickerResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            startActivityForResult(intent, sendFolderPickerRequest)
        } catch (error: Exception) {
            sendFolderPickerResult = null
            result.error("folder_picker_failed", error.message, null)
        }
    }

    private fun importPickedFolder(uri: Uri, result: MethodChannel.Result) {
        fileExecutor.execute {
            try {
                val session = File(
                    cacheDir,
                    "localdrop_clipboard/${System.currentTimeMillis()}"
                )
                if (!session.mkdirs() && !session.exists()) {
                    throw IllegalStateException(
                        "Could not create a temporary folder."
                    )
                }
                reservedClipboardPaths.clear()
                clipboardSuffixCounters.clear()
                val target = uniqueClipboardFile(
                    session,
                    sanitizeClipboardName(treeDisplayName(uri) ?: "Folder")
                )
                if (!target.mkdirs() && !target.exists()) {
                    throw IllegalStateException(
                        "Could not create a temporary folder."
                    )
                }
                copyClipboardDocumentChildren(uri, target)
                runOnUiThread { result.success(target.absolutePath) }
            } catch (error: Exception) {
                runOnUiThread {
                    result.error(
                        "folder_copy_failed",
                        error.message,
                        null
                    )
                }
            }
        }
    }

    private fun treeDisplayName(uri: Uri): String? {
        val documentUri = try {
            DocumentsContract.buildDocumentUriUsingTree(
                uri,
                DocumentsContract.getTreeDocumentId(uri)
            )
        } catch (_: Exception) {
            uri
        }
        return clipboardDisplayName(documentUri) ?: clipboardDisplayName(uri)
    }

    private fun saveFileToTree(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        val treeUri = call.argument<String>("treeUri")?.let(Uri::parse)
        val sourcePath = call.argument<String>("sourcePath")
        val fileName = call.argument<String>("fileName")
        val relativeDirectory = call.argument<String>("relativeDirectory")
        val overwrite = call.argument<Boolean>("overwrite") ?: false
        if (treeUri == null || sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
            result.error("invalid_arguments", "A folder, source file, and name are required.", null)
            return
        }

        fileExecutor.execute {
            var destination: Uri? = null
            try {
                val parent = resolveDirectory(treeUri, relativeDirectory)
                destination = if (overwrite) {
                    findDocument(parent, fileName) ?: createUniqueDocument(
                        treeUri,
                        relativeDirectory,
                        fileName
                    )
                } else {
                    createUniqueDocument(treeUri, relativeDirectory, fileName)
                }
                val input = File(sourcePath).inputStream()
                val output = contentResolver.openOutputStream(
                    destination,
                    if (overwrite) "wt" else "w"
                ) ?: throw IllegalStateException("Could not open the selected folder.")
                input.use { source -> output.use { target -> source.copyTo(target) } }
                val savedUri = destination.toString()
                runOnUiThread { result.success(savedUri) }
            } catch (error: Exception) {
                val cleanupError = try {
                    // Only delete the document when it was created by this call.
                    if (!overwrite) {
                        destination?.let {
                            DocumentsContract.deleteDocument(contentResolver, it)
                        }
                    }
                    null
                } catch (cleanupException: Exception) {
                    cleanupException
                }
                runOnUiThread {
                    val message = listOfNotNull(
                        error.message,
                        cleanupError?.message
                    ).joinToString("; ")
                    result.error("save_failed", message, null)
                }
            }
        }
    }

    private fun fileExistsInTree(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result
    ) {
        val treeUri = call.argument<String>("treeUri")?.let(Uri::parse)
        val fileName = call.argument<String>("fileName")
        val relativeDirectory = call.argument<String>("relativeDirectory")
        if (treeUri == null || fileName.isNullOrBlank()) {
            result.error("invalid_arguments", "A folder and file name are required.", null)
            return
        }
        fileExecutor.execute {
            val exists = try {
                val parent = resolveDirectory(treeUri, relativeDirectory)
                documentExists(parent, fileName)
            } catch (error: Exception) {
                Log.w("LocalDrop", "Could not check the save folder", error)
                false
            }
            runOnUiThread { result.success(exists) }
        }
    }

    private fun findDocument(parentUri: Uri, fileName: String): Uri? {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            parentUri,
            DocumentsContract.getDocumentId(parentUri)
        )
        contentResolver.query(
            childrenUri,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE
            ),
            null,
            null,
            null
        )?.use { cursor ->
            val idColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID
            )
            val nameColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
            )
            val mimeColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_MIME_TYPE
            )
            while (cursor.moveToNext()) {
                if (idColumn < 0 || nameColumn < 0) continue
                if (cursor.getString(nameColumn) != fileName) continue
                if (mimeColumn >= 0 &&
                    cursor.getString(mimeColumn) ==
                    DocumentsContract.Document.MIME_TYPE_DIR
                ) {
                    continue
                }
                return DocumentsContract.buildDocumentUriUsingTree(
                    parentUri,
                    cursor.getString(idColumn)
                )
            }
        }
        return null
    }

    private fun createUniqueDocument(
        treeUri: Uri,
        relativeDirectory: String?,
        fileName: String
    ): Uri {
        val parentUri = resolveDirectory(treeUri, relativeDirectory)
        val dot = fileName.lastIndexOf('.')
        val stem = if (dot > 0) fileName.substring(0, dot) else fileName
        val extension = if (dot > 0) fileName.substring(dot) else ""
        var candidate = fileName
        var suffix = 1
        while (documentExists(parentUri, candidate)) {
            candidate = "$stem ($suffix)$extension"
            suffix += 1
        }

        val mimeType = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(extension.removePrefix(".").lowercase())
            ?: "application/octet-stream"
        return DocumentsContract.createDocument(
            contentResolver,
            parentUri,
            mimeType,
            candidate
        ) ?: throw IllegalStateException("Could not create the file in the selected folder.")
    }

    private fun resolveDirectory(treeUri: Uri, relativeDirectory: String?): Uri {
        val treeId = DocumentsContract.getTreeDocumentId(treeUri)
        var parent = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeId)
        if (relativeDirectory.isNullOrBlank()) return parent
        for (segment in relativeDirectory.split('/', '\\')) {
            val name = segment.trim()
            if (name.isEmpty() || name == "." || name == "..") continue
            parent = findOrCreateDirectory(parent, name)
        }
        return parent
    }

    private fun findOrCreateDirectory(parentUri: Uri, name: String): Uri {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            parentUri,
            DocumentsContract.getDocumentId(parentUri)
        )
        contentResolver.query(
            childrenUri,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE
            ),
            null,
            null,
            null
        )?.use { cursor ->
            val idColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID
            )
            val nameColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
            )
            val mimeColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_MIME_TYPE
            )
            while (cursor.moveToNext()) {
                if (nameColumn >= 0 && mimeColumn >= 0 &&
                    cursor.getString(nameColumn) == name &&
                    cursor.getString(mimeColumn) ==
                    DocumentsContract.Document.MIME_TYPE_DIR
                ) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                        parentUri,
                        cursor.getString(idColumn)
                    )
                }
            }
        }
        return DocumentsContract.createDocument(
            contentResolver,
            parentUri,
            DocumentsContract.Document.MIME_TYPE_DIR,
            name
        ) ?: throw IllegalStateException(
            "Could not create the folder in the selected location."
        )
    }

    private fun documentExists(parentUri: Uri, fileName: String): Boolean {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            parentUri,
            DocumentsContract.getDocumentId(parentUri)
        )
        contentResolver.query(
            childrenUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null
        )?.use { cursor ->
            val nameColumn = cursor.getColumnIndex(
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
            )
            while (cursor.moveToNext()) {
                if (nameColumn >= 0 && cursor.getString(nameColumn) == fileName) {
                    return true
                }
            }
        }
        return false
    }

    @Deprecated("Deprecated in Android")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == batteryOptimizationRequest) {
            val result = batteryOptimizationResult
            batteryOptimizationResult = null
            val powerManager = getSystemService(PowerManager::class.java)
            result?.success(
                Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                    powerManager.isIgnoringBatteryOptimizations(packageName)
            )
            return
        }
        if (requestCode == sendFolderPickerRequest) {
            val result = sendFolderPickerResult
            sendFolderPickerResult = null
            if (result == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                result.success(null)
                return
            }
            importPickedFolder(data.data!!, result)
            return
        }
        if (requestCode != folderPickerRequest) return

        val result = folderPickerResult
        folderPickerResult = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            result?.success(null)
            return
        }

        val uri = data.data!!
        val flags = data.flags and (
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
        try {
            contentResolver.takePersistableUriPermission(uri, flags)
            result?.success(uri.toString())
        } catch (error: SecurityException) {
            result?.error("folder_permission_failed", error.message, null)
        }
    }

    @Deprecated("Deprecated in Android")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != notificationPermissionRequest) return

        val granted = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
        val result = notificationPermissionResult
        notificationPermissionResult = null
        notificationPermissionRequested = false
        result?.success(granted)
        if (!granted) {
            pendingNotifications.clear()
            return
        }
        val queued = pendingNotifications.toList()
        pendingNotifications.clear()
        for (notification in queued) {
            postNotification(
                notification.title,
                notification.body,
                notification.path,
                notification.folder,
                notification.fileName,
                notification.id
            )
        }
    }

    override fun onDestroy() {
        conflictActionChannel = null
        platformChannel?.setMethodCallHandler(null)
        fileExecutor.shutdown()
        super.onDestroy()
    }

    companion object {
        private var conflictActionChannel: MethodChannel? = null

        fun dispatchConflictAction(
            id: Int,
            action: String,
            suggestedName: String?
        ) {
            val channel = conflictActionChannel ?: return
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                try {
                    channel.invokeMethod(
                        "conflictAction",
                        mapOf(
                            "id" to id,
                            "action" to action,
                            "suggestedName" to suggestedName
                        )
                    )
                } catch (error: Exception) {
                    Log.w("LocalDrop", "Could not deliver conflict action", error)
                }
            }
        }
    }
}
