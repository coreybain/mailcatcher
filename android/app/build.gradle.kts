buildscript {
    if (project.file("google-services.json").isFile) {
        repositories { google(); mavenCentral() }
        dependencies { classpath("com.google.gms:google-services:4.4.2") }
    }
}

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

val devicePush = file("google-services.json").isFile
if (devicePush) apply(plugin = "com.google.gms.google-services")

android {
    namespace = "app.mailcatcher.android"
    compileSdk = 35
    sourceSets.getByName("main").java.srcDir(if (devicePush) "src/fcm/java" else "src/live/java")
    if (devicePush) {
        for (variant in listOf("debug", "release")) {
            sourceSets.getByName(variant).manifest.srcFile("src/fcm/AndroidManifest.xml")
        }
    }

    defaultConfig {
        applicationId = "app.mailcatcher.android"
        minSdk = 28
        targetSdk = 35
        val fleet = providers.environmentVariable("MCATCH_FLEET_URL").orNull.orEmpty()
        require(fleet.isEmpty() || Regex("https://[A-Za-z0-9.-]+(:[0-9]+)?").matches(fleet))
        buildConfigField("String", "FLEET_URL", "\"$fleet\"")
        versionCode = 1
        versionName = "0.1.0"
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin { jvmToolchain(17) }

dependencies {
    if (devicePush) implementation("com.google.firebase:firebase-messaging:25.1.3")
    implementation(platform("androidx.compose:compose-bom:2025.06.00"))
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.work:work-runtime-ktx:2.10.5")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("org.jsoup:jsoup:1.21.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250517")
}
