plugins {
    id("com.android.application") version "8.13.2"
}

android {
    namespace = "dev.voly.netfixture"
    compileSdk = 35
    buildToolsVersion = "35.0.0"
    defaultConfig {
        applicationId = "dev.voly.netfixture"
        minSdk = 26
        targetSdk = 35
    }
}

dependencies {
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
}
