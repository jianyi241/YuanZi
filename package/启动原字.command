#!/bin/bash
set -eu
app="/Library/Input Methods/Squirrel.app"
exe="$app/Contents/MacOS/Squirrel"
running() {
    /bin/ps -U "$(/usr/bin/id -un)" -o comm= | /usr/bin/grep -Fx "$exe" >/dev/null
}
if [[ ! -x "$exe" ]]; then
    echo "没有找到已安装的原字。"
    exit 1
fi
if ! running; then
    echo "正在启动已安装的原字…"
    /usr/bin/open -g "$app" || { echo "macOS 未能打开原字，请保留上面的错误信息。"; exit 1; }
fi
for i in {1..10}; do
    if running; then
        /bin/sleep 2
        if running; then
            echo "原字进程已运行。请在普通文本框中切到原字，输入 nihao 检查候选栏。"
            exit 0
        fi
    fi
    /bin/sleep 1
done
echo "未检测到持续运行的原字进程，请保留这个窗口。"
exit 1
