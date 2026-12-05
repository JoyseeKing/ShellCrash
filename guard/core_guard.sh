#!/bin/sh
# CrashCore 存活守护（轻量：每分钟检查一次，不写大文件）
#
# 触发条件：内核进程缺失，且满足任一“本应运行”的证据：
#   1) /tmp/ShellCrash/shellcrash.pid 残留（进程异常退出）
#   2) /userdisk/ShellCrash/.start_error 存在（上次启动失败，需继续重试）
#   3) iptables nat/mangle 中 shellcrash 劫持链仍在（崩溃后规则未回收）
# 用户主动 stop 会清掉 pid 与防火墙链，因此不会误拉起。
#
# 两条让路规则（关键，缺一就会互相破坏）：
#   A. 手动/菜单操作进行中一律让路。并发跑 start.sh 会触发 core_check 里的
#      `start.sh stop`、core_webget 失败分支的 `rm -f Coretmp.tar.gz`、
#      core_unzip 的 `rm -rf CrashCore`，把对方正在下载/解压的文件删掉，
#      表现为“进度 100% 却 tar: can't open Coretmp.tar.gz / 核心下载失败”。
#   B. 与内置 start_legacy_wd.sh 共用同一把锁目录 start_shellcrash.lock，
#      避免两个 start.sh 触发“禁止多实例”逻辑互相 stop。
CRASHDIR=$(cd "$(dirname "$0")"/.. && pwd)
TMPDIR=/tmp/ShellCrash
LOG="$CRASHDIR/configs/core_guard.log"
OFF="$TMPDIR/.guard_off"
LOCK="$TMPDIR/start_shellcrash.lock"
STALE=150

[ -f "$OFF" ] && exit 0

# --- 让路规则 A：手动/菜单/自动任务正在操作服务 ---
# 只匹配“正在执行操作”的脚本，不匹配停在菜单提示符的交互进程，
# 这样用户开着菜单发呆时守护仍然有效。
if ps w 2>/dev/null | grep -qE "[s]tart\.sh|[b]fstart\.sh|[a]fstart\.sh|[c]heck_core|[c]ore_exchange|[t]ask\.sh"; then
	exit 0
fi
# 内核下载/解压中间态存在 → 有人正在装内核，让路
[ -f "$TMPDIR/Coretmp.tar.gz" ] && exit 0
[ -f "$TMPDIR/Coretmp.gz" ] && exit 0
[ -f "$TMPDIR/core_new" ] && exit 0
[ -d "$TMPDIR/core_tmp" ] && exit 0

now=$(date +%s)
pidof CrashCore >/dev/null 2>&1 && exit 0

# --- 让路规则 B：共享锁 ---
if [ -d "$LOCK" ]; then
	lts=$(cat "$LOCK/guard_ts" 2>/dev/null)
	case "$lts" in ''|*[!0-9]*) lts= ;; esac
	if [ -n "$lts" ]; then
		[ $((now - lts)) -le $STALE ] && exit 0
	else
		ps w 2>/dev/null | grep -q "[s]tart_legacy_wd.sh" && exit 0
	fi
	# 僵死锁（持有者已消失或超时）→ 回收
	rm -f "$LOCK/guard_ts" 2>/dev/null
	rmdir "$LOCK" 2>/dev/null
fi

should=0
[ -f "$TMPDIR/shellcrash.pid" ] && should=1
[ -f "$CRASHDIR/.start_error" ] && should=1
if [ "$should" = 0 ]; then
	iptables -t nat -S 2>/dev/null | grep -q shellcrash && should=1
fi
if [ "$should" = 0 ]; then
	iptables -t mangle -S 2>/dev/null | grep -q shellcrash && should=1
fi
[ "$should" = 0 ] && exit 0

mkdir "$LOCK" 2>/dev/null || exit 0
echo "$now" >"$LOCK/guard_ts"
trap 'rm -f "$LOCK/guard_ts" 2>/dev/null; rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

[ -f "$LOG" ] || : >"$LOG"
ts=$(date '+%F %T')
echo "$ts [guard] CrashCore 缺失，开始拉起" >>"$LOG"
sh "$CRASHDIR"/start.sh start >>"$LOG" 2>&1
sleep 10
if pidof CrashCore >/dev/null 2>&1; then
	echo "$ts [guard] 拉起成功 pid=$(pidof CrashCore)" >>"$LOG"
else
	echo "$ts [guard] 拉起失败，下一分钟重试" >>"$LOG"
fi

tail -n 200 "$LOG" >"$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
exit 0