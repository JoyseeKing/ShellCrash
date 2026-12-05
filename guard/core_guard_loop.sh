#!/bin/sh
# CrashCore 存活守护循环：每 60 秒调用一次 core_guard.sh
# 由 afstart.sh 以 nohup setsid 方式拉起，脱离 SSH 会话，重启后自动恢复
CRASHDIR=$(cd "$(dirname "$0")"/.. && pwd)
TMPDIR=/tmp/ShellCrash
PF="$TMPDIR/.guard_loop.pid"

# 防止重复实例
if [ -f "$PF" ]; then
	old=$(cat "$PF" 2>/dev/null)
	case "$old" in ''|*[!0-9]*) old= ;; esac
	if [ -n "$old" ] && [ -d "/proc/$old" ]; then
		exit 0
	fi
fi
echo $$ >"$PF"

while :; do
	/bin/sh "$CRASHDIR/guard/core_guard.sh" >/dev/null 2>&1
	# 顺带把活动订阅缓存回写到 flash，供下次重启兜底（内容不同才写）
	if [ -f "$CRASHDIR/libs/restore_providers.sh" ]; then
		. "$CRASHDIR/libs/restore_providers.sh"
		save_provider_cache >/dev/null 2>&1
	fi
	sleep 60
done