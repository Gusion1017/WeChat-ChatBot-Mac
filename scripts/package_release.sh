#!/usr/bin/env bash
#
# 构建并打包可直接上传 GitHub Releases 的 App 压缩包。
#
# 用法：
#   bash scripts/package_release.sh                # 构建 → 校验签名/资源 → 打包 → 计算 SHA256
#   bash scripts/package_release.sh --skip-build   # 复用 dist/ 中已有 App
#
# 产物：
#   dist/WeChat-AI-<version>.zip
#   dist/WeChat-AI-<version>.zip.sha256
#
# 前置：
#   bash scripts/fetch_gadget.sh
#   bash scripts/build_bridge.sh
#
# 签名：
#   公开 Release 默认 ad-hoc，避免把本机个人证书（姓名 / Team ID）打进公开包；
#   确需稳定签名时显式设置 RELEASE_CODESIGN_IDENTITY（推荐中性发布证书）。
#   ad-hoc 的 TCC 代码要求是 cdhash，每次发布都会变，用户更新后需重新授权；
#   本机自建可用 scripts/configure_codesign_identity.sh 固定身份。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="WeChat AI"
BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
SKIP_BUILD=0

say() { printf '%s\n' "$*"; }
fail() { printf '❌ %b\n' "$*" >&2; exit 1; }

for arg in "$@"; do
  case "${arg}" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help)
      sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) fail "未知参数：${arg}（可用：--skip-build / --help）" ;;
  esac
done

[[ -f "$ROOT_DIR/hook/gadget/FridaGadget.dylib" ]] \
  || fail "缺少 hook/gadget/FridaGadget.dylib；先运行 bash scripts/fetch_gadget.sh"
[[ -x "$ROOT_DIR/bridge/onebot" ]] \
  || fail "缺少 bridge/onebot；先运行 bash scripts/build_bridge.sh"
[[ -f "$ROOT_DIR/hook/script.js" ]] || fail "缺少 hook/script.js"
# 默认目标微信版本必须带版本表：缺失时 App 能启动，但会对 4.2.1.12 显示
# 「Hook 版本文件未就绪」，发布包等于不可用。发布前显式拦截。
[[ -f "$ROOT_DIR/hook/versions/4_2_1_12_mac.json" ]] \
  || fail "缺少默认微信 4.2.1.12 的 Hook 版本 JSON：hook/versions/4_2_1_12_mac.json（发布包必须包含该文件）"

if (( SKIP_BUILD == 0 )); then
  # 公开 Release 不读取 .codesign-identity：该文件通常是个人 Apple Development 证书，
  # 签名会公开证书中的姓名 / Team ID。需要稳定签名时必须显式指定中性发布证书。
  CODESIGN_IDENTITY="${RELEASE_CODESIGN_IDENTITY:--}" \
    bash "$ROOT_DIR/scripts/build_app.sh"
elif [ -f "$ROOT_DIR/.codesign-identity" ]; then
  say "WARNING: --skip-build 会沿用 dist 里已有的签名；发布前请确认它不含个人证书信息。"
fi

[[ -d "$BUNDLE" ]] || fail "未找到 ${BUNDLE}；先运行 bash scripts/build_app.sh"

for required in \
  "Contents/MacOS/WeChatAI" \
  "Contents/Resources/bridge/onebot" \
  "Contents/Resources/bridge/script.js" \
  "Contents/Resources/hook/gadget/FridaGadget.dylib" \
  "Contents/Resources/hook/versions/4_2_1_12_mac.json" \
  "Contents/Resources/LICENSE" \
  "Contents/Resources/ThirdPartyNotices.txt" \
  "Contents/Resources/LICENSES/Apache-2.0.txt" \
  "Contents/Resources/LICENSES/SILK-SDK.txt" \
  "Contents/Resources/LICENSES/wxWindows-Library-Licence-3.1.txt" \
  "Contents/Resources/bridge/NOTICE"
do
  [[ -e "$BUNDLE/$required" ]] || fail "App 包缺少 ${required}"
done

/usr/bin/codesign --verify --strict "$BUNDLE" || fail "签名校验失败：${BUNDLE}"

IS_ADHOC=0
if /usr/bin/codesign -dvv "$BUNDLE" 2>&1 | /usr/bin/grep -q 'Signature=adhoc'; then
  IS_ADHOC=1
fi
SIGNATURE_SUMMARY="$(/usr/bin/codesign -dvv "$BUNDLE" 2>&1 \
  | /usr/bin/grep -E '^(Authority|TeamIdentifier)=' \
  | /usr/bin/head -3 \
  | /usr/bin/tr '\n' ' ')"
if (( IS_ADHOC == 1 )); then
  say "签名：ad-hoc（隐私优先，不包含个人证书）"
  say "   macOS 以代码签名要求识别 App；ad-hoc 的要求是 cdhash，发布/更新后会变，"
  say "   用户可能需要在「完全磁盘访问权限」中移除再重新添加。"
else
  say "签名：${SIGNATURE_SUMMARY:-未知}"
  if printf '%s' "$SIGNATURE_SUMMARY" | /usr/bin/grep -q 'Apple Development:'; then
    say "⚠️  当前是个人 Apple Development 证书，公开包会暴露证书姓名；公开 Release 请改用中性发布证书或 ad-hoc。"
  fi
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
  "$ROOT_DIR/app/Packaging/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \
  "$ROOT_DIR/app/Packaging/Info.plist")"
ZIP="$ROOT_DIR/dist/WeChat-AI-${VERSION}.zip"

rm -f "$ZIP" "$ZIP.sha256"
say "打包 ${APP_NAME}.app（version ${VERSION}, build ${BUILD}）…"
/usr/bin/ditto -c -k --norsrc --keepParent "$BUNDLE" "$ZIP"
( cd "$ROOT_DIR/dist" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )

say ""
say "✅ 已生成："
say "  ${ZIP}  ($(du -h "$ZIP" | awk '{print $1}'))"
say "  ${ZIP}.sha256"
say ""
say "SHA256："
cat "$ZIP.sha256"
if (( IS_ADHOC == 1 )); then
  say ""
  say "⚠️  发布包使用 ad-hoc 签名：每次发布/更新都会改变代码签名要求，用户更新后需要重新授权"
  say "   完全磁盘访问 / App 数据。配置 scripts/configure_codesign_identity.sh 或设置"
  say "   RELEASE_CODESIGN_IDENTITY 后重新打包，可让后续更新保留授权。"
  say "   dist 里的 App 已被替换；本机继续使用前请重新运行 bash scripts/build_app.sh"
  say "   （会沿用 .codesign-identity），再 bash scripts/install_app.sh。"
fi
say ""
say "下一步：把 zip 与 .sha256 上传到 GitHub Releases，并在说明中写清"
say "  - 支持 Apple Silicon / macOS 26+ / 微信 4.2.1.12、4.2.1.9、4.2.1.5、4.2.1.3、4.2.0.17、4.2.0.12、4.2.0.9 或 4.2.0.5"
say "  - 安装 Hook 需要 Xcode Command Line Tools（首启向导可检测与引导安装）"
say "  - 签名身份见上方输出：稳定签名可让应用内更新保留「完全磁盘访问」授权；未公证，macOS 15+ 已取消右键打开，"
say "    首次需在「系统设置 → 隐私与安全性 → 仍要打开」，或执行 xattr -dr com.apple.quarantine /Applications/WeChat\\ AI.app"
say "  - 安装 Hook 会修改微信，存在账号风控与签名失效风险"
say "  - 按 GPL-3.0 提供对应源码（仓库地址）"
