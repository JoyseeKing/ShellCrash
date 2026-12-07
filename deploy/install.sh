#!/bin/sh
# ShellCrash 弱 CPU 路由器定向优化 —— 部署脚本（幂等，可重复执行）
#
# 用法（在路由器上执行）：
#   sh install.sh                      # 只装调优+守护，不动订阅
#   SUB_URL='https://...' sh install.sh # 同时替换订阅地址（三处同步）
#
# 安全约定：
#   - 本脚本与仓库内任何文件都不含订阅 token；订阅地址只通过环境变量传入。
#   - 所有被修改的文件先备份到 $CRASHDIR/backup-tune-<日期>/。
#   - 修改的是「配置生成链路的源头」，因此每日定时重启/更新订阅后依然生效。
#   - 重启服务前会暂停守护，避免并发 start.sh 互删文件。
set -u

CRASHDIR="${CRASHDIR:-/userdisk/ShellCrash}"
TMPDIR="${TMPDIR:-/tmp/ShellCrash}"
HERE=$(cd "$(dirname "$0")" && pwd)
BK="$CRASHDIR/backup-tune-$(date +%Y%m%d-%H%M%S)"

[ -d "$CRASHDIR" ] || { echo "找不到 ShellCrash 目录: $CRASHDIR"; exit 1; }
mkdir -p "$BK" || exit 1
echo "备份目录: $BK"

backup() { [ -f "$1" ] && cp -f "$1" "$BK/$(echo "$1" | sed "s|$CRASHDIR/||; s|/|_|g")"; }

CFG="$CRASHDIR/configs/ShellCrash.cfg"
YAMLS="$CRASHDIR/yamls/config.yaml"
USERY="$CRASHDIR/yamls/user.yaml"
FILT="$CRASHDIR/configs/fake_ip_filter.list"
PROV="$CRASHDIR/configs/providers.cfg"

# ---------- 1. 备份 ----------
# 注意设备上的实际布局是 $CRASHDIR/starts/ 与 $CRASHDIR/libs/，
# 不是源码树里的 scripts/starts/。此前这里写成 $CRASHDIR/scripts/... ，
# 会建出一棵没人 source 的死目录，补丁根本不生效。
for f in "$CFG" "$YAMLS" "$USERY" "$FILT" "$PROV" \
         "$CRASHDIR/starts/clash_modify.sh" \
         "$CRASHDIR/starts/afstart.sh" \
         "$CRASHDIR/libs/core_tools.sh" \
         "$CRASHDIR/start.sh"; do
	backup "$f"
done

# ---------- 2. 源码补丁 ----------
echo "== 安装源码补丁 =="
mkdir -p "$CRASHDIR/starts" "$CRASHDIR/libs"
for f in starts/tune_clash.sh starts/clash_modify.sh starts/afstart.sh \
         libs/tune_sys.sh libs/core_tools.sh; do
	if [ -f "$HERE/../scripts/$f" ]; then
		cp -f "$HERE/../scripts/$f" "$CRASHDIR/$f" && echo "  ok $f"
	fi
done

# ---------- 3. 守护 ----------
echo "== 安装 CrashCore 存活守护 =="
mkdir -p "$CRASHDIR/guard"
cp -f "$HERE/../guard/core_guard.sh" "$HERE/../guard/core_guard_loop.sh" "$CRASHDIR/guard/" 2>/dev/null
chmod +x "$CRASHDIR/guard/"*.sh 2>/dev/null
if [ -d /etc/init.d ]; then
	cp -f "$HERE/../guard/coreguard.init" /etc/init.d/coreguard
	chmod +x /etc/init.d/coreguard
	/etc/init.d/coreguard enable 2>/dev/null
	[ -e /etc/rc.d/S99coreguard ] || ln -sf ../init.d/coreguard /etc/rc.d/S99coreguard 2>/dev/null
	/etc/init.d/coreguard start 2>/dev/null
	echo "  ok procd 托管 (/etc/init.d/coreguard)"
fi
# cron 兜底（幂等）
CRONTAB=/etc/crontabs/root
if [ -f "$CRONTAB" ]; then
	backup "$CRONTAB"
	grep -q 'guard/core_guard.sh' "$CRONTAB" || \
		echo "* * * * * /bin/sh $CRASHDIR/guard/core_guard.sh #CrashCore存活守护" >>"$CRONTAB"
	/etc/init.d/cron restart 2>/dev/null
	echo "  ok cron 兜底"
fi

