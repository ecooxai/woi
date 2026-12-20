plugins {
    id("com.android.application")
    id("com.chaquo.python")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.woi.woi"
    testBuildType = providers.gradleProperty("woiTestBuildType").orElse("debug").get()
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.woi.woi"
        testInstrumentationRunner = "dev.woi.woi.PythonInstrumentation"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 24)
        ndk { abiFilters.clear() }
        targetSdk = flutter.targetSdkVersion
        // Each ABI flavor preserves Flutter's previous split APK version offset.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Chaquopy packages Python native modules as assets. ABI flavors keep
    // both those assets and JNI libraries aligned without APK split conflicts.
    flavorDimensions += "abi"
    productFlavors {
        create("armv7") {
            dimension = "abi"
            ndk { abiFilters += "armeabi-v7a" }
            versionCode = flutter.versionCode + 1000
        }
        create("arm64") {
            dimension = "abi"
            ndk { abiFilters += "arm64-v8a" }
            versionCode = flutter.versionCode + 2000
        }
        create("x64") {
            dimension = "abi"
            ndk { abiFilters += "x86_64" }
            versionCode = flutter.versionCode + 4000
        }
    }

    lint {
        // Half of the time of a release build went to lint. Run it by itself:
        // ./gradlew -PwoiReleaseLint=true :app:lintVitalArm64Release
        checkReleaseBuilds = providers.gradleProperty("woiReleaseLint").orNull == "true"
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
            proguardFiles("proguard-rules.pro")
            // Shrinking resources makes the version number an input of R8, so
            // every new version ran R8 (2 min) again with the same code.
            isShrinkResources = false
            // Symbol tables are only for the Play Store's crash reports.
            ndk { debugSymbolLevel = "none" }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// Flutter makes the Android resources wait for the whole Dart compile, and
// Kotlin and R8 wait for the resources. They do not use its output: the assets
// go through compress<Variant>Assets, which waits for the copy by itself.
// Without that wait, and with the Dart compile queued behind R8's inputs, R8
// runs in its worker next to the Dart compile instead of after it.
gradle.projectsEvaluated {
    tasks.names.mapNotNull { Regex("minify(\\w+Release)WithR8").matchEntire(it)?.groupValues?.get(1) }.forEach { variant ->
        val resources = listOf("process${variant}Resources", "generate${variant}RFile")
        tasks.matching { it.name in resources }.forEach { task ->
            task.setDependsOn(
                task.dependsOn.filterNot { it is Task && it.name.startsWith("copyFlutterAssets") },
            )
        }
        val r8Inputs =
            resources +
                listOf(
                    "compile${variant}Kotlin",
                    "compile${variant}JavaWithJavac",
                    "expand${variant}ArtProfileWildcards",
                    "merge${variant}GeneratedProguardFiles",
                    "merge${variant}JavaResource",
                    "merge${variant}StartupProfile",
                )
        tasks.matching { it.name == "compileFlutterBuild$variant" }.configureEach {
            mustRunAfter(tasks.matching { it.name in r8Inputs })
        }
    }
}

// Python 3.11 preserves support for the app's 32-bit and 64-bit ABIs.
// Source packaging avoids requiring this exact Python minor on the build host.
chaquopy {
    defaultConfig {
        version = "3.11"
        pyc {
            src = false
            pip = false
            stdlib = false
        }
    }
}

dependencies {
    // Same SDK as flutter_webrtc 1.6.3. Woi's tiny package bridge updates the
    // next AudioTrack's public attributes when the live route changes.
    implementation("io.github.webrtc-sdk:android:150.7871.04")
    testImplementation("junit:junit:4.13.2")
}
