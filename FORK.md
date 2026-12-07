# ShellCrash 弱 CPU 定向优化 fork

上游：[juewuy/ShellCrash](https://github.com/juewuy/ShellCrash) · 基线：`stable` @ `0b7f716`（1.9.4release）
维护分支：**`tune/stable`**（本 fork 默认分支）

针对 **双核 Cortex-A53 @1.008GHz / 395MB RAM / OpenWrt 4.4.60** 这类弱 CPU 路由器（实测机型：小米路由器，`systype=mi_snapshot`）做的定向优化。目标是在**不改变转发模式、不牺牲防泄露能力**的前提下降低 CPU 占用。

---

## 一、改了什么

### 源码补丁（6 个文件）

| 文件 | 改动 |
|---|---|
| `scripts/starts/tune_clash.sh` | **新增**。`tune_clash_yaml()`：在配置合并后、`CrashCore -t` 校验前，用 awk 给所有 `url-test/fallback/load-balance` 策略组注入 `lazy: true`，并把 `interval` 抬到 ≥600s。同时处理内联组 `- {name: ..., type: url-test, ...}` 与块状组两种写法。 |
| `scripts/libs/tune_sys.sh` | **新增**。`tune_sys_cpu()`：按核数算 RPS 掩码写入所有物理网卡 `rx-*/rps_cpus`、`rps_flow_cnt=2048`、`rps_sock_flow_entries=cores*1024`；`netdev_max_backlog=1024`、`tcp_fastopen=3`、`tcp_slow_start_after_idle=0`；给 `CrashCore` 写 `oom_score_adj=-800`。 |
| `scripts/starts/clash_modify.sh` | 引入 `tune_clash.sh` 并在 `cut` 合并后调用；`interface-name: en0` → `auto-detect-interface: true`（原值在路由器上根本不存在）；`log-level: info` → `${log_level:-warning}`；`ipv6: true` → `${core_v6:-$dns_v6}`（跟随 DNS 开关，无全局 IPv6 时不做无谓的 AAAA 解析）；`unified-delay` 改为可配置，**默认 `true`**。 |
| `scripts/starts/afstart.sh` | 在 `fw_start.sh` 之后后台调用 `tune_sys_cpu quiet`。 |
| `scripts/libs/core_tools.sh` | `core_find()` 优先使用 flash 上的持久内核镜像 `core-image.xz`：`xz -dc` **流式**解压 + `md5sum -c` 校验，不 `mv`、不复制进 tmp，开机不再联网下载内核。`core_unzip()` 增加 `.xz` 分支。`core_check()` 在换内核后作废与新内核不一致的旧镜像，防止下次开机回滚到旧版本。 |
| `scripts/start.sh` | stop 分支的 `rm -rf "$TMPDIR"/CrashCore` 加上 `[ "$start_old" = "ON" ] &&` 条件（上游是**无条件**删除，见下）。 |

### 存活守护（`guard/`，新增）

| 文件 | 作用 |
|---|---|
| `guard/core_guard.sh` | 单次检查：内核缺失且有"本应运行"证据时拉起，写日志（自动裁剪 200 行） |
| `guard/core_guard_loop.sh` | 60 秒循环，pidfile 防重复实例 |
| `guard/coreguard.init` | procd 服务，`respawn 3600 5 0`，开机自启 |

**为什么需要它**：上游自带的 `starts/start_legacy_wd.sh` 用 `mkdir "$LOCKDIR" || exit 1` 做互斥、只在正常跑到结尾才 `rm -d`。一旦被 OOM/重启/会话中断打断，锁目录永久残留，之后每分钟它自己都直接 exit —— 实测因此**宕机 20 分钟无人救活**。

守护的两条让路规则（缺一就会互相破坏）：

- **A. 手动操作让路**：`ps` 命中 `start.sh|bfstart.sh|afstart.sh|check_core|core_exchange|task.sh`，或存在 `Coretmp.tar.gz / Coretmp.gz / core_new / core_tmp` 中间态 → 立即退出。
  并发跑两个 `start.sh` 会触发 `core_check` 的 `start.sh stop`、`core_webget` 失败分支的 `rm -f Coretmp.tar.gz`、`core_unzip` 的 `rm -rf CrashCore`，**把对方正在下载/解压的文件删掉**，表现为"进度 100% 却 `tar: can't open Coretmp.tar.gz` / 核心下载失败"。
  刻意不匹配停在菜单提示符的交互进程，用户开着菜单发呆时守护仍有效。
- **B. 共享锁**：与 `start_legacy_wd.sh` 共用 `start_shellcrash.lock`，带僵死锁回收（无持有者进程即 `rmdir`）。

判定"本应运行"：`shellcrash.pid` 残留 / `.start_error` 存在 / iptables nat|mangle 里还有 shellcrash 链。用户主动 `stop` 会清掉 pid 与防火墙链，三条都不成立 → **不会把用户故意停掉的服务拽回来**。

实测 `kill -9` 后 **5–44 秒**恢复（最坏约 2 分钟，取决于僵死锁回收）。

### 部署脚本（`deploy/install.sh`，新增）

幂等地把上述补丁 + 守护 + 配置调优装到路由器上，全部先备份。**不含任何订阅 token**，订阅地址只通过 `SUB_URL` 环境变量传入。

---

## 二、配置层调优（由 `deploy/install.sh` 写入）

| 项 | 值 | 原因 |
|---|---|---|
| `dns_mod` | `mix` | 原 `route` 模式**故意**写 `fake-ip-filter: '+.*'`（全匹配）使 fake-ip 失效，导致**每个域名都真实解析**，且上游是 3 个并发加密 DNS（`https://223.5.5.5/dns-query`、`https://doh.pub/dns-query`、`tls://dns.rubyfish.cn:853`）。mix 模式下外国域走 fake-ip 完全不解析，国内域走明文 UDP。 |
| `dns_nameserver` / `dns_resolver` | `223.5.5.5, 119.29.29.29` | 明文 UDP 比三路并发 DoH/DoT 便宜一个量级 |
| `ipv6_dns` | `OFF` | 机器无全局 IPv6，AAAA 查询纯属浪费 |
| `configs/fake_ip_filter.list` | 删掉裸 `*` | 裸 `*` 匹配所有域名，会让 fake-ip 彻底失效 |
| `RULE-SET,cnip/mediaip` | 加 `,no-resolve` | 否则为匹配 IP 规则而真实解析域名，抵消 fake-ip 收益 |
| `yamls/user.yaml` | `log-level: warning`、`unified-delay: true`、`experimental.auto-detect-interface: true` | 见下方"延迟陷阱" |
| 策略组 | `lazy: true` + `interval ≥ 600` | 由 `tune_clash.sh` 自动注入，**订阅更新后依然生效** |
| 信息节点排除 | `exclude-filter` 补 `traffic\|expire\|reset\|remaining\|subscribe\|official` | 上游模板只排除中文词（`剩余\|重置\|到期…`），匹配不到英文命名的 `Traffic: 49.42 GB / 400 GB`、`Expire: 2027-04-18` 这类**可连通的假节点**，会被自动选择选中 |
| `start_old` | `OFF` | 见下方"内核保留" |

### 内核保留：`start_old=OFF` + `start.sh` stop 分支修正（省 17MB 内存）

**两处删除点，必须一起改，只改一处无效。**

1. `starts/afstart.sh:21`（上游原有，受 `start_old` 控制）：

```sh
[ "$start_old" = "ON" ] && [ ! -L "$TMPDIR"/CrashCore ] && rm -f "$TMPDIR"/CrashCore
```

2. `start.sh:95`（上游**无条件**删除，本 fork 已加条件）：

```sh
# 上游
rm -rf "$TMPDIR"/CrashCore
# 本 fork
[ "$start_old" = "ON" ] && rm -rf "$TMPDIR"/CrashCore
```

**为什么第 2 处是关键**：`restart` = `$0 stop` + `$0 start`，而 stop 分支无条件删掉二进制。
于是无论 `start_old` 取何值，每次 restart 后 `check_core` 都发现内核不存在 → `core_find` → 从 tar 重新解压。
**只把 `start_old` 改成 OFF 并不能免除重复解压**（本 fork 早期文档曾如此声称，已更正）。
`$start_old` 在 stop 分支中可用：`start.sh:9` 已 `. libs/get_config.sh`，`:44` 也在用同一变量。

关键实测：**删除在运行时并不释放内存**。进程仍然映射着那些页，tmpfs inode 直到最后一个映射关闭才回收。

| 指标 | `ON`（文件已删） | `OFF`（文件保留） |
|---|---|---|
| `Shmem` | 73000 kB | 72996 kB |
| `df /tmp` Used | 72952 kB | 72948 kB |
| `/proc/<pid>/exe` | `…/CrashCore (deleted)` | `…/CrashCore` |

`du -sk /tmp` 可见文件仅 26804 kB，而 `df` 已用 72952 kB——差的 46148 kB 就是**已删除但仍被映射**的内核（45MB）。所以保留它不额外占内存。

#### 修正后：tar 包成为真冗余，可删（+17MB）

stop 不再删二进制 → restart 不再触发 `core_find` → **`CrashCore.tar.gz` 在整个开机期间毫无用途**。
上游 `core_unzip()`（`libs/core_tools.sh:5-23`）解压后只删 `core_tmp/`、不删源 tar，所以它一直白占 17MB。

实测（同一开机期间连续三次 restart）：

| | 修正前 | 修正后 |
|---|---|---|
| restart 是否重新解压 | **是**（stop 删了二进制） | **否** |
| 删 tar 后 restart | **触发 17MB 重新下载** | **不下载、tar 不复活** |
| `df /tmp` Used | 73004 kB | **56024 kB** |
| `Shmem` | 73052 kB | **56072 kB** |
| `MemAvailable` | 31292 kB | **69992 kB** |
| 三次 restart 耗时 | 16~18s | 16.0 / 16.0 / 17.8s |
| 日志 `下载\|解压` 计数 | >0 | **0** |

内核 md5 全程不变（`09452595d92ab406091584760a678340`），`/proc/<pid>/exe` 非 deleted，
rps=3 / xps0=1 / oom=-800 / 订阅 63 节点 / 出口 TW·Taipei 均正常。

**删除 tar 的前置断言**（`drop_tar_final.sh`）：二进制存在、核心在跑、stop 修正已生效——三者缺一即拒绝删除。
回滚：重新下载内核，或 `tar -czf /tmp/ShellCrash/CrashCore.tar.gz -C /tmp/ShellCrash CrashCore`。

#### 顺带清理：`ruleset/cn.srs`（41800 B）

sing-box 格式规则，而 `crashcore=meta`、运行配置中 `.srs|singbox` 引用 **0 次** → 死重，已删（备份在 `backup-20261207/cn.srs`）。
**`geoip.db` / `geosite.db` / `Country.mmdb` 按用户要求保留**（虽然运行配置中 `GEOIP|GEOSITE` 出现 0 次，规则全走远程 mrs `RULE-SET`）。


**仍存在的限制**：reboot 会清空 tmpfs，tar 包也随之丢失，因此**开机仍需下载 17MB**。想把 tar 包放 flash 兜底不可行——`/userdisk` 是 ubifs，总 23852 kB、可用 **16020 kB**，而 tar 包 **16977 kB**，差约 1MB；机器上也没有其它可写的大容量文件系统。开机兜底目前靠 `restore_providers.sh`（订阅缓存）+ 守护进程重试。


### 持久内核镜像：消除开机 17MB 下载（`core-image.xz`）

保留二进制 + 删 tar 之后，**reboot 仍会下载 17MB**——tmpfs 清空，tar 本来也留不住。
把内核压缩后常驻 flash 即可彻底免除：

```sh
# 主机侧（设备 busybox xz 只有解码器，没有编码器）
python deploy/make-core-image.py CrashCore.bin
# 产出 core-image.xz + core-image.md5，复制到设备 $CRASHDIR/
```

`core_find()` 开机时 `xz -dc` 流式解压到 tmp，`md5sum -c` 校验后直接用。

**为什么必须是 `dict=4MiB`**：默认 `xz -9` 用 64MiB 字典，**解码**需约 65MB 内存，
而本机只有 ~60MB 可用，会 OOM。4MiB 字典解码约 5MB。
实测四种字典的压缩结果（47251580 B 输入）：

| 变体 | 输出 | 比率 | 解码字典 |
|---|---|---|---|
| **dict=4MiB p9e（采用）** | **11833108 B / 11.28 MB** | **3.99x** | **4 MB** |
| dict=8MiB p9e | 11742600 B / 11.20 MB | 4.02x | 8 MB |
| dict=16MiB p9e | 11658484 B / 11.12 MB | 4.05x | 16 MB |
| dict=4MiB p9e pb=0 | 12080876 B / 11.52 MB | 3.91x | 4 MB |

16MiB 字典只比 4MiB 小 1.5%，却要多 4 倍解码内存——不值。

**文件名故意不叫 `CrashCore.*`**：上游 `core_find()` 的兜底分支会
`find "$CRASHDIR"/CrashCore.*` 然后 `mv` 进 tmp，叫那个名字会被搬走，持久性就没了。

**实测（reboot 后）**：

| | 之前 | 现在 |
|---|---|---|
| 开机内核下载 | 17 MB | **0** |
| 开机日志 | `未找到【meta】核心，正在下载！` | **无此行** |
| `解压` 计数 | >0 | **0** |
| 强制 `core_find`（删二进制后 start） | 16~18 s | **7 s** |
| 内核 md5 | — | `09452595d92ab406091584760a678340` 一致 |
| flash 占用 | 6464 kB | 17628 kB（余 4968 kB） |

开机日志里唯一的 `正在下载` 是 `cn_ip.txt`（中国 IP 段表，约 100KB），与内核无关。

**换内核会自动作废镜像**：`core_check()` 比对 md5，不一致就删掉 `core-image.xz`/`.md5`，
下次开机回落到正常下载流程，不会静默回滚到旧内核。

**回滚**：`rm -f $CRASHDIR/core-image.xz $CRASHDIR/core-image.md5`，
或还原 `backup-*/core_tools.sh.before-xz`。

### ⚠️ 延迟陷阱：`unified-delay` 必须为 `true`

`false` 时 mihomo 的 delay **包含 TCP + TLS 握手**。trojan/anytls 这类 TLS 系协议握手要 1–2 个 RTT，冷连接下显示值虚高 4–6 倍：

| 地区组 | `false` min/中位 | `true` min/中位/max |
|---|---|---|
| 🇸🇬 狮城 | 409 / 926 ms | **86 / 93 / 97 ms** |
| 🇯🇵 日本 | 489 / 511 ms | **111 / 132 / 280 ms** |
| 🇭🇰 香港 | 296 / 767 ms | **120 / 159 / 177 ms** |
| 🇰🇷 韩国 | 757 / 840 ms | **186 / 194 / 225 ms** |

不仅面板难看，还会**误导 url-test 选路**。它的 CPU 代价几乎为零（只是计时相减，不产生额外连接），所以本 fork 把默认值改回 `true`。

另注：`PATCH /configs` 改 `unified-delay` **不生效**（返回成功但读回来还是旧值），必须改配置文件 + 重启。

---

## 三、实测效果（同一台设备）

**DNS**：外国域名解析墙钟 40–90ms → **<1ms**；吞吐 15/s → **200/s**。

**7890 代理满负荷压测**（Windows 侧发起，避免占用路由器 CPU 干扰测量）：

| 场景 | 吞吐 | CPU（双核满=200%） |
|---|---|---|
| 4 worker 双目标 60s | **699.2MB / 64.4s = 86.9 Mbps 全程持续** | busy 75.7–94.4%，核心全程存活、无 OOM |
| 6 worker 单目标前 12.2s | **104 Mbps** | busy 98.0%，双核 [99,97] ← **硬件天花板** |

**CPU 成分拆解**（峰值 11.7MB/s、busy 98.7% ≈ 1.97 核）：

| 成分 | 核数 | 占比 |
|---|---|---|
| softirq（网络软中断） | 0.75 | **38%** |
| mihomo 内核态（socket 拷贝） | 0.47 | **24%** |
| 其他内核 sys | 0.29 | 15% |
| **mihomo 用户态（含 trojan 加解密）** | **0.24** | **12%** |
| 其他用户态 | 0.09 | 5% |

**结论：换协议（anytls/vless/ss）省不下多少 CPU** —— 加解密只占 12%，且 A53 的 `Features` 含 `aes pmull sha1 sha2`，AES-GCM 有硬件加速。大头是 softirq + socket 拷贝，属转发路径开销。

也**不存在"TLS-in-TLS 双重加密双倍 CPU"**：内层 TLS 是客户端↔网站端到端，mihomo 只转发不解密，路由器只付外层一次加解密。

---

## 四、刻意**没有**做的事

- **不改 `redir_mod`（保持 `Tun模式`）**。曾考虑改 `混合模式` 省掉 utun 那一跳，但：
  - 源码事实：`fw_iptables.sh` L235 Tun→`protocol=all`、L236 混合→`protocol=udp`，即**混合模式 = TCP 走 nat REDIRECT + UDP 走 TUN，两者都覆盖**，并非"只代理 TCP"（真正只代理 TCP 的是 `Redir模式`，那个才有 UDP 泄露风险）。
  - 但 Tun 仍更稳：① nat REDIRECT 只对 **conntrack 首包**生效，表满/驱逐时既有流可能不一致；Tun 的 mangle MARK 是**逐包无状态**。② 若 raw 表有 `NOTRACK`（部分 QoS/卸载会加），nat REDIRECT 直接失效 → TCP 直连＝真泄露。③ REDIRECT 靠 `SO_ORIGINAL_DST` 还原目的地址，对 TLS ECH/绑定源接口/hairpin 更易出问题。
  - 对"国外封杀严格的 APP"，防泄露优先于吞吐。
- **不开硬件卸载（ECM/NSS）**：实测**在本机根本装不上**——`ecm.ko` 缺 `sfe_drv_*` 符号，而 `shortcut-fe-drv.ko` 又反过来缺 `sfe_ipv4_recv` 等（循环依赖）；按 fe→drv 顺序补加载时 `insmod shortcut-fe-drv.ko` **直接触发内核重启**。厂商把 `/etc/init.d/qca-nss-ecm` 的 shebang 写成 `#!/bin/sh  /etc/rc.common`（**两个空格**）使其静默失效，是刻意的。且即便可用，它也只能加速直连转发，代理载荷必须用户态加解密、连接在用户态终结（`utun` 无硬件端口），对代理吞吐无效。
- **`start_old=OFF` + `start.sh:95` stop 分支加条件 + 删除冗余 tar**（两次更正后的最终结论）：① 先前认为"停机期多占 45MB 内存"——不成立，运行中进程仍映射被删页，`Shmem`/`df` 在 ON/OFF 下一致，保留零代价。② 随后认为"OFF 即可免除每次重启重新解压"——**也不成立**，因为 `start.sh:95` 的 stop 分支**无条件**删二进制，restart 必然重新解压；只改 OFF 无效。必须同时给 stop 分支加 `[ "$start_old" = "ON" ] &&` 条件。两处都改后，tar 包才真正成为冗余，删掉净省 **17MB**（`df /tmp` 73004→56024 kB）。详见上方"内核保留"。注意 reboot 仍清空 tmpfs，开机仍需下载 17MB，这一项解决不了。

**当前 Tun 模式防泄露实测**（LAN 客户端不显式设代理、走透明劫持）：`ip-api.com` / `api.ipify.org` / `ifconfig.me` 均返回 **HK 节点出口 IP**；`/proc/net/if_inet6` 无任何全局地址 → IPv6 泄露不可能；`shellcrash_dns` 对 LAN 的 **TCP 与 UDP 53 都 REDIRECT 到 1053**；`quic_rj` 未开启且 63/63 节点 `udp: true` → **QUIC/HTTP3 已被正确代理**。

**唯一残留隐私面**（与转发模式无关）：APP 若硬编码国内 DoH（如 `223.5.5.5:443`），该查询命中 `cn_ip` 走直连，会把域名暴露给国内 resolver。属 `dns_mod`/规则层面问题。

---

## 五、部署

```sh
# 上传本仓库到路由器后：
sh deploy/install.sh                       # 只装调优+守护
SUB_URL='https://你的订阅地址' sh deploy/install.sh   # 同时换订阅
```

脚本会备份到 `$CRASHDIR/backup-tune-<时间戳>/`，重启前暂停守护避免并发互删，结束后自动校验并打印 pid / version / unified-delay / lazy 计数 / rps_cpus / oom_score_adj / 守护进程数。

**回滚**：把备份目录内文件按原名拷回，再 `sh $CRASHDIR/start.sh restart`。
守护单独停用：`touch /tmp/ShellCrash/.guard_off`（恢复：`rm -f`）。

### 运维

```sh
tail -20 /userdisk/ShellCrash/configs/core_guard.log   # 守护日志
/etc/init.d/coreguard restart                          # 重启守护
crash                                                  # 上游菜单照常可用
```

### 已知限制

- **`yamls/config.yaml` 是订阅模板**：更新订阅/换规则模板会覆盖 `no-resolve` 与信息节点排除，需重跑 `deploy/install.sh`。策略组的 `lazy`/`interval` 由 `tune_clash.sh` 在每次生成时注入，**不受影响**。
- **升级 ShellCrash 会覆盖 `starts/` 与 `libs/`**（设备上的实际布局，不是源码树的 `scripts/`）：需重新安装补丁（或走本 fork 的自动同步）。`guard/` 与 `/etc/init.d/coreguard` 不在上游目录内，不受升级影响。
- **~~闪存放不下内核包~~ 已解决**：原始 `CrashCore.tar.gz` 17MB 放不进 16MB 可写闪存，但用 `dict=4MiB` 的 xz 重压后只有 **11.28MB**，可常驻 flash（`core-image.xz`）。**整机重启不再下载内核**，实测开机日志无 `未找到【meta】核心` 行、`解压` 计数 0。详见上文"持久内核镜像"。放置镜像后 flash 余量约 4.9MB。
- **严禁往 `/tmp` 写大文件**：`/tmp` 是 tmpfs（193MB），直接吃内存。实测写入 52MB 即触发 OOM 杀掉内核、甚至导致设备重启。校验镜像请用流式 `xz -dc … | md5sum`，不要解压到临时文件。

---

## 六、自动同步上游

`.github/workflows/sync-upstream.yml`，每天 03:17 UTC（北京时间 11:17）运行，也可手动触发。

- **只跟踪 `upstream/stable`**（= 路由器实际运行的发行版），不跟踪 `dev`/`master` 的 beta。手动触发时可指定其他分支尝鲜。
- 干净合并 + `dash -n` 语法检查通过 + **补丁钩子仍在**（`tune_clash`/`tune_sys`/`auto-detect-interface` 调用点没被上游改动冲掉）→ **自动推送**到 `tune/stable`。
- 有冲突 / 语法失败 / 钩子丢失 → **不动维护分支**，改为开 Issue（label `upstream-sync`）列出冲突文件与处理步骤；同名 Issue 已存在则追加评论，不刷屏。
- 绝不 force push，绝不改写历史。

**启用前提**：fork 仓库的 Actions 默认关闭，需到仓库 Actions 页面点 *"I understand my workflows, go ahead and enable them"*。定时任务只从默认分支触发，本 fork 默认分支已设为 `tune/stable`。

> GitHub 会在仓库 60 天无活动后自动停用定时 workflow，届时到 Actions 页面重新启用即可。

---

## 七、硬件上限

千兆宽带跑不满是**硬件限制**，不是配置问题。双核 A53 @1GHz 做 TLS 代理的物理上限就在 **100–150 Mbps** 量级：softirq 38% + socket 拷贝 24% 已吃掉六成 CPU，而这两项无法靠换协议或调参数消除。

要真正跑满千兆，只能换设备（x86 软路由 / 高性能 ARM，或支持代理流量硬件卸载的平台）。本 fork 的价值是在现有硬件上把**可用吞吐从"稍微流量一高就跑满"提升到稳定 ~87 Mbps**，并保证宕机自愈与防泄露不退化。
