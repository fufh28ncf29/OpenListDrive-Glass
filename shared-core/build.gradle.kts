import org.jetbrains.kotlin.gradle.plugin.mpp.apple.XCFramework

plugins {
    kotlin("multiplatform") version "2.1.21"
    kotlin("plugin.serialization") version "2.1.21"
}

group = "io.openlistdrive"
version = "1.0.0"

kotlin {
    jvmToolchain(17)

    jvm {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }

    val xcf = XCFramework("OpenListSharedCore")
    val appleTargets = listOf(
        macosArm64(),
        iosArm64(),
        iosSimulatorArm64()
    )
    appleTargets.forEach { target ->
        target.binaries.framework {
            baseName = "OpenListSharedCore"
            isStatic = true
            xcf.add(this)
        }
    }

    mingwX64 {
        binaries {
            sharedLib {
                baseName = "openlist_shared_core"
            }
        }
    }

    sourceSets {
        val commonMain by getting {
            dependencies {
                implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.8.0")
            }
        }
        val commonTest by getting {
            dependencies {
                implementation(kotlin("test"))
            }
        }
        val jvmMain by getting
        val appleMain by creating {
            dependsOn(commonMain)
        }
        appleTargets.forEach { target ->
            getByName("${target.name}Main").dependsOn(appleMain)
        }
        val mingwX64Main by getting
    }
}
