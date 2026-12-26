package com.srihari.tandem.app

import android.app.job.JobScheduler
import android.content.Context
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class UpdatesTest {
    @Test fun stableVersionsOnly() {
        assertTrue(Updates.newer("v2.0.10", "2.0.9"))
        assertTrue(Updates.newer("v3.0.0", "2.1.1"))
        for (tag in listOf("v2.0.1", "v2.0.2", "v3.0.0-beta", "v2.0.3/other", "latest")) {
            assertFalse(Updates.newer(tag, "2.0.2"))
        }
    }

    @Test fun schedulingRequiresConsentAndInstallerPermission() {
        val app = RuntimeEnvironment.getApplication()
        val jobs = app.getSystemService(JobScheduler::class.java)
        val prefs = app.getSharedPreferences("updates", Context.MODE_PRIVATE)
        Updates.schedule(app)
        assertTrue(jobs.allPendingJobs.isEmpty())
        prefs.edit().putBoolean("enabled", true).apply()
        Updates.schedule(app)
        assertTrue(jobs.allPendingJobs.isEmpty())
        shadowOf(app.packageManager).setCanRequestPackageInstalls(true)
        Updates.schedule(app)
        Updates.schedule(app)
        val job = jobs.allPendingJobs.single()
        assertTrue(job.isRequireDeviceIdle && job.isRequireBatteryNotLow && job.isPersisted)
        prefs.edit().putBoolean("enabled", false).apply()
        Updates.schedule(app)
        assertTrue(jobs.allPendingJobs.isEmpty())
    }
}
