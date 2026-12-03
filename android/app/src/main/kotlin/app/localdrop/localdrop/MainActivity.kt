package app.localdrop.localdrop

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "localdrop/platform"
    private val folderPickerRequest = 4401
    private val notificationPermissionRequest = 4402
    private val fileExecutor = Executors.newSingleThreadExecutor()
    private var folderPickerResult: MethodChannel.Result? = null
    private var backgroundToggleResult: MethodChannel.Result? = null
    private var platformChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        platformChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelName
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setBackgroundEnabled" -> setBackgroundEnabled(
                        call.argument<Boolean>("enabled") ?: false,
                        result
                    )
                    "pickSaveDirectory" -> pickSaveDirectory(result)
                    "saveFileToTree" -> saveFileToTree(call, result)
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun setBackgroundEnabled(enabled: Boolean, result: MethodChannel.Result) {
        if (!enabled) {
            stopService(Intent(this, BackgroundPresenceService::class.java))
            result.success(null)
            return
        }

        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            backgroundToggleResult = result
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                notificationPermissionRequest
            )
            return
        }

        startBackgroundPresence(result)
    }

    private fun startBackgroundPresence(result: MethodChannel.Result) {
        try {
            val intent = Intent(this, BackgroundPresenceService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("background_start_failed", error.message, null)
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

    private fun saveFileToTree(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        val treeUri = call.argument<String>("treeUri")?.let(Uri::parse)
        val sourcePath = call.argument<String>("sourcePath")
        val fileName = call.argument<String>("fileName")
        if (treeUri == null || sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
            result.error("invalid_arguments", "A folder, source file, and name are required.", null)
            return
        }

        fileExecutor.execute {
            var destination: Uri? = null
            try {
                destination = createUniqueDocument(treeUri, fileName)
                val input = File(sourcePath).inputStream()
                val output = contentResolver.openOutputStream(destination)
                    ?: throw IllegalStateException("Could not open the selected folder.")
                input.use { source -> output.use { target -> source.copyTo(target) } }
                val savedUri = destination.toString()
                runOnUiThread { result.success(savedUri) }
            } catch (error: Exception) {
                val cleanupError = try {
                    destination?.let {
                        DocumentsContract.deleteDocument(contentResolver, it)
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

    private fun createUniqueDocument(treeUri: Uri, fileName: String): Uri {
        val treeId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeId)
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

        val result = backgroundToggleResult
        backgroundToggleResult = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            if (result != null) startBackgroundPresence(result)
        } else {
            result?.error(
                "notification_permission_denied",
                "Allow notifications to keep LocalDrop running in the background.",
                null
            )
        }
    }

    override fun onDestroy() {
        platformChannel?.setMethodCallHandler(null)
        fileExecutor.shutdown()
        super.onDestroy()
    }
}
