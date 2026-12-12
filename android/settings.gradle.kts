pluginManagement {
    val properties = java.util.Properties().apply {
        val config = file("local.properties")
        if (config.isFile) config.inputStream().use { load(it) }
    }
    val flutterSdk = properties.getProperty("flutter.sdk") ?: System.getenv("FLUTTER_ROOT")
        ?: error("Set flutter.sdk in android/local.properties or FLUTTER_ROOT")
    includeBuild("$flutterSdk/packages/flutter_tools/gradle")
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "8.11.1" apply false
    id("org.jetbrains.kotlin.android") version "2.2.0" apply false
}
include(":app")
