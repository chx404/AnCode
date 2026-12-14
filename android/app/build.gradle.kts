import org.gradle.api.tasks.Sync

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

val engineAssets = layout.buildDirectory.dir("generated/orcaAssets")
val stageEngine by tasks.registering(Sync::class) {
    from(rootProject.file("../daemon")) { include("*.ts"); into("engine") }
    into(engineAssets)
}
tasks.matching { it.name == "preBuild" }.configureEach { dependsOn(stageEngine) }

android {
    namespace = "dev.orcamobile.app"
    compileSdk = 36
    defaultConfig {
        applicationId = "dev.orcamobile.app"
        minSdk = 26
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk { abiFilters.clear(); abiFilters.add("arm64-v8a") }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    sourceSets.getByName("main").assets.srcDir(engineAssets)
    packaging {
        jniLibs {
            useLegacyPackaging = true
            // These .so entries are executable PIE or third-party loaders.
            keepDebugSymbols += setOf("**/liborca_pty.so", "**/libproot*.so", "**/libbusybox.so")
        }
    }
    signingConfigs {
        create("sideload") {
            // Public test key, committed on purpose so every CI build has the same
            // signature and sideload updates install without uninstalling.
            // Never use it for a published release.
            storeFile = file("orca-test.jks")
            storePassword = "orcatest"
            keyAlias = "orca"
            keyPassword = "orcatest"
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("sideload")
        }
    }
}
kotlin { jvmToolchain(17) }
flutter { source = "../.." }
dependencies { implementation("org.apache.commons:commons-compress:1.28.0") }
