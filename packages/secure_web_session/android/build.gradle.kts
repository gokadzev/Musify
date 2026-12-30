group = "com.gokadzev.secure_web_session"
version = "1.0.0"

plugins {
    id("com.android.library")
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

android {
    namespace = "com.gokadzev.secure_web_session"
    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        minSdk = 24
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}
