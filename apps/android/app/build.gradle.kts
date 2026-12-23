plugins { id("com.android.application") }

android {
    namespace = "com.srihari.tandem.app"
    compileSdk = 36
    defaultConfig {
        // Not the old app's ID, so both can be installed while you try this one.
        applicationId = "com.srihari.tandem.app"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "2.0.0"
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }
    lint { warningsAsErrors = true; abortOnError = true; disable += listOf("GradleDependency", "AndroidGradlePluginVersion", "OldTargetApi", "NewerVersionAvailable") }
}

// The interface is built once, in ui/, and copied in.
val web = tasks.register<Sync>("copyInterface") {
    val source = rootDir.resolve("../../ui/dist")
    doFirst { require(source.resolve("index.html").exists()) { "Build the interface first: cd ui && npm ci && npm run build" } }
    from(source)
    into(layout.buildDirectory.dir("interface/web"))
}
android.sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("interface"))
tasks.named("preBuild") { dependsOn(web) }

dependencies {
    implementation("androidx.webkit:webkit:1.14.0")
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
}
