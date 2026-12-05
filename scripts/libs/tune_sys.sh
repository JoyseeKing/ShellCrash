#!/bin/sh
# Copyright (C) Juewuy
# 定向改造补丁：网络栈/CPU 自适应调优（RPS/RFS + 轻量TCP参数）
# 说明：全部操作幂等，不支持的内核/接口自动跳过；由 afstart.sh 在服务启动后调用

tune_sys_cpu() {
	#总开关，默认开启；配置文件写入 cpu_tune=OFF 可关闭
	[ "${cpu_tune:-ON}" = "OFF" ] && return 0
	[ "$(id -u 2>/dev/null)" = "0" ] || return 0
	[ "${1}" = "quiet" ] || logger "正在执行CPU/网络栈调优(RPS/RFS)……"

	cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
	[ -z "$cores" ] && cores=1
	[ "$cores" -lt 1 ] && cores=1
	#十六进制掩码：2核=3，4核=f
	mask=$(printf '%x' $(( (1 << cores) - 1 )) 2>/dev/null) || mask=f
	flow=$(( cores * 1024 ))
	[ "$flow" -lt 1024 ] && flow=1024

	#RFS 全局流表
	echo "$flow" >/proc/sys/net/core/rps_sock_flow_entries 2>/dev/null

	#逐个物理网卡队列下发RPS（跳过lo/tun/veth/docker/ifb/桥）
	for q in /sys/class/net/*/queues/rx-*/rps_cpus; do
		[ -w "$q" ] || continue
		dev=$(echo "$q" | sed 's|/sys/class/net/||; s|/queues/.*||')
		case "$dev" in
			lo|tun*|utun*|veth*|docker*|ifb*|br-*|zt*|tailscale*|wg*) continue ;;
		esac
		echo "$mask" >"$q" 2>/dev/null
		echo 2048 >"$(dirname "$q")/rps_flow_cnt" 2>/dev/null
	done

	#轻量TCP/队列参数（只调对代理转发有利且安全的项）
	echo 1024 >/proc/sys/net/core/netdev_max_backlog 2>/dev/null
	echo 3 >/proc/sys/net/ipv4/tcp_fastopen 2>/dev/null
	echo 0 >/proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null

	#XPS：把每个发送队列绑定到一个核，发送完成处理留在本核，减少跨核cacheline弹跳与队列锁竞争
	#实测(2核A53/100Mbps代理)：4连接吞吐 103Mbps -> 118~123Mbps，且各连接速率更均衡
	if [ "${xps_tune:-ON}" != "OFF" ]; then
		_i=0
		for q in /sys/class/net/*/queues/tx-*/xps_cpus; do
			[ -w "$q" ] || continue
			dev=$(echo "$q" | sed 's|/sys/class/net/||; s|/queues/.*||')
			case "$dev" in
				lo|tun*|utun*|veth*|docker*|ifb*|zt*|tailscale*|wg*) continue ;;
			esac
			#单队列设备(含桥)用全核掩码；多队列设备按队列序号轮流绑核
			_nq=$(ls -d /sys/class/net/"$dev"/queues/tx-* 2>/dev/null | wc -l)
			if [ "$_nq" -le 1 ]; then
				echo "$mask" >"$q" 2>/dev/null
			else
				_bit=$(( _i % cores ))
				printf '%x' $(( 1 << _bit )) >"$q" 2>/dev/null
			fi
			_i=$(( _i + 1 ))
		done
	fi

	#连接承载能力：代理会并发accept大量连接，128的accept队列在连接风暴下会丢SYN导致重传
	echo 1024 >/proc/sys/net/core/somaxconn 2>/dev/null
	#解除显式socket缓冲区上限(自动调优本就允许3MB)，高RTT链路上单连接才能吃满带宽
	echo 4194304 >/proc/sys/net/core/rmem_max 2>/dev/null
	echo 4194304 >/proc/sys/net/core/wmem_max 2>/dev/null
	echo "4096 131072 4194304" >/proc/sys/net/ipv4/tcp_rmem 2>/dev/null
	echo "4096 65536 4194304" >/proc/sys/net/ipv4/tcp_wmem 2>/dev/null
	#出站连接churn：复用TIME_WAIT、缩短FIN等待、放大TW桶(原2048在连接风暴下会溢出)
	echo 1 >/proc/sys/net/ipv4/tcp_tw_reuse 2>/dev/null
	echo 15 >/proc/sys/net/ipv4/tcp_fin_timeout 2>/dev/null
	echo 32768 >/proc/sys/net/ipv4/tcp_max_tw_buckets 2>/dev/null

	#OOM保护：内存紧张时优先牺牲其它进程，避免内核被kill导致断网
	if [ "${oom_protect:-ON}" != "OFF" ]; then
		n=0
		while [ "$n" -lt 20 ]; do
			_pid=$(pidof CrashCore 2>/dev/null | awk '{print $1}')
			if [ -n "$_pid" ]; then
				echo -800 >/proc/"$_pid"/oom_score_adj 2>/dev/null && [ "${1}" = "quiet" ] || logger "已为内核进程($_pid)设置OOM保护" 33
				break
			fi
			n=$((n + 1))
			sleep 1
		done
	fi

	[ "${1}" = "quiet" ] || logger "CPU/网络栈调优完成：核心数=$cores RPS掩码=$mask" 33
	return 0
}