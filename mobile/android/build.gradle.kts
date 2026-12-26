plugins {
    id("com.android.application") version "8.9.2"
    id("org.jetbrains.kotlin.android") version "2.1.21"
    id("org.jetbrains.kotlin.plugin.compose") version "2.1.21"
}
val readerAssets = layout.buildDirectory.dir("generated/readerAssets")
val stageReaderAssets by tasks.registering(Sync::class) {
    from(layout.projectDirectory.dir("../../shared/book-reader")) { into("book-reader") }
    into(readerAssets)
}

android {
    sourceSets.getByName("main").assets.srcDir(readerAssets)
    namespace = "io.openlistdrive.mobile"
    compileSdk = 35
    defaultConfig {
        applicationId = "io.openlistdrive.mobile.stable"
        minSdk = 30
        targetSdk = 35
        versionCode = providers.gradleProperty("driveCode").orNull?.toInt()
            ?: System.getenv("GITHUB_RUN_NUMBER")?.toIntOrNull() ?: 2
        versionName = "0.3.5"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters += "arm64-v8a" }
    }
    buildFeatures { compose = true; buildConfig = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}
tasks.named("preBuild") { dependsOn(stageReaderAssets) }

dependencies {
    implementation("io.openlistdrive:openlist-shared-core:1.0.0")
    implementation("org.videolan.android:libvlc-all:3.6.5")
    implementation("androidx.media3:media3-datasource-okhttp:1.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.3.0")
    androidTestImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("junit:junit:4.13.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.media3:media3-exoplayer:1.6.1")
    implementation("androidx.media3:media3-session:1.6.1")
    implementation("androidx.media3:media3-ui:1.6.1")
    implementation(files("../../core/openlist.aar"))
    implementation(platform("androidx.compose:compose-bom:2025.05.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.exifinterface:exifinterface:1.4.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
}
