#!/bin/sh
# Copyright (C) Juewuy
# 定向改造补丁：对合并后的 config.yaml 做性能策略注入（在 CrashCore -t 校验之前执行）
# 1) 为所有 url-test/fallback/load-balance 策略组补 lazy: true —— 未被使用时不发探测请求
# 2) 将策略组健康检查 interval 抬高到 hc_min（默认600秒），避免订阅模板里的短周期探测风暴
# 可在 configs/ShellCrash.cfg 中设置 hc_tune=OFF 关闭、hc_min=秒 调整下限

tune_clash_yaml() {
	_yaml="$1"
	[ -f "$_yaml" ] || return 0
	[ "${hc_tune:-ON}" = "OFF" ] && return 0
	_hcmin="${hc_min:-600}"
	case "$_hcmin" in *[!0-9]*|'') _hcmin=600 ;; esac

	awk -v min="$_hcmin" '
	function ind(s,   i) { i = 0; while (substr(s, i + 1, 1) == " ") i++; return i }
	BEGIN { ing = 0; pending = 0; haslazy = 0 }
	/^proxy-groups:[[:space:]]*$/ { ing = 1; print; next }
	ing && /^[^[:space:]#]/ { ing = 0 }

	#---- 内联组：- {name: X, type: url-test, interval: 1800, ...}
	ing && /^[[:space:]]*-[[:space:]]*[{]/ {
		line = $0
		if (line ~ /type:[[:space:]]*(url-test|fallback|load-balance)/ && line !~ /lazy:[[:space:]]*true/) {
			sub(/[{][[:space:]]*/, "{lazy: true, ", line)
		}
		if (match(line, /interval:[[:space:]]*[0-9]+/)) {
			seg = substr(line, RSTART, RLENGTH); v = seg
			sub(/interval:[[:space:]]*/, "", v)
			if (v + 0 < min) sub(/interval:[[:space:]]*[0-9]+/, "interval: " min, line)
		}
		print line; next
	}

	#---- 块状组
	ing && /^[[:space:]]*-[[:space:]]*name:/ { pending = 0; haslazy = 0 }
	ing && /^[[:space:]]*type:[[:space:]]*(url-test|fallback|load-balance)/ { pending = 1 }
	ing && /^[[:space:]]*lazy:[[:space:]]*/ { haslazy = 1 }

	ing && /^[[:space:]]*interval:[[:space:]]*[0-9]+[[:space:]]*$/ {
		line = $0
		v = line; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/[[:space:]]*$/, "", v)
		pad = substr(line, 1, ind(line))
		if (v + 0 < min) line = pad "interval: " min
		print line
		if (pending && !haslazy) { print pad "lazy: true"; haslazy = 1 }
		next
	}
	{ print }
	' "$_yaml" >"$_yaml.tuned" 2>/dev/null

	if [ -s "$_yaml.tuned" ]; then
		mv -f "$_yaml.tuned" "$_yaml"
	else
		rm -f "$_yaml.tuned"
	fi
	return 0
}