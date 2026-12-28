#!/bin/sh
# 打过渡包和新包，核对身份后放进 dist/。只在本地构建，不发布。
# 用法：sh tools/build_handoff_pair.sh <过渡包编号> <过渡包文件> <新版版本名> <新版编号> <新版文件>
#   编号是 pubspec 里 + 后面的数字，arm64 安装包的实际 versionCode 是 4000 加它。
set -eu
old_build=${1:?过渡包编号}; bridge=../dist/${2:?过渡包文件名}
version=${3:?新版版本名}; build=${4:?新版编号}; target=../dist/${5:?新版文件名}
cd "$(dirname "$0")/../app"
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
bt=${ANDROID_BUILD_TOOLS:-$(ls -d "$sdk"/build-tools/* | sort -V | tail -1)}
test -s "${ORANGOOO_SIGNING_STORE:-}" && test -s "${ORANGOOO_SIGNING_PASSWORD_FILE:-}" || {
  echo "需要新版正式签名配置" >&2
  exit 1
}
for out in "$bridge" "$target"; do
  test ! -e "$out" || { echo "$out 已存在，先递增版本号和文件名" >&2; exit 1; }
done
# 和正式发版一样带上内置服务地址。缺了它，过渡包会让旧用户丢掉免费试用和发现服务。
test -s dart_defines.local.json || { echo "缺少 app/dart_defines.local.json" >&2; exit 1; }
mkdir -p ../dist
apk=build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
make() {
  name=$1 code=$2; shift 2
  flutter build apk --no-pub --release --split-per-abi --target-platform android-arm64 --build-name "$name" --build-number "$((2000 + code))" \
    --dart-define-from-file=dart_defines.local.json "$@"
}
# 只报缺了哪一项，不打印内容。
check_defines() {
  python3 - "$apk" "$1" <<'PY'
import json, sys, zipfile
code = zipfile.ZipFile(sys.argv[1]).read('lib/arm64-v8a/libapp.so')
missing = [k for k, v in json.load(open('dart_defines.local.json')).items() if str(v).encode() not in code]
if sys.argv[2].encode() not in code:
    missing.append('APP_FEED_URL')
sys.exit(f'安装包缺少内置配置：{missing}' if missing else 0)
PY
}
# 过渡包继续读旧更新文件，不会把新包当成自己的更新装上而跳过交接。
ORANGOOO_LEGACY_BRIDGE=1 make 0.6.9 "$old_build" --dart-define=APP_FEED_URL=https://orangooo.rexding.cn/app.json
badging=$("$bt/aapt" dump badging "$apk")
case "$badging" in
  "package: name='cn.rexding.tuantuan' versionCode='$((4000 + old_build))' versionName='0.6.9' "*) ;;
  *) echo '过渡包身份不符' >&2; exit 1 ;;
esac
cert=$("$bt/apksigner" verify --print-certs "$apk" | sed -n 's/^Signer #[0-9]* certificate SHA-256 digest: //p')
test "$cert" = 2f1523d3b4ad5388420f51f8f23f12e1015fa2297f06a47d4facf3c429317c50 || {
  echo '过渡包与旧版证书不匹配，不能覆盖安装' >&2
  exit 1
}
"$bt/aapt" dump xmltree "$apk" AndroidManifest.xml | grep -q 'cn.rexding.tuantuan.handoff'
check_defines https://orangooo.rexding.cn/app.json
cp "$apk" "$bridge"
ORANGOOO_LEGACY_BRIDGE=0 make "$version" "$build"
sh ../tools/verify_release_apk.sh "$apk" "$version" "$((4000 + build))"
"$bt/aapt" dump xmltree "$apk" AndroidManifest.xml | grep -q 'cn.rexding.orangooo.HANDOFF_VERSION'
check_defines https://orangooo.rexding.cn/orangooo.json
cp "$apk" "$target"
