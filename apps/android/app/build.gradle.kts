plugins { id("com.android.application") }

android {
    namespace = "com.srihari.tandem.app"
    compileSdk = 36
    defaultConfig {
        // Not the old app's ID, so both can be installed while you try this one.
        applicationId = "com.srihari.tandem.app"
        minSdk = 29
        targetSdk = 36
        versionCode = 3
        versionName = "2.0.2"
        ndk { abiFilters += "arm64-v8a" }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "keep.pro")
        }
    }
    testOptions { unitTests.isIncludeAndroidResources = true }
    lint { warningsAsErrors = true; abortOnError = true; disable += listOf("ChromeOsAbiSupport", "GradleDependency", "AndroidGradlePluginVersion", "OldTargetApi", "NewerVersionAvailable") }
}

// The interface is built once, in ui/, and copied in.
abstract class CopyInterface : DefaultTask() {
    @get:InputDirectory @get:PathSensitive(PathSensitivity.RELATIVE) abstract val from: DirectoryProperty
    @get:OutputDirectory abstract val into: DirectoryProperty
    @get:Inject abstract val files: FileSystemOperations

    @TaskAction fun copy() {
        require(from.file("index.html").get().asFile.exists()) { "Build the interface first: cd ui && npm ci && npm run build" }
        files.sync { from(this@CopyInterface.from); into(this@CopyInterface.into.dir("web")) }
    }
}
val web = tasks.register<CopyInterface>("copyInterface") { from = layout.settingsDirectory.dir("../../ui/dist") }
androidComponents.onVariants { it.sources.assets?.addGeneratedSourceDirectory(web, CopyInterface::into) }

// The host, built by apps/android/build-native.sh, with the Java half of WebRTC that belongs to it.
android.sourceSets["main"].jniLibs.directories.add("../native/out/jni")

dependencies {
    implementation(files("../native/out/libwebrtc.jar"))
    implementation("androidx.webkit:webkit:1.18.0")
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.16")
}
