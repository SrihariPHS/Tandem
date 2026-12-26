package com.srihari.tandem.app

import android.app.Activity
import android.app.AlertDialog
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import org.json.JSONObject
import java.io.File
import java.net.URL
import java.security.MessageDigest
import javax.net.ssl.HttpsURLConnection

/** Only the owner can grant installer permission. Revoking it stops background installs. */
class Updates : JobService() {
    companion object {
        private const val JOB = 4217
        private const val REPO = "SrihariPHS/Tandem"
        private const val APK = "Tandem-Android-arm64.apk"
        @Volatile var visible = false

        fun schedule(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (!context.getSharedPreferences("updates", MODE_PRIVATE).getBoolean("enabled", false)
                || !context.packageManager.canRequestPackageInstalls()) {
                scheduler.cancel(JOB)
                return
            }
            if (scheduler.getPendingJob(JOB) == null) {
                if (context is Activity && Build.VERSION.SDK_INT >= 33 &&
                    context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                    context.requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), JOB)
                }
                scheduler.schedule(JobInfo.Builder(JOB, ComponentName(context, Updates::class.java))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                    .setRequiresBatteryNotLow(true).setRequiresDeviceIdle(true)
                    .setPersisted(true).setPeriodic(12 * 60 * 60 * 1000L).build())
            }
        }

        fun settings(activity: Activity) {
            val prefs = activity.getSharedPreferences("updates", MODE_PRIVATE)
            val enabled = prefs.getBoolean("enabled", false) && activity.packageManager.canRequestPackageInstalls()
            AlertDialog.Builder(activity).setTitle("Automatic updates")
                .setMessage(if (enabled) "On. Tandem checks GitHub twice a day on unmetered networks when this phone is idle."
                    else "Tandem can check GitHub twice a day and install signed updates when this phone is idle on Wi-Fi. Allow installs from Tandem in Android settings. Android may still ask for approval.")
                .setNeutralButton("Cancel", null)
                .setPositiveButton(if (enabled) "Turn off" else "Turn on") { _, _ ->
                    prefs.edit().putBoolean("enabled", !enabled).apply()
                    if (!enabled && !activity.packageManager.canRequestPackageInstalls()) {
                        activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:" + activity.packageName)))
                    }
                    schedule(activity)
                }.show()
        }

        fun newer(tag: String, current: String): Boolean {
            if (!Regex("v[0-9]{1,6}([.][0-9]{1,6}){2}").matches(tag)) return false
            val parts = current.split('.').map { it.toIntOrNull() ?: return false }
            if (parts.size != 3) return false
            return tag.drop(1).split('.').map(String::toInt).zip(parts)
                .firstOrNull { it.first != it.second }?.let { it.first > it.second } ?: false
        }
    }

    @Volatile private var worker: Thread? = null
    override fun onStartJob(params: JobParameters): Boolean {
        val task = Thread {
            try { checkRelease() } catch (_: Exception) {
                // Offline, rate limited or unverifiable. Keep this build and retry next period.
            } finally {
                if (worker === Thread.currentThread()) jobFinished(params, false)
            }
        }
        worker = task
        task.start()
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val task = worker
        worker = null
        task?.interrupt()
        return false
    }

    private fun idle() = worker === Thread.currentThread() && !visible && ShareService.current == null &&
        packageManager.canRequestPackageInstalls() && getSharedPreferences("updates", MODE_PRIVATE).getBoolean("enabled", false)

    private fun fetch(url: String, file: File, limit: Long) {
        val conn = URL(url).openConnection() as HttpsURLConnection
        conn.connectTimeout = 10000
        conn.readTimeout = 20000
        try {
            check(conn.responseCode == 200 && conn.url.protocol == "https")
            conn.inputStream.use { input ->
                file.outputStream().use { output ->
                    val buf = ByteArray(65536)
                    var total = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        check(total <= limit && idle())
                        output.write(buf, 0, n)
                    }
                }
            }
        } finally { conn.disconnect() }
    }

    @Suppress("DEPRECATION")
    private fun checkRelease() {
        if (!idle()) return
        val installed = packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        val file = File.createTempFile("update", ".apk", cacheDir)
        try {
            fetch("https://api.github.com/repos/$REPO/releases/latest", file, 1048576)
            val installer = packageManager.packageInstaller
            // Do not pile up sessions if the owner has not answered an approval.
            if (installer.mySessions.any { it.appPackageName == packageName }) return
            val release = JSONObject(file.readText())
            val tag = release.getString("tag_name")
            if (!newer(tag, installed.versionName.orEmpty()) || release.getBoolean("prerelease") || release.getBoolean("draft")) return
            val assets = release.getJSONArray("assets")
            val asset = (0 until assets.length()).map { assets.getJSONObject(it) }.single { it.getString("name") == APK }
            fetch("https://github.com/$REPO/releases/download/$tag/$APK", file, 96L * 1024 * 1024)
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { stream ->
                val buffer = ByteArray(65536)
                while (true) {
                    val size = stream.read(buffer)
                    if (size < 0) break
                    digest.update(buffer, 0, size)
                }
            }
            check(asset.getString("digest") == "sha256:" + digest.digest().joinToString("") { "%02x".format(it) })
            val next = packageManager.getPackageArchiveInfo(file.path, PackageManager.GET_SIGNING_CERTIFICATES) ?: return
            check(next.packageName == packageName && next.versionName == tag.drop(1) && next.longVersionCode > installed.longVersionCode)
            check(next.signingInfo!!.apkContentsSigners.single() == installed.signingInfo!!.apkContentsSigners.single())
            if (idle()) install(file)
        } finally { file.delete() }
    }

    private fun install(file: File) {
        val installer = packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(packageName)
        if (Build.VERSION.SDK_INT >= 31) params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        val id = installer.createSession(params)
        try {
            installer.openSession(id).use { session ->
                session.openWrite("base.apk", 0, file.length()).use { out ->
                    file.inputStream().use { it.copyTo(out) }
                    session.fsync(out)
                }
                val callback = PendingIntent.getBroadcast(this, id, Intent(this, UpdateResult::class.java),
                    PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_MUTABLE)
                check(idle())
                session.commit(callback.intentSender)
            }
        } catch (e: Exception) {
            installer.abandonSession(id)
            throw e
        }
    }
}

class UpdateResult : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -1) != PackageInstaller.STATUS_PENDING_USER_ACTION) return
        val approval = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return
        val id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        val manager = context.getSystemService(android.app.NotificationManager::class.java)
        manager.createNotificationChannel(android.app.NotificationChannel("updates", "Updates", android.app.NotificationManager.IMPORTANCE_DEFAULT))
        val action = PendingIntent.getActivity(context, id, approval.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE)
        manager.notify(4217, android.app.Notification.Builder(context, "updates")
            .setSmallIcon(android.R.drawable.stat_sys_download_done).setContentTitle("Tandem update ready")
            .setContentText("Tap to approve the update in Android.").setContentIntent(action).setAutoCancel(true).build())
    }
}
