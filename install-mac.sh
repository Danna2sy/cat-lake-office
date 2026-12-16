#!/bin/bash
# 昭言的猫猫兵团 · macOS 一键线上安装脚本（发给朋友只需跑这一次，以后在界面里一键热更新！）
set -e

REPO="Danna2sy/cat-lake-office"
BRANCH="main"
TARGET_DIR="${CAT_LAKE_DIR:-$HOME/Desktop/cat-lake-office}"
ZIP_URL="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.zip"

echo "🐾 正在安装「昭言的猫猫兵团」到：${TARGET_DIR}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "⬇️  正在从 GitHub 下载最新版..."
curl -fsSL "$ZIP_URL" -o "$TMP_DIR/repo.zip"
unzip -q "$TMP_DIR/repo.zip" -d "$TMP_DIR"

SRC_DIR="$(find "$TMP_DIR" -maxdepth 1 -type d -name 'cat-lake-office-*' | head -n 1)"
if [ -z "$SRC_DIR" ] || [ ! -f "$SRC_DIR/server.py" ]; then
  echo "❌ 下载内容不完整，请检查网络后重试。"
  exit 1
fi

mkdir -p "$TARGET_DIR"
# Preserve user's data/ directory if re-running installer
rsync -a --exclude='data/' "$SRC_DIR/" "$TARGET_DIR/"
chmod +x "$TARGET_DIR/server.py" "$TARGET_DIR/mcp_bridge.py" "$TARGET_DIR/start-mac.command" "$TARGET_DIR/install-mac.sh" 2>/dev/null || true
xattr -dr com.apple.quarantine "$TARGET_DIR" 2>/dev/null || true

echo ""
echo "✅ 安装完成！目录：${TARGET_DIR}"
echo "🚀 正在为你启动湖畔副屏 + 顶部菜单栏小猫..."
exec "$TARGET_DIR/start-mac.command"
