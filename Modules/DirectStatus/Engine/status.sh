#!/bin/bash
# DirectStatus 菜单栏脚本: 输出格式
#   第 1 行 = 菜单栏图标文字
#   其余行 = 下拉菜单条目 ("---" 为分隔线)
#   "SUB>标题" 开始一个折叠子菜单, 紧随其后的 ">>内容" 行属于该子菜单
#   "VER>引擎 v9.1" 只提供底部版本行的引擎那一半, 不单独占一行
# 注意: 菜单条目中避免出现 "|" 字符

# 【必须】强制 UTF-8。App 用 launchd 环境启动本脚本时没有 LANG/LC_ALL,
# 此时 cut/sed 按"字节"处理, 会把中文截成半个字符 -> 输出非法 UTF-8 ->
# Swift 端严格解码失败返回 nil -> 菜单内容整体消失(只剩标题与固定条目)。
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

GW=$(/sbin/route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
PHY_IFACE=$(/sbin/route -n get default 2>/dev/null | awk '/interface:/{print $2}')
PHY_SOURCE=$(/usr/sbin/ipconfig getifaddr "$PHY_IFACE" 2>/dev/null)
ROUTES=$(/usr/sbin/netstat -rn -f inet 2>/dev/null | grep -c UGHS)
SD=$(/usr/bin/pmset -g 2>/dev/null | awk '/SleepDisabled/{print $2; exit}')
SVC_ROUTE=$(/bin/launchctl print system/com.bruce.svn-routes >/dev/null 2>&1 && echo 运行中 || echo 未加载)
SVC_DOC=$(/bin/launchctl print system/com.bruce.sleep-doctor >/dev/null 2>&1 && echo 运行中 || echo 未安装)
DOCLOG=/var/log/sleep-doctor.log
[ -r "$DOCLOG" ] || DOCLOG=/tmp/sleep-doctor.log
DNS=$(scutil --dns 2>/dev/null | grep "nameserver\[" | head -1 | awk '{print $3}')
WIFI_DNS=$(/usr/sbin/networksetup -getdnsservers "Wi-Fi" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')
DNS_TAG=""
case "$WIFI_DNS" in
    *8.8.8.8*|*1.1.1.1*|*100.64.*) DNS_TAG=" ⚠️ 非国内DNS" ;;
esac

# ---------- 国外延迟 / DNS 预热 ----------
# 由 svn-routes.sh v9.9 采样写入，本脚本只读不算（每 60 秒跑一次，别在这里发请求）。
# 两个状态文件都是一行多字段；读不到就当没采样过，不报错也不占位。
PROBE_STATE=/var/run/directstatus-probe.state
PREHEAT_STATE=/var/run/directstatus-preheat.state
P_T=""; P_CODE=""; P_DNS=""; P_TLS=""; P_TTFB=""; P_URL=""
[ -r "$PROBE_STATE" ] && read -r P_T P_CODE P_DNS P_TLS P_TTFB P_URL < "$PROBE_STATE" 2>/dev/null
H_T=""; H_OK=""; H_N=""; H_MS=""
[ -r "$PREHEAT_STATE" ] && read -r H_T H_OK H_N H_MS < "$PREHEAT_STATE" 2>/dev/null

# ---------- [v10.1] 应用延迟（DNS / IP / TLS）----------
# 引擎每 2 分钟量一次写 <epoch> <名字> <域名> <IP> <code> <dns_ms> <ip_ms> <tls_ms> <nl_ms>
APP_LAT_STATE=/var/run/directstatus-app-latency.state
APP_LAT_LIST=""
APP_LAT_T=""
[ -r "$APP_LAT_STATE" ] && APP_LAT_T=$(/usr/bin/cut -d' ' -f1 "$APP_LAT_STATE" 2>/dev/null | head -1) \
    && APP_LAT_LIST=$(/bin/cat "$APP_LAT_STATE" 2>/dev/null)

# ---------- 路由引擎版本 ----------
# App 自己的版本号由 Swift 端从 Info.plist 读, 这里只负责引擎那一半,
# 免得版本号散落在两个地方(改一处忘一处)。
# 引擎版本藏在脚本第 2 行的标题注释里("直连路由维护脚本 v9.1")
ENGINE_BIN=/usr/local/bin/svn-routes.sh
if [ -r "$ENGINE_BIN" ]; then
    ENGINE_V=$(head -3 "$ENGINE_BIN" 2>/dev/null | grep -oE 'v[0-9]+(\.[0-9]+)*' | head -1)
    [ -z "$ENGINE_V" ] && ENGINE_V="版本未知"
else
    ENGINE_V="未安装 ⚠️"
fi

# ---------- 走隧道的连接明细 ----------
# 用 pgrep -f 取 PID 再 lsof -p: lsof -c 对中文进程名(红果 · 个人版)匹配不到
# 判定依据是"本地地址"是否隧道 IP(100.64.x): 旧连接路由改了也不会迁移
TUN_TOTAL=0
TUN_PENDING=0
TUN_READY=0
TUN_UNKNOWN=0
TUN_DETAIL=""
SEEN_KEYS=" "
# 只检查新连接的路由是否就绪；不能据此证明已有 socket 健康或已迁移。
tunnel_route_status() {
    local ip="${1%:*}" info route_gw route_if route_source
    case "$ip" in ''|*[!0-9.]*) echo unknown; return ;; esac
    if [ -z "$GW" ] || [ -z "$PHY_IFACE" ] || [ -z "$PHY_SOURCE" ]; then
        echo unknown; return
    fi
    info=$(/sbin/route -nv get "$ip" 2>/dev/null) || { echo unknown; return; }
    route_gw=$(printf '%s\n' "$info" | awk '/gateway:/{print $2; exit}')
    route_if=$(printf '%s\n' "$info" | awk '/interface:/{print $2; exit}')
    route_source=$(printf '%s\n' "$info" | awk '/sockaddrs:.*IFA/ { getline; source=$NF } END { print source }')
    if [ -z "$route_if" ] || [ -z "$route_gw" ]; then
        echo unknown
    elif [ "$route_if" != "$PHY_IFACE" ] || [ "$route_gw" != "$GW" ]; then
        echo pending
    elif [ -z "$route_source" ]; then
        echo unknown
    elif [ "$route_source" != "$PHY_SOURCE" ]; then
        echo pending
    else
        echo ready
    fi
}

