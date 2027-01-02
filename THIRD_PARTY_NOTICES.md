# Third-party notices

This project uses open-source dependencies listed in `server/go.mod`, `signald/go.mod` and `app/pubspec.yaml`.
Their licenses remain with their respective copyright holders.

## Android / Flutter notes

- **PP-OCRv6** tiny detection and recognition models (PaddlePaddle / PaddleOCR, Apache-2.0), in the ONNX
  format published by RapidOCR (Apache-2.0), are bundled in `app/android/app/src/main/assets/ocr/` and
  used for on-device OCR. SHA-256: det `f42c0fbd…b7894bd3d5`, rec `e16e242d…49bad251b`.
- **ONNX Runtime** (`com.microsoft.onnxruntime:onnxruntime-android`, MIT) runs these models on the CPU.
- **Photo recognition models** (MIT and Apache-2.0) are included only in the official APK, not in this
  repository. Their full license texts ship inside the APK at `assets/vision/LICENSES.txt`.
- **WebRTC** (via `flutter_webrtc`, BSD/MIT) provides the direct device-to-device connection.
- **Google ML Kit barcode scanning** (via `mobile_scanner`) is used to scan pairing QR codes on device,
  It is subject to Google's ML Kit terms and is not an open-source component. Check its terms before
  redistributing or publishing a fully FOSS build (e.g. F-Droid).
- Flutter plugins (image_picker, shared_preferences, drift, etc.) follow their respective
  package licenses.

## Fonts / icons / preset data

- Built-in vector icons and app branding: project assets, copyright the project authors.
- `app/assets/about/` holds the author's own WeChat contact and donation QR codes. Replace or remove them
  if you publish a modified build.
- Category preset icon packs are **not** shipped in this repository. `ledgerd category import-preset`
  accepts a directory you provide yourself (`preset.json` + `icons/`); make sure you have the right
  to use any images you import.
- Tag presets are likewise not shipped; `ledgerd tag import-preset` reads a `preset.json` you provide.
