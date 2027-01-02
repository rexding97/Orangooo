# ONNX Runtime 的原生库按名字找这些 Java 类和字段，不能改名或删掉。
-keep class ai.onnxruntime.** { *; }

# 识别组件按名字加载，不在这个仓库里，没有也不影响打包。
-keep class cn.rexding.tuantuan.vision.OfficialPhotoAnalyzers { <init>(); }