IFS='|' read -r -a APP_LIST <<< "WeChat|ToDesk|红果"
for app in "${APP_LIST[@]}"; do
    PIDS=$(/usr/bin/pgrep -f -- "$app" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
    [ -z "$PIDS" ] && continue
    n=0
    while read -r remote; do
        [ -z "$remote" ] && continue
        case "$SEEN_KEYS" in *" $remote "*) continue ;; esac
        SEEN_KEYS="$SEEN_KEYS$remote "
        n=$((n + 1))
        case "$(tunnel_route_status "$remote")" in
            ready) TUN_READY=$((TUN_READY + 1)); route_note="新连接路由已就绪，旧连接仍绑定隧道源地址" ;;
            pending) TUN_PENDING=$((TUN_PENDING + 1)); route_note="直连路由待修复" ;;
            *) TUN_UNKNOWN=$((TUN_UNKNOWN + 1)); route_note="路由状态暂无法确认" ;;
        esac
        TUN_DETAIL="$TUN_DETAIL>>$app -> $remote · $route_note
"
    done < <(/usr/sbin/lsof -nP -i -a -p "$PIDS" -F pfnPT 2>/dev/null \
             | awk '
                 function emit() {
                     if (name !~ /->/) return;
                     if (proto == "TCP" && state ~ /^(CLOSED|TIME_WAIT)$/) return;
                     split(name,p,"->"); if (p[1] ~ /^100\.64\./) print p[2]
                 }
                 /^p/ || /^f/ {emit(); name=""; proto=""; state=""}
                 /^P/ {proto=substr($0,2)}
                 /^n/ {name=substr($0,2)}
                 /^TST=/ {state=substr($0,5)}
                 END {emit()}' | sort -u)
    if [ "$n" -gt 0 ]; then
        TUN_TOTAL=$((TUN_TOTAL + n))
    fi
done

# [v10.5] 普通用户 lsof 读不到 root 后台进程(如 ToDesk_Service), 用 netstat -anv 补扫全部 100.64.x 隧道源连接
while read -r remote who; do
    [ -z "$remote" ] && continue
    case "$SEEN_KEYS" in *" $remote "*) continue ;; esac
    SEEN_KEYS="$SEEN_KEYS$remote "
    TUN_TOTAL=$((TUN_TOTAL + 1))
    # 非监控应用(含故意走 VPN 上外网的工具)只进明细展示，不计入 TUN_UNKNOWN/TUN_PENDING 告警角标
    case "$(tunnel_route_status "$remote")" in
        ready) route_note="新连接路由已就绪，旧连接仍绑定隧道源地址(可点立即刷新重连)" ;;
        pending) route_note="当前走隧道出口" ;;
        *) route_note="经隧道出口或路由暂不可达" ;;
    esac
    TUN_DETAIL="$TUN_DETAIL>>$who -> $remote · $route_note
