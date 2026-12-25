package app.localdrop.localdrop

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/// Receives the Overwrite/Rename/Cancel choices from a file-conflict
/// notification and forwards them to the running Flutter engine without
/// bringing the app forward.
class ConflictActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra("id", -1)
        val action = intent.getStringExtra("action") ?: return
        val suggestedName = intent.getStringExtra("suggestedName")
        if (id >= 0) {
            try {
                context.getSystemService(NotificationManager::class.java).cancel(id)
            } catch (_: Exception) {
                // The notification may already be gone.
            }
        }
        MainActivity.dispatchConflictAction(id, action, suggestedName)
    }
}
