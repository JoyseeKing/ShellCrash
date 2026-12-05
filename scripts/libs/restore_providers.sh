#!/bin/sh
# Copyright (C) Juewuy
# 定向改造：订阅缓存持久化
#
# 问题：proxy-provider 的 path 是 ./providers/xxx.yaml，相对 $TMPDIR（tmpfs）。
#       设备重启后 /tmp 清空，必须重新向机场拉订阅；若此时机场不可达
#       （WAF 拦截 / 订阅过期 / 需要直连而代理尚未就绪的自举死锁），
#       provider 就是空的，所有策略组退化成 COMPATIBLE 占位， foreign 流量全 502。
# 方案：把订阅缓存额外存一份到 $CRASHDIR/providers（flash，跨重启保留）。
#       启动前若 tmp 里没有就还原；运行中若 tmp 里的更新了再回写。
# 开关：provider_cache=OFF 关闭。

# 启动前还原：只在 tmp 侧缺失/为空时补，不覆盖更新的活动缓存
restore_provider_cache() {
	[ "${provider_cache:-ON}" = "OFF" ] && return 0
	_src="$CRASHDIR/providers"
	_dst="$TMPDIR/providers"
	[ -d "$_src" ] || return 0
	mkdir -p "$_dst" 2>/dev/null
	for f in "$_src"/*.yaml; do
		[ -s "$f" ] || continue
		_n=${f##*/}
		[ -s "$_dst/$_n" ] && continue
		cp "$f" "$_dst/$_n" 2>/dev/null && logger "已还原订阅缓存 $_n（机场暂不可达时的兜底）" 32
	done
	return 0
}

# 运行中回写：内容不同才写，避免每分钟刷 flash
save_provider_cache() {
	[ "${provider_cache:-ON}" = "OFF" ] && return 0
	_src="$TMPDIR/providers"
	_dst="$CRASHDIR/providers"
	[ -d "$_src" ] || return 0
	mkdir -p "$_dst" 2>/dev/null
	for f in "$_src"/*.yaml; do
		[ -s "$f" ] || continue
		_n=${f##*/}
		if [ ! -s "$_dst/$_n" ] || ! cmp -s "$f" "$_dst/$_n"; then
			cp "$f" "$_dst/$_n" 2>/dev/null
		fi
	done
	return 0
}