"
done < <(/usr/sbin/netstat -anv -f inet 2>/dev/null | awk '
    ($1 ~ /^tcp/ || ($1 ~ /^udp/ && $5 ~ /\.[0-9]+$/)) && $4 ~ /^100\.64\./ {
        if ($6 ~ /^(LISTEN|TIME_WAIT|CLOSED)$/) next
        n = split($5, o, ".");
        if (n < 5) next
        rem = o[1]"."o[2]"."o[3]"."o[4]":"o[n];
        who = "后台进程";
        for (i = 7; i <= NF; i++) {
            if ($i ~ /:[0-9]+$/) { w = $i; sub(/:[0-9]+$/, "", w); who = w }
        }
        print rem, who
    }' | sort -u)

# ---------- 直连路由明细 ----------
POOL=/var/run/directstatus-pool.state
DYN_N=0
[ -r "$POOL" ] && DYN_N=$(grep -c . "$POOL" 2>/dev/null)
NET_N=$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 ~ /\// {c++} END{print c+0}')
LEARNED_N=0
[ -r /var/run/directstatus-nets.state ] && LEARNED_N=$(grep -c . /var/run/directstatus-nets.state 2>/dev/null)

# ---------- 自动愈合记录 ----------
# svn-routes.sh 只把"愈合类"事件写进这个日志(补路由 / 拉直网段 / 重启应用),
# 所以这里不需要过滤, 直接倒序取最近几条就够看
HEAL_LOG=/var/log/directstatus-heal.log
HEAL_N=0
[ -r "$HEAL_LOG" ] && HEAL_N=$(grep -c . "$HEAL_LOG" 2>/dev/null)

# ---------- 国外 DNS（v10 分域解析）----------
# 引擎每 5 分钟实测一轮, 写 "<epoch> <首选DNS> <ms>"; 这里只读不测。
OV_DNS=""
OV_MS=""
OV_T=""
OV_N=0
OV_STATE=/var/run/directstatus-overseas-probe.state
[ -r "$OV_STATE" ] && read -r OV_T OV_DNS OV_MS < "$OV_STATE"
[ -d /etc/resolver ] && OV_N=$(ls /etc/resolver 2>/dev/null | grep -c .)

# ---------- 菜单栏标题 ----------
if [ "$SD" = "1" ]; then
    echo "🛡❌ 休眠被禁"
elif [ "$TUN_PENDING" -gt 0 ]; then
    echo "🛡⚠️ $TUN_PENDING"
elif [ "$TUN_UNKNOWN" -gt 0 ]; then
    echo "🛡❔ $TUN_UNKNOWN"
elif [ "$TUN_READY" -gt 0 ]; then
    echo "🛡◷ $TUN_READY"
else
    echo "🛡✅"
fi
echo "---"

# 应用延迟行预排版: 匹配 chatgpt 的永远排第一, 其余按配置顺序。
# 同时存两份: 带 ">>" 的给明细子菜单, 去掉前缀的给顶部摘要。
DNS_RANK_STATE=/var/run/directstatus-dns-rank.state
DNS_FORCE_FLAG=/tmp/directstatus-dns-force.flag
APP_CHAT=""; APP_OTHER=""
if [ -n "$APP_LAT_LIST" ]; then
    while read -r _alt _aln _ald _ali _alc _aldns _alip _altls _alnl _alsrc; do
        [ -z "$_aln" ] && continue
        case "$_alc" in 2*|3*) _alok="✓" ;; *) _alok="⚠" ;; esac
        _aldnstxt="DNS ${_aldns}ms"
        case "$_aldns" in ''|-1|*[!0-9]*) _aldnstxt="DNS 查询失败" ;; esac
        _aliptxt="IP ${_alip}ms"
        case "$_alip" in ''|-1|*[!0-9]*) _aliptxt="IP 不可达" ;; *) [ "$_alsrc" = "tls" ] && _aliptxt="IP ${_alip}ms*" ;; esac
        _alline=">>$_aln  $_aldnstxt · $_aliptxt"
        case "$_altls" in ''|-1|*[!0-9]*) ;; *) _alline="$_alline · TLS ${_altls}ms" ;; esac
        _alline="$_alline · ${_ald} → ${_ali} $_alok"
        case "$_aln $_ald" in
            *[Cc]hat[Gg]pt*|*chatgpt.com*) APP_CHAT="$APP_CHAT$_alline"$'\n' ;;
            *) APP_OTHER="$APP_OTHER$_alline"$'\n' ;;
        esac
    done <<< "$APP_LAT_LIST"
