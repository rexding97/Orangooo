# ML Kit 的组件注册类由 Manifest 元数据通过反射实例化，R8 会删掉它们的无参构造，导致
# OCR 启动时 MlKitContext 组件表里没有识别器（NPE / NoSuchMethodException）。保留这些类。
-keep class com.google.mlkit.common.internal.CommonComponentRegistrar { *; }
-keep class com.google.mlkit.vision.common.internal.VisionCommonRegistrar { *; }
-keep class com.google.mlkit.vision.text.internal.TextRegistrar { *; }