# ---------- 4. cfg 调优开关 ----------
echo "== 写入 cfg 调优开关 =="
setcfg() { # setcfg KEY VALUE
	if grep -q "^$1=" "$CFG" 2>/dev/null; then
		sed -i "s|^$1=.*|$1=$2|" "$CFG"
	else
		echo "$1=$2" >>"$CFG"
	fi
}
# DNS：mix 模式 = 外国域 fake-ip（不本地解析）+ 国内域明文 UDP（便宜）
setcfg dns_mod mix
setcfg dns_nameserver '223.5.5.5, 119.29.29.29'
setcfg dns_resolver '223.5.5.5, 119.29.29.29'
setcfg ipv6_dns OFF
# 补丁开关（默认即开启，显式写入便于查看/关闭）
setcfg hc_tune ON
setcfg hc_min 600
setcfg cpu_tune ON
setcfg oom_protect ON
# 保留解压出的内核。注意有两处删除点，必须一起改：
#   ① starts/afstart.sh:21 —— 上游已受 start_old 控制，置 OFF 即可。
#   ② start.sh:95（stop 分支）—— 上游【无条件】rm 掉二进制。restart = stop + start，
#      所以只改 start_old 无效：每次 restart 仍会重新解压。必须给它加同样的条件。
# 另：删除在运行时并不释放内存（进程仍映射被删页，实测 Shmem 与 df /tmp 前后一致），
# 所以保留二进制是零内存代价的。
setcfg start_old OFF

echo "== 修正 start.sh stop 分支（保留内核）=="
backup "$CRASHDIR/start.sh"
if grep -q '^    rm -rf "\$TMPDIR"/CrashCore$' "$CRASHDIR/start.sh"; then
	sed -i 's|^    rm -rf "\$TMPDIR"/CrashCore$|    [ "$start_old" = "ON" ] \&\& rm -rf "$TMPDIR"/CrashCore\t#OFF时保留内核，避免每次重启重新解压|' "$CRASHDIR/start.sh"
	sh -n "$CRASHDIR/start.sh" || { echo "start.sh 语法校验失败，已回滚"; cp -f "$BK/start.sh" "$CRASHDIR/start.sh"; }
fi

# 两处都改好后，tar 包在整个开机期间不再被用到（core_find 只在二进制缺失时触发），
# 而上游 core_unzip 解压后不删源 tar，于是它白占 17MB。删掉它。
# 前置断言：二进制存在 + 核心在跑 + stop 修正已生效，缺一即跳过。
echo "== 清理冗余内核压缩包与无用规则 =="
if [ -f "$TMPDIR/CrashCore" ] && [ -n "$(pidof CrashCore)" ] &&
	grep -q 'start_old" = "ON" \] && rm -rf' "$CRASHDIR/start.sh"; then
	rm -f "$TMPDIR/CrashCore.tar.gz" && echo "已删除冗余 CrashCore.tar.gz（省 17MB 内存）"
else
	echo "跳过 tar 清理：前置条件不满足"
fi
# sing-box 格式规则，meta 内核用不到（配置中 .srs 引用 0 次）。
# geoip.db / geosite.db / Country.mmdb 保留，不删。
[ -f "$CRASHDIR/ruleset/cn.srs" ] && {
	backup "$CRASHDIR/ruleset/cn.srs"
	rm -f "$CRASHDIR/ruleset/cn.srs" && echo "已删除无用 ruleset/cn.srs"
}

# ---------- 4b. 持久内核镜像（消除开机 17MB 下载）----------
# 设备的 busybox xz 只有解码器（xz -d [-cf]），没有编码器，
# 所以镜像必须在主机侧用 deploy/make-core-image.py 生成，再把
# core-image.xz + core-image.md5 放进 $CRASHDIR/。这里只校验，不生成。
# 打过补丁的 core_find() 会优先流式解压该镜像：不 mv、不复制进 tmp，
# 峰值内存只有内核本身（45MB），而非 tar+内核双份（62MB）。
echo "== 持久内核镜像 =="
if [ -f "$CRASHDIR/core-image.xz" ]; then
	[ -f "$TMPDIR/CrashCore" ] && md5sum "$TMPDIR/CrashCore" | cut -d' ' -f1 >"$CRASHDIR/core-image.md5"
	# 流式校验，不落临时文件，避免 tmpfs 峰值
	got=$(xz -dc "$CRASHDIR/core-image.xz" 2>/dev/null | md5sum | cut -d' ' -f1)
	want=$(cat "$CRASHDIR/core-image.md5" 2>/dev/null)
	if [ -n "$want" ] && [ "$got" = "$want" ]; then
		echo "镜像校验通过（$got）：开机从 flash 解压，不再下载内核"
	else
		# 不备份：flash 余量不足，且镜像可由 make-core-image.py 重新生成
		echo "警告：镜像与当前内核不一致（got=$got want=$want），移除以免开机回滚到旧内核"
		rm -f "$CRASHDIR/core-image.xz" "$CRASHDIR/core-image.md5"
	fi