fi

# ===== 第一组: 应用延迟（ChatGPT 第一位 + 自动选最快 DNS）=====
echo "H>⚡ 应用延迟 · 自动选最快 DNS"
if [ -n "$APP_CHAT" ] || [ -n "$APP_OTHER" ]; then
    printf '%s%s' "$APP_CHAT" "$APP_OTHER" | /usr/bin/sed 's/^>>//'
else
    echo "尚无采样（引擎每 2 分钟量一次）"
fi
DNS_N=0
[ -r "$DNS_RANK_STATE" ] && DNS_N=$(/usr/bin/tail -n +2 "$DNS_RANK_STATE" 2>/dev/null | /usr/bin/grep -c .)
echo "SUB>DNS 梯队 ▸ (${DNS_N:-0} 个候选 · 自动切最低延迟)"
if [ -r "$DNS_RANK_STATE" ]; then
    # 候选多, 梯队只列前 10 个可用的(按合计升序), 其余汇总成一行, 免得子菜单刷屏
    /usr/bin/tail -n +2 "$DNS_RANK_STATE" 2>/dev/null | /usr/bin/awk -v cur="$OV_DNS" '
        NF < 2 { next }
        {
            if ($5 == "bad") { bad++; next }
            ok++
            if (ok <= 10) {
                mark = ($1 == cur) ? " ◀ 当前" : ""
                printf ">>%d. %s  DNS %dms · 握手 %dms · 合计 %dms%s\n", ok, $1, $2, $3, $2+$3, mark
            }
        }
        END {
            if (ok > 10) printf ">>… 另有 %d 个更慢的可用候选\n", ok - 10
            if (bad > 0) printf ">>已淘汰 %d 个（解析失败 / 假地址）\n", bad
            if (ok == 0) printf ">>尚无可用候选（全部解析失败）\n"
        }'
    echo ">>每 5 分钟自动实测全部候选，最低延迟者接管 ChatGPT 等境外域名"
else
    echo ">>尚无排名（引擎首轮跑完后出现）"
fi
if [ -f "$DNS_FORCE_FLAG" ]; then
    echo "⏳ 重测已排队，引擎 ≤60 秒内生效"
else
    echo "ACT>⟳ 立即测速并切换最快 DNS"$'\t'"touch $DNS_FORCE_FLAG 2>/dev/null"
fi
echo "SUB>应用延迟明细 ▸ (DNS / IP / TLS)"
if [ -n "$APP_CHAT" ] || [ -n "$APP_OTHER" ]; then
    printf '%s%s' "$APP_CHAT" "$APP_OTHER"
    echo ">>DNS=该域名实际 DNS 的真实查询耗时(不走缓存) · IP=ICMP 往返"
    echo ">>带 * 的 IP 表示该地址禁 ping，用 TLS 握手时长代替"
    echo ">>加别的 App: conf 里写 APP_LATENCY_TARGETS=\"名字=域名 ...\""
