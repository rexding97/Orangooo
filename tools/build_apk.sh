#!/bin/sh
# 本地构建：自动递增 pubspec build 号 → analyze/test → 构建 arm64 release APK → 复制到 dist/。
# 用法：
#   ./tools/build_apk.sh [label]
#   SKIP_TESTS=1 ./tools/build_apk.sh local-quick     # 跳过 analyze/test（仅本地快速验证）
#   INSTALL=1 ./tools/build_apk.sh local-fix          # 构建后若 adb 有设备则自动覆盖安装
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP="$ROOT/app"
DIST="$ROOT/dist"
LABEL=${1:-}

if [ -n "${FLUTTER_ROOT:-}" ] && [ -x "$FLUTTER_ROOT/bin/flutter" ]; then
  FLUTTER="$FLUTTER_ROOT/bin/flutter"
else
  FLUTTER=$(command -v flutter || true)
fi
if [ -z "$FLUTTER" ]; then
  echo "找不到 flutter，请把 flutter 加入 PATH 或设置 FLUTTER_ROOT" >&2
  exit 1
fi

cd "$APP"
# 在递增本地构建编号之前检查配置。
if [ ! -s "${ORANGOOO_SIGNING_STORE:-}" ] || [ ! -s "${ORANGOOO_SIGNING_PASSWORD_FILE:-}" ]; then
  echo "缺少正式签名文件或口令文件，见 docs/development.md" >&2
  exit 1
fi
LINE=$(grep -E '^version:' pubspec.yaml | head -1 | awk '{print $2}')
VERSION_NAME=${LINE%%+*}
if [ "$VERSION_NAME" = "$LINE" ]; then
  BUILD=0
else
  BUILD=${LINE#*+}
fi
NEW_BUILD=$((BUILD + 1))
VERSION_CODE=$((2000 + NEW_BUILD))
LABEL=${LABEL:-build$NEW_BUILD}
OUT="$DIST/orangooo-${LABEL}-arm64.apk"

echo "==> 版本: ${VERSION_NAME}+${BUILD} -> ${VERSION_NAME}+${NEW_BUILD} (versionCode ${VERSION_CODE}, tag ${LABEL})"
perl -0pi -e "s/^version: .*/version: ${VERSION_NAME}+${NEW_BUILD}/m" pubspec.yaml

if [ "${SKIP_TESTS:-0}" != "1" ]; then
  echo "==> flutter analyze / test"
  "$FLUTTER" analyze --no-pub
  "$FLUTTER" test
fi

# 有 dart_defines.local.json 就带进安装包（默认的发现服务地址和口令），没有就是不预置。
DEFINES=
if [ -f dart_defines.local.json ]; then
  echo "==> 带上 dart_defines.local.json"
  DEFINES=--dart-define-from-file=dart_defines.local.json
fi

echo "==> flutter build apk (arm64 release)"
"$FLUTTER" build apk --release --split-per-abi --target-platform android-arm64 --build-number "$VERSION_CODE" $DEFINES

mkdir -p "$DIST"
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk "$OUT"
if command -v sha256sum >/dev/null 2>&1; then
  SHA=$(sha256sum "$OUT" | awk '{print $1}')
else
  SHA=$(shasum -a 256 "$OUT" | awk '{print $1}')
fi
SIZE=$(ls -lh "$OUT" | awk '{print $5}')
echo "==> APK: $OUT"
echo "    size: $SIZE"
echo "    sha256: $SHA"

if [ "${INSTALL:-0}" = "1" ]; then
  if [ -n "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]; then
    ADB="${ANDROID_HOME:-$ANDROID_SDK_ROOT}/platform-tools/adb"
  else
    ADB=$(command -v adb || true)
  fi
  if [ -x "$ADB" ] && "$ADB" devices | awk 'NR>1 && $2=="device" {found=1} END{exit !found}'; then
    echo "==> adb install -r"
    "$ADB" install -r "$OUT"
  else
    echo "==> 没有检测到已授权 adb 设备，跳过安装"
  fi
fi
