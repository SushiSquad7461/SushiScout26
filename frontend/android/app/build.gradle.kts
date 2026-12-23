import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Load release signing config from key.properties (gitignored). Absent on a fresh
// checkout / CI without secrets, in which case only debug and profile can be built.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}
// .github/workflows/release.yml builds without the key, and signs the APK in a
// later job that runs no build code. Only that workflow sets this.
val unsignedRelease = System.getenv("SUSHISCOUT_UNSIGNED_RELEASE") == "true"

android {
    namespace = "com.sushiscout.frontend"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.sushiscout.frontend"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = rootProject.file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
            }
        }
    }

    buildTypes {
        release {
            // Never fall back to the debug key. It differs on every machine and has a
            // well-known password, and Android refuses to update an app signed with it
            // to a real release. With no key.properties this is null, and the check at
            // the end of this file stops the build.
            signingConfig = signingConfigs.findByName("release")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
        debug {
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    packaging {
        resources {
            excludes += listOf(
                "/META-INF/{AL2.0,LGPL2.1}",
                "META-INF/INDEX.LIST",
                "META-INF/io.netty.versions.properties"
            )
        }
    }
}

flutter {
    source = "../.."
}

// Without a signing config, Gradle reports success and leaves an unsigned release.
// Fail before anything compiles instead. Only packaging is blocked, so debug builds,
// profile builds, and release lint still work without the key.
if (!hasReleaseKeystore && !unsignedRelease) {
    gradle.taskGraph.whenReady {
        val packagesRelease = allTasks.any {
            it.project == project && it.name in setOf("packageRelease", "packageReleaseBundle")
        }
        if (packagesRelease) {
            throw GradleException(
                "Cannot build a release: ${keystorePropertiesFile.path} is missing. " +
                    "Create it with storeFile, storePassword, keyAlias, and keyPassword " +
                    "for the release key, or use a debug or profile build."
            )
        }
    }
}