else
    echo ">>尚无采样"
fi

# ===== 第二组: 网络与 DNS =====
echo "---"
echo "H>🌐 网络与 DNS"
echo "网关 $GW · 直连路由 $ROUTES 条"
echo "国内 DNS $DNS$DNS_TAG"
if [ -n "$OV_DNS" ]; then
    echo "国外 DNS $OV_DNS · 应用延迟 ${OV_MS}ms · 覆盖 ${OV_N} 个域名"
else
    echo "国外 DNS 未启用（境外域名仍走国内 DNS）"
fi

# [v10.4] Apple 更新 CDN 直连加速: 引擎写状态文件, 这里只读并查一次实际路由
AC_STATE=/var/run/directstatus-apple-cdn.state
AC_EN=""; AC_IP=""; AC_DOMAINS=""; AC_IPS=""
if [ -r "$AC_STATE" ]; then
    AC_EN=$(sed -n 's/^enabled=//p' "$AC_STATE" | head -1)
    AC_IP=$(sed -n 's/^pin_ip=//p' "$AC_STATE" | head -1)
    AC_DOMAINS=$(sed -n 's/^domains=//p' "$AC_STATE" | head -1)
    AC_IPS=$(sed -n 's/^ips=//p' "$AC_STATE" | head -1)
fi
AC_TITLE="Apple 更新 CDN 直连 未启用"
if [ "$AC_EN" = "1" ] && [ -n "$AC_IP" ] && [ "$AC_IP" != "-" ]; then
    AC_IF=$(/sbin/route -n get "$AC_IP" 2>/dev/null | awk '/interface:/{print $2; exit}')
    if [ -n "$PHY_IFACE" ] && [ "$AC_IF" = "$PHY_IFACE" ]; then
        AC_TITLE="Apple 更新 CDN 锁定 $AC_IP ✓ 走物理直连"
    else
        AC_TITLE="Apple 更新 CDN $AC_IP ⚠ 路由未直连 ($AC_IF)"
    fi
fi
echo "SUB>$AC_TITLE ▸"
if [ "$AC_EN" != "1" ]; then
    echo ">>未开启或引擎未升级到 v10.4（升级后自动生效）"
    echo ">>开启方式: conf 里设 ENABLE_APPLE_CDN_DIRECT=1"
else
    for _d in $AC_DOMAINS; do
        echo ">>hosts 锁定 $_d → $AC_IP"
    done
    echo ">>直连节点池: $AC_IPS"
    echo ">>4 个联通快节点实测 39~67 MB/s（首选 $AC_IP 约 67 MB/s）"
    echo ">>作用: 开 VPN 时 macOS 系统更新也绕过隧道走物理宽带，且不受隧道 DNS 污染"
    echo ">>关闭: /usr/local/etc/directstatus.conf 写 ENABLE_APPLE_CDN_DIRECT=0（60 秒内自动清 hosts）"
fi
echo "休眠 $([ "$SD" = "1" ] && echo '❌ 被禁止' || echo '正常') · 服务 路由$([ "$SVC_ROUTE" = "运行中" ] && echo ✓ || echo ✗) 侦探$([ "$SVC_DOC" = "运行中" ] && echo ✓ || echo ✗)"

# ===== 第三组: 诊断入口 =====
echo "---"
echo "H>🔍 诊断"