else
	echo "未放置 core-image.xz：开机仍会联网下载内核。"
	echo "  生成：python deploy/make-core-image.py <CrashCore 二进制>"
	echo "  然后把 core-image.xz 与 core-image.md5 复制到 $CRASHDIR/"
fi

# ---------- 5. user.yaml 覆盖键 ----------
echo "== 写入 yamls/user.yaml =="
# 注意：unified-delay 必须为 true。false 会把 TLS 握手计入 delay，
# 导致面板延迟虚高 4~6 倍（实测 86ms 显示成 900ms），并误导 url-test 选路。
cat >"$USERY" <<'EOF'
log-level: warning
unified-delay: true
experimental:
  ignore-resolve-fail: true
  auto-detect-interface: true
EOF

# ---------- 6. fake-ip 过滤器：删掉裸 * ----------
if [ -f "$FILT" ]; then
	# 裸 '*' 会匹配所有域名，使 fake-ip 完全失效（route 模式遗留）
	if grep -qx '\*' "$FILT"; then
		sed -i '/^\*$/d' "$FILT"
		echo "  已删除 fake_ip_filter.list 中的裸 * （否则 fake-ip 失效）"
	fi
fi

# ---------- 7. 订阅模板：IP 类规则加 no-resolve ----------
if [ -f "$YAMLS" ]; then
	# RULE-SET,cnip / mediaip 若不 no-resolve，会为了匹配 IP 规则而真实解析域名，
	# 把 fake-ip 的收益抵消掉（长尾外国域回源加密 DNS）
	sed -i -E 's/^([[:space:]]*-[[:space:]]*RULE-SET,(cnip|mediaip),[^,]*)$/\1,no-resolve/' "$YAMLS"
	# 信息节点（英文命名 Traffic/Expire）排除，避免被自动选择选中
	sed -i 's#|http|www)#|http|www|traffic|expire|reset|remaining|subscribe|official)#g' "$YAMLS"
	grep -q 'name: wd, type: url-test' "$YAMLS" && \
		sed -i '/name: wd, type: url-test/{/exclude-filter/!s#use: \[wd\]}#use: [wd], exclude-filter: "(?i)(traffic|expire|remaining|reset|subscribe|official)"}#}' "$YAMLS"
	echo "  已处理 no-resolve 与信息节点排除"
fi

# ---------- 8. 订阅地址（可选，绝不硬编码） ----------
if [ -n "${SUB_URL:-}" ]; then
	echo "== 替换订阅地址 =="
	US=$(echo "$SUB_URL" | sed 's/&/\\&/g')
	[ -f "$YAMLS" ] && sed -i "4s|url: \".*\"|url: \"$US\"|" "$YAMLS"
	[ -f "$PROV" ] && sed -i "1s| .*| $US|" "$PROV"
	sed -i "s|^Url=.*|Url='$US'|" "$CFG"
	rm -f "$TMPDIR/providers/"*.yaml 2>/dev/null
	echo "  三处已同步（yamls/config.yaml、providers.cfg、ShellCrash.cfg）"
fi

# ---------- 9. 受控重启 ----------
echo "== 重启服务 =="
touch "$TMPDIR/.guard_off" 2>/dev/null
sh "$CRASHDIR/start.sh" restart
sleep 12
rm -f "$TMPDIR/.guard_off" 2>/dev/null

# ---------- 10. 校验 ----------
echo "== 校验 =="
echo "core pid : $(pidof CrashCore)"
wget -qO- --timeout=8 http://127.0.0.1:9999/version 2>/dev/null; echo
echo "unified-delay: $(wget -qO- --timeout=8 http://127.0.0.1:9999/configs 2>/dev/null | tr ',' '\n' | grep unified-delay)"
echo "lazy 计数: $(grep -c 'lazy: true' "$TMPDIR/config.yaml" 2>/dev/null)"
echo "rps_cpus : $(cat /sys/class/net/eth1/queues/rx-0/rps_cpus 2>/dev/null)"
P=$(pidof CrashCore); [ -n "$P" ] && echo "oom_score_adj: $(cat /proc/$P/oom_score_adj 2>/dev/null)"
echo "守护     : $(ps w | grep -c '[c]ore_guard_loop') 个循环进程"
echo
echo "完成。回滚：把 $BK 内文件按原名拷回，再 sh $CRASHDIR/start.sh restart"
