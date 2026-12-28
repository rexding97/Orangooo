#!/bin/sh
# 官方 arm64 安装包。用法：sh tools/verify_release_apk.sh FILE VERSION VERSION_CODE
set -eu
apk=${1:?APK required}
version=${2:?version required}
code=${3:?version code required}
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
bt=${ANDROID_BUILD_TOOLS:-$(ls -d "$sdk"/build-tools/* | sort -V | tail -1)}
expected=69a11f1c32f3cc74e58c59ac1b9d6828cffdf717a217859eb258acd7c41c3b7c
certs=$("$bt/apksigner" verify --print-certs "$apk")
actual=$(printf '%s\n' "$certs" | sed -n 's/^Signer #[0-9]* certificate SHA-256 digest: //p')
[ "$actual" = "$expected" ] || { echo '签名不符合橙团正式证书' >&2; exit 1; }
badging=$("$bt/aapt" dump badging "$apk")
case "$badging" in
  "package: name='cn.rexding.orangooo' versionCode='$code' versionName='$version' "*) ;;
  *) echo '包名或版本不符合预期' >&2; exit 1 ;;
esac
if printf '%s\n' "$badging" | grep -q '^application-debuggable'; then
  echo '正式包不允许开启调试' >&2; exit 1
fi
printf 'cn.rexding.orangooo v%s (%s) certificate SHA-256 %s\n' "$version" "$code" "$actual"