# ---------- 国外延迟（探针 + 预热）----------
# 三段拆开的用意: 只有拆开才知道该动哪个旋钮 ——
#   DNS 大   = 这个域名没缓存，预热没命中
#   握手大   = 节点离得远，只能换节点
#   等响应大 = 服务器或回程线路慢
P_WAIT=0
P_PROBE_TITLE=""
P_TLS_TXT="—"
case "$P_CODE" in
    2*|3*)
        case "$P_TTFB" in ''|*[!0-9]*) P_TTFB=0 ;; esac
        case "$P_DNS"  in ''|*[!0-9]*) P_DNS=0 ;; esac
        # TLS 允许 -1（curl 没采到 appconnect），所以字符集里要留 "-"
        case "$P_TLS"  in ''|*[!0-9-]*) P_TLS=0 ;; esac
        P_WAIT=$((P_TTFB - P_DNS))
        [ "$P_TLS" -gt 0 ] && P_WAIT=$((P_WAIT - P_TLS))
        [ "$P_WAIT" -lt 0 ] && P_WAIT=0
        # appconnect 为 0 表示这条连接没有 TLS 阶段（或 curl 没给），别把 -1 写进菜单
        if [ "$P_TLS" -ge 0 ]; then P_TLS_TXT="${P_TLS} ms"; else P_TLS_TXT="—"; fi
        if [ "$P_TTFB" -lt 1200 ]; then
            P_PROBE_TITLE="国外延迟 ${P_TTFB} ms ✓ 正常"
        elif [ "$P_TTFB" -lt 2500 ]; then
            P_PROBE_TITLE="国外延迟 ${P_TTFB} ms · 一般"
        else
            P_PROBE_TITLE="国外延迟 ${P_TTFB} ms ⚠ 很慢（考虑换节点）"
        fi
        ;;
    0*)
        P_PROBE_TITLE="国外延迟 ⚠ 探针未通过（国外可能打不开）"
        ;;
esac
P_WHEN=""
[ -n "$P_T" ] && P_WHEN=$(/bin/date -r "$P_T" '+%H:%M:%S' 2>/dev/null)
P_STALE=0
if [ -n "$P_T" ]; then
    case "$P_T" in ''|*[!0-9]*) ;; *) [ $(( $(/bin/date +%s) - P_T )) -gt 900 ] && P_STALE=1 ;; esac
