allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// Plugins with native code (fvp) compile for every ABI by default. Build only
// the ones this build asked for (flutter build --target-platform).
val wantedAbis: List<String> =
    (findProperty("target-platform") as String?).orEmpty().split(",").mapNotNull {
        when (it.trim()) {
            "android-arm" -> "armeabi-v7a"
            "android-arm64" -> "arm64-v8a"
            "android-x64" -> "x86_64"
            else -> null
        }
    }
if (wantedAbis.isNotEmpty()) {
    subprojects {
        pluginManager.withPlugin("com.android.library") {
            extensions
                .getByType(com.android.build.api.variant.LibraryAndroidComponentsExtension::class.java)
                .finalizeDsl {
                    it.defaultConfig.ndk.abiFilters.clear()
                    it.defaultConfig.ndk.abiFilters.addAll(wantedAbis)
                }
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
