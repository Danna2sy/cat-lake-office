#!/bin/bash
# 昭言的猫猫兵团 · macOS 一键安装正式 .app（装进「应用程序」，自动清除首次拦截，无黑框终端！）
set -e

REPO="Dannaisme2/cat-lake-office"
APP_NAME="昭言的猫猫兵团.app"
APP_DEST="/Applications/${APP_NAME}"
DMG_URL="https://github.com/${REPO}/releases/latest/download/CatLakeOffice-macOS.dmg"

echo "🐾 正在安装「昭言的猫猫兵团」macOS 原生桌面版..."

TMP_DIR="$(mktemp -d)"
MOUNT_DIR=""
cleanup() {
  if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "⬇️  正在从 GitHub Releases 下载最新安装包 (CatLakeOffice-macOS.dmg)..."
if curl -fsSL "$DMG_URL" -o "$TMP_DIR/CatLakeOffice.dmg"; then
  MOUNT_DIR="$TMP_DIR/mnt"
  mkdir -p "$MOUNT_DIR"
  hdiutil attach "$TMP_DIR/CatLakeOffice.dmg" -mountpoint "$MOUNT_DIR" -nobrowse -quiet

  # 如果旧版正在运行先退出
  pkill -x "CatLakeOffice" 2>/dev/null || true
  sleep 0.4

  echo "📦 正在安装到 /Applications/${APP_NAME} ..."
  rm -rf "$APP_DEST" 2>/dev/null || true
  if cp -R "$MOUNT_DIR/${APP_NAME}" "$APP_DEST" 2>/dev/null; then
    FINAL_APP="$APP_DEST"
  else
    mkdir -p "$HOME/Applications"
    FINAL_APP="$HOME/Applications/${APP_NAME}"
    rm -rf "$FINAL_APP" 2>/dev/null || true
    cp -R "$MOUNT_DIR/${APP_NAME}" "$FINAL_APP"
  fi
else
  echo "ℹ️  暂未获取到预编译 DMG，改为从源码现场编译（约 3 秒）..."
  curl -fsSL "https://github.com/${REPO}/archive/refs/heads/main.zip" -o "$TMP_DIR/repo.zip"
  unzip -q "$TMP_DIR/repo.zip" -d "$TMP_DIR"
  SRC_DIR="$(find "$TMP_DIR" -maxdepth 1 -type d -name 'cat-lake-office-*' | head -n 1)"
  bash "$SRC_DIR/macos-app/build-app.sh"
  mkdir -p "$HOME/Applications"
  FINAL_APP="$HOME/Applications/${APP_NAME}"
  rm -rf "$FINAL_APP" 2>/dev/null || true
  cp -R "$SRC_DIR/dist/${APP_NAME}" "$FINAL_APP"
fi

# 清除免费未签名版本的首次拦截标记
xattr -dr com.apple.quarantine "$FINAL_APP" 2>/dev/null || true

echo ""
echo "✅ 安装完成！已放入：${FINAL_APP}"
echo "🚀 以后可随时在「应用程序 / 启动台 / Spotlight」搜「昭言的猫猫兵团」打开，全程无黑框终端！"
open "$FINAL_APP"
