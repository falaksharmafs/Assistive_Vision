# R8 / ProGuard rules for release builds.
#
# The google_mlkit_text_recognition plugin declares every script recogniser as
# `compileOnly`, so its Dart-facing initialize() method references all five
# even though only the ones you actually depend on get packaged. R8 sees the
# unresolved references and fails the build.
#
# We bundle Latin and Devanagari (see app/build.gradle.kts — Devanagari is
# there because Indian signage is routinely Hindi or Marathi, and Latin-only
# recognition would silently skip half of it). The remaining three are
# genuinely unused, so tell R8 not to worry about them.
-dontwarn com.google.mlkit.vision.text.chinese.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# ML Kit loads recogniser options reflectively via its own registry.
-keep class com.google.mlkit.vision.text.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_text** { *; }

# TensorFlow Lite reaches native code through FFI, but the GPU/NNAPI delegate
# shims are resolved by name.
-keep class org.tensorflow.lite.** { *; }
-dontwarn org.tensorflow.lite.**
