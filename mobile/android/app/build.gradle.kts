import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

val keystoreProperties = Properties()
val keystorePropertiesFile =
    sequenceOf(
        rootProject.file("../../key.properties"),
        rootProject.file("../../secure-keys/key.properties"),
        rootProject.file("key.properties"),
    ).firstOrNull { it.exists() }
val hasReleaseKeystore = keystorePropertiesFile != null
// CI exports an unsigned APK. Only the owner's machine holds the signing key.
val unsignedRelease = System.getenv("MUXAGENT_UNSIGNED_RELEASE") == "1"
val isReleaseBuild = gradle.startParameter.taskNames.any {
    it.contains("release", ignoreCase = true)
}

if (unsignedRelease && hasReleaseKeystore) {
    error("Unsigned builds must not have a signing configuration.")
} else if (hasReleaseKeystore) {
    FileInputStream(keystorePropertiesFile!!).use { keystoreProperties.load(it) }
} else if (isReleaseBuild && !unsignedRelease) {
    error(
        "Missing key.properties. Supported locations: ../../key.properties " +
            "../../secure-keys/key.properties or android/key.properties. Copy android/key.properties.example " +
            "and point it to your upload keystore before building a release.",
    )
}

android {
    namespace = "ai.soloflux.muxagent"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        applicationId = "ai.soloflux.muxagent"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            isDebuggable = false
            signingConfig = signingConfigs.findByName("release")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
