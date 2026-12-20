#!/usr/bin/env bash
set -euo pipefail

# TALOS Orbit 一键 Release 打包 + 可选 Apple 公证 + 自动回填 Homebrew Cask SHA256
# 用法：
#   ./scripts/release-cask.sh [输出目录，默认每次新建 mktemp -d 临时目录]
# 可选环境变量：
#   APPLE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
#   APPLE_NOTARY_PROFILE="talos-notary"   # xcrun notarytool store-credentials 预置 profile

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 未显式传参时每次新建独立目录，避免第二次运行撞上已存在的 .app。
if [[ $# -ge 1 && -n "$1" ]]; then
    DIST_DIR="$1"
else
    DIST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/talos-orbit-release.XXXXXX")"
fi
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${ROOT_DIR}/app/Info.plist")"
# 发布版本必须与 Rust 引擎 workspace 版本一致，不一致直接失败。
ENGINE_VERSION="$(awk '
    /^\[/ { in_pkg = ($0 == "[workspace.package]") }
    in_pkg && /^version[[:space:]]*=/ { gsub(/.*=[[:space:]]*"|".*/, ""); print; exit }
' "${ROOT_DIR}/engine/Cargo.toml")"
if [[ -z "${ENGINE_VERSION}" || "${ENGINE_VERSION}" != "${VERSION}" ]]; then
    echo "ERROR: 版本不一致：app/Info.plist=${VERSION}，engine/Cargo.toml=${ENGINE_VERSION:-<未找到>}" >&2
    exit 1
fi
APP_BUNDLE="${DIST_DIR}/TALOS Orbit.app"
ARCH="$(uname -m)"
ZIP_NAME="TALOS-Orbit-${VERSION}-${ARCH}.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"
SHA_PATH="${ZIP_PATH}.sha256"
CASK_FILE="${ROOT_DIR}/Casks/talos-orbit.rb"

mkdir -p "${DIST_DIR}"

echo "==> 1. 构建 TALOS Orbit v${VERSION}"
"${ROOT_DIR}/scripts/build-app.sh" "${DIST_DIR}"

echo "==> 2. 打包 Release Zip -> ${ZIP_PATH}"
rm -f "${ZIP_PATH}"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

if [[ -n "${APPLE_SIGN_IDENTITY:-}" && -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
    echo "==> 3. 提交 Apple 公证 (${APPLE_NOTARY_PROFILE})"
    xcrun notarytool submit "${ZIP_PATH}" --keychain-profile "${APPLE_NOTARY_PROFILE}" --wait
    xcrun stapler staple "${APP_BUNDLE}"
    rm -f "${ZIP_PATH}"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"
else
    echo "==> 3. 跳过 Apple 公证（设置 APPLE_SIGN_IDENTITY 与 APPLE_NOTARY_PROFILE 后自动启用）"
fi

SHA256="$(shasum -a 256 "${ZIP_PATH}" | awk '{print $1}')"
echo "==> 4. 计算 SHA256: ${SHA256}"
# 生成与 `shasum -a 256 -c` 兼容的校验文件（仅含文件名，便于下载后同目录核验）。
printf '%s  %s\n' "${SHA256}" "${ZIP_NAME}" > "${SHA_PATH}"
(cd "${DIST_DIR}" && shasum -a 256 -c "${ZIP_NAME}.sha256" >/dev/null)

if [[ -f "${CASK_FILE}" ]]; then
    /usr/bin/python3 - "${CASK_FILE}" "${VERSION}" "${SHA256}" <<'PY'
import re, sys, pathlib
p = pathlib.Path(sys.argv[1])
ver, sha = sys.argv[2], sys.argv[3]
text = p.read_text(encoding="utf-8")
text = re.sub(r'version "[^"]+"', f'version "{ver}"', text, count=1)
text = re.sub(r'sha256 [^\n]+', f'sha256 "{sha}"', text, count=1)
p.write_text(text, encoding="utf-8")
PY
    echo "==> 5. 已同步更新 Cask 配方：${CASK_FILE}"
fi

echo ""
echo "发布产物就绪："
echo "  版本   : v${VERSION}"
echo "  压缩包 : ${ZIP_PATH}"
echo "  SHA256 : ${SHA256}"
echo "  校验文件: ${SHA_PATH}"
echo "  Cask   : ${CASK_FILE}"
echo ""
echo "上传 ${ZIP_NAME} 与 ${ZIP_NAME}.sha256 到 GitHub Release (tag: v${VERSION}) 并推送 Casks/talos-orbit.rb 后，用户即可一行安装："
echo "  brew tap Hanhan758/talos-orbit https://github.com/Hanhan758/talos-orbit"
echo "  brew install --cask talos-orbit"
