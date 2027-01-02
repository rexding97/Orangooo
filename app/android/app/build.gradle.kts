plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 过渡包需要覆盖旧版，必须显式选择，且限制在独立的历史版本。
val legacyBridge = providers.environmentVariable("ORANGOOO_LEGACY_BRIDGE").orNull == "1"

// 看照片的识别组件不在公开仓库里。不设这个路径也能编译，时光里就只显示原照片。
val visionDir = providers.environmentVariable("ORANGOOO_VISION_DIR").orNull?.takeIf { it.isNotBlank() }

android {
    if (legacyBridge) {
        require(flutter.versionName == "0.6.9" && flutter.versionCode > 2138) {
            "Bridge requires version 0.6.9 and an increased build number"
        }
        sourceSets.getByName("release").manifest.srcFile("src/bridge/AndroidManifest.xml")
    }
    visionDir?.let {
        require(file("$it/assets/vision").isDirectory) { "ORANGOOO_VISION_DIR has no assets/vision: $it" }
        sourceSets.getByName("main").java.srcDir("$it/kotlin")
        sourceSets.getByName("main").assets.srcDir("$it/assets")
        sourceSets.getByName("test").java.srcDir("$it/test")
    }
    namespace = "cn.rexding.tuantuan"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // 独立安装，保留旧版的 Kotlin 类名和跨包迁移动作。
        applicationId = if (legacyBridge) "cn.rexding.tuantuan" else "cn.rexding.orangooo"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    lint {
        // AGP 自带 lint 分析 image_picker_android 时崩溃（NoSuchMethodError，lint 自身 bug），
        // 关闭 release 构建时的 lintVital 检查；不影响产物。工具链修复后可删掉。
        checkReleaseBuilds = false
    }

    // 原生库在安装包里压缩存放：下载小一半，装好后系统会解压一份，多占些空间。
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }

    val store = providers.environmentVariable("ORANGOOO_SIGNING_STORE").orNull
    val passwordFile = providers.environmentVariable("ORANGOOO_SIGNING_PASSWORD_FILE").orNull
    val releaseKey = signingConfigs.create("release") {
        storeType = "PKCS12"
        keyAlias = "orangooo"
        // 始终配置签名，缺文件时由 validateSigningRelease 阻止产出。
        storeFile = file(store ?: "MISSING_ORANGOOO_SIGNING_STORE")
        val password = passwordFile?.let { file(it).readText().trimEnd() } ?: ""
        storePassword = password
        keyPassword = password
    }
    buildTypes {
        configureEach {
            if (name == "debug" || name == "profile") applicationIdSuffix = ".$name"
        }
        release {
            signingConfig = if (legacyBridge) signingConfigs.getByName("debug") else releaseKey
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

tasks.matching { !legacyBridge && it.name == "validateSigningRelease" }.configureEach {
    doFirst {
        require(!System.getenv("ORANGOOO_SIGNING_STORE").isNullOrBlank() &&
                !System.getenv("ORANGOOO_SIGNING_PASSWORD_FILE").isNullOrBlank()) {
            "Release requires ORANGOOO_SIGNING_STORE and ORANGOOO_SIGNING_PASSWORD_FILE"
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

dependencies {
    // 不要升到 1.29 及以后：从那版起它会在 App 启动时收集设备信息发给微软（TelemetryInitializer）。
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.28.0")

    testImplementation("junit:junit:4.13.2")
    // 电脑上跑识别测试用的本机库，不进安装包。
    testImplementation("com.microsoft.onnxruntime:onnxruntime:1.28.0")
}
