#!/bin/bash
# 昭言的猫猫兵团 · macOS 一键启动脚本（湖畔副屏 + 笔记本顶部菜单栏小猫）
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

PORT=8765
URL="http://127.0.0.1:${PORT}"

# 自动查找可用的 python3（兼容 Apple 自带 / Homebrew / pyenv / conda）
PY_BIN=""
for cand in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
  if [ -n "$cand" ] && [ -x "$cand" ] && "$cand" -c "import sys; assert sys.version_info >= (3, 8)" >/dev/null 2>&1; then
    PY_BIN="$cand"
    break
  fi
done

if [ -z "$PY_BIN" ]; then
  echo "❌ 未检测到可用的 Python 3（macOS 首次使用可能需要点弹窗安装命令行工具，或安装 Homebrew Python）。"
  read -r -p "按回车键退出..."
  exit 1
fi

SERVER_PID=""
MENUBAR_PID=""
cleanup() {
  if [ -n "$MENUBAR_PID" ]; then kill "$MENUBAR_PID" 2>/dev/null || true; fi
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
}
trap cleanup EXIT

# 1. 启动本地状态中枢（若端口已有旧进程在跑则直接复用）
READY=0
if lsof -iTCP:${PORT} -sTCP:LISTEN >/dev/null 2>&1; then
  echo "🐾 检测到「昭言的猫猫兵团」服务已在运行 (${URL})"
  READY=1
else
  echo "🐾 正在启动「昭言的猫猫兵团」本地状态中枢 (${URL}) [使用: $PY_BIN]..."
  "$PY_BIN" "$DIR/server.py" --port ${PORT} &
  SERVER_PID=$!

  for i in {1..30}; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "❌ 服务启动异常退出，请把上面终端报错截图发给助手~"
      read -r -p "按回车键退出..."
      exit 1
    fi
    if curl -s "${URL}/api/health" >/dev/null 2>&1; then
      READY=1
      break
    fi
    sleep 0.2
  done
fi

if [ "$READY" -ne 1 ]; then
  echo "❌ 服务在 6 秒内未响应，请检查终端日志或端口 ${PORT} 是否被占用。"
  read -r -p "按回车键退出..."
  exit 1
fi

# 2. 启动笔记本顶部菜单栏动画小猫（干活奔跑 / 决策举手 / 空闲睡觉）
mkdir -p "$DIR/data"
MENUBAR_SRC="$DIR/menubar/menubar_cat.swift"
MENUBAR_BIN="$DIR/data/CatMenuBar"
MENUBAR_ICONS="$DIR/menubar/icons"

if [ -f "$MENUBAR_SRC" ] && command -v swiftc >/dev/null 2>&1; then
  # 仅在首次运行或源码更新后编译（约 1~2 秒），后续秒开！
  if [ ! -x "$MENUBAR_BIN" ] || [ "$MENUBAR_SRC" -nt "$MENUBAR_BIN" ]; then
    echo "🐱 正在编译顶部菜单栏小猫（仅首次需要 1~2 秒）..."
    swiftc -O "$MENUBAR_SRC" -o "$MENUBAR_BIN" 2>/dev/null || echo "⚠️  菜单栏小猫编译跳过，不影响副屏正常使用"
  fi
  if [ -x "$MENUBAR_BIN" ]; then
    pkill -f "$MENUBAR_BIN" 2>/dev/null || true
    "$MENUBAR_BIN" "$URL" "$MENUBAR_ICONS" &
    MENUBAR_PID=$!
    echo "🐱 顶部菜单栏小猫已上岗！（干活奔跑 🏃 / 决策举手 🙋 / 空闲睡觉 💤）"
  fi
else
  echo "ℹ️  未检测到 swiftc，已跳过顶部菜单栏小猫（不影响副屏使用）"
fi

# 3. 优先用 Chrome / Edge 无边框 App 模式打开副屏窗口
if [ -d "/Applications/Google Chrome.app" ]; then
  open -na "Google Chrome" --args --app="${URL}" --window-size=1440,810
elif [ -d "/Applications/Microsoft Edge.app" ]; then
  open -na "Microsoft Edge" --args --app="${URL}" --window-size=1440,810
else
  open "${URL}"
fi

echo ""
echo "✅ 湖畔副屏 + 顶部菜单栏小猫已全部就绪！"
echo "   • 即使副屏被其他窗口遮住，抬头看笔记本顶部状态栏就能看到小猫实时动作"
echo "   • 点一下顶部小猫可以直接看待选缺口、一键复制选项、唤醒副屏或检查线上更新"
echo "📌 保持此终端窗口开着即可（按 Ctrl+C 或在顶部小猫菜单点「退出猫猫兵团」即可安全退出）。"
wait