fi
P_HOST=""
if [ -n "$P_URL" ]; then
    P_HOST=${P_URL#https://}
    P_HOST=${P_HOST%%/*}
fi

echo "SUB>${P_PROBE_TITLE:-国外延迟 未采样（隧道不在或引擎未升级）} ▸"
if [ -z "$P_CODE" ]; then
    echo ">>引擎每 5 分钟探一次（204 空响应），升级到 v9.9 后这里才会有数字"
else
    case "$P_CODE" in
        2*|3*)
            echo ">>拆解 DNS ${P_DNS} ms · 握手 ${P_TLS_TXT} · 等响应 ${P_WAIT} ms"
            if [ "$P_TLS" -ge 500 ]; then
                echo ">>握手 ${P_TLS} ms ⇒ 单程约 $((P_TLS / 2)) ms，节点离得远；换香港/日本节点收益最大"
            fi
            if [ "$P_DNS" -ge 300 ]; then
                echo ">>DNS ${P_DNS} ms 偏大 ⇒ 这是「没缓存」的代价，预热没命中"
            fi
            ;;
        *)
            echo ">>探针连续失败通常是加速器节点异常，换节点即可"
            ;;
    esac
    echo ">>探针 ${P_HOST:-未知} · 采样 ${P_WHEN:-未知}$([ "$P_STALE" = "1" ] && [ -n "$P_WHEN" ] && echo ' · 已过期（引擎没在跑？）')"
fi
if [ -n "$H_T" ] && [ -n "$H_N" ]; then
    echo ">>DNS 预热 ${H_OK}/${H_N} 个域名 · 上次 ${H_MS} ms（每 2 分钟）"
    [ "${H_OK:-0}" -eq 0 ] && echo ">>⚠ 全部解析失败 —— 隧道里的 DNS 不通，国外会打不开"
else
    echo ">>DNS 预热 尚无记录（引擎 v9.9 首轮跑完后出现）"
fi
echo ">>首字节含 DNS+握手+服务器响应，代表「打开网页要等多久」"
echo ">>这是延迟不是带宽；带宽要单独测大文件下载"

echo "SUB>直连路由明细 ▸ ($ROUTES 条)"
echo ">>固定直连 · SVN 2 台 (39.107.136.84 / 115.159.209.161)"
echo ">>固定直连 · DNS 2 台 (223.5.5.5 / 119.29.29.29)"
# 网段清单来源: 有外置全量清单就显示它的段数与日期, 否则说明用的是内置那几十段
CN_FILE="/usr/local/etc/china-nets.txt"
if [ -s "$CN_FILE" ]; then
    CN_N=$(/usr/bin/grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' "$CN_FILE" 2>/dev/null || echo 0)
    CN_D=$(/usr/bin/stat -f '%Sm' -t '%m-%d' "$CN_FILE" 2>/dev/null || echo '?')
    CN_TS=$(/usr/bin/stat -f '%m' "$CN_FILE" 2>/dev/null || echo 0)
    CN_AGE=$(( ( $(/bin/date +%s) - ${CN_TS:-0} ) / 86400 ))
    CN_TAG=""
    [ "$CN_AGE" -gt 60 ] && CN_TAG=" ⚠️ $CN_AGE 天未更新"
    echo ">>网段直连 · $NET_N 个 (全量清单 $CN_N 段 · $CN_D$CN_TAG)"
else
    echo ">>网段直连 · $NET_N 个 (内置清单, 双击「安装更新」可生成全量)"
fi
echo ">>直连池 · $DYN_N 个 IP (只增不减, 7 天未出现才剔除)"
echo ">>自动收敛 · $LEARNED_N 个网段 (由隧道连接反推)"
RF_STATE=/var/run/directstatus-refresh.state
if [ -r "$RF_STATE" ]; then
    RF_T=$(sed -n 's/^ts=//p' "$RF_STATE" | head -1)
    RF_H=$(sed -n 's/^healed_apps=//p' "$RF_STATE" | head -1)
    RF_TL=$(sed -n 's/^tun_left=//p' "$RF_STATE" | head -1)
    RF_TS=$([ -n "$RF_T" ] && /bin/date -r "$RF_T" '+%H:%M:%S' 2>/dev/null || echo '?')
    echo ">>上次立即刷新 $RF_TS · 重连卡隧道应用 ${RF_H:-0} 个 · 当前隧道连接 ${RF_TL:-0} 条"
else
    echo ">>点菜单底部「立即刷新」= 立即重跑引擎/刷 DNS/应用最新配置"
fi

echo "SUB>隧道源地址连接 ▸ ($TUN_TOTAL 条)"
if [ "$TUN_TOTAL" -eq 0 ]; then
    echo ">>当前监测应用未发现隧道源地址连接"
else
    printf '%s' "$TUN_DETAIL"
    echo ">>路由待修复 $TUN_PENDING 条 · 路由已就绪 $TUN_READY 条 · 未确认 $TUN_UNKNOWN 条"
    echo ">>◷ 表示等待应用自行重连，不代表连接已迁移或通信故障"
    echo ">>修复路由无需重启应用；既有 TCP 连接保留原源地址"
fi

echo "SUB>自动愈合 ▸ ($HEAL_N 次)"
if [ "$HEAL_N" -gt 0 ]; then
    tail -6 "$HEAL_LOG" 2>/dev/null | while IFS= read -r l; do
        [ -z "$l" ] && continue
        printf '>>%s\n' "$(printf '%s' "$l" | cut -c1-76)"
    done
    echo ">>在访达中打开愈合日志"
else
    echo ">>(没有任何愈合记录 —— 一直全绿)"
fi

echo "SUB>待机侦探记录 ▸"
if [ -r "$DOCLOG" ]; then
    # 只取"事件行"([YYYY-MM-DD ...] 开头), 跳过每分钟写一遍的完整快照, 否则菜单被刷屏
    EVENTS=$(grep -E '^\[20[0-9][0-9]-' "$DOCLOG" 2>/dev/null | tail -8)
    if [ -n "$EVENTS" ]; then
        printf '%s\n' "$EVENTS" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null | while IFS= read -r l; do
            [ -z "$l" ] && continue
            printf '>>%s\n' "$(printf '%s' "$l" | cut -c1-70)"
        done
    else
        echo ">>(今日无异常事件)"
    fi
    echo ">>在访达中打开日志"
else
    echo ">>(暂无记录)"
fi
echo "---"

# 版本号: Swift 端拼成 "DirectStatus 1.2 (3) · 引擎 v9.1", 固定在菜单最底部
echo "VER>引擎 $ENGINE_V"
