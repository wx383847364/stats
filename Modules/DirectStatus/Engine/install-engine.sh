#!/bin/bash
# install-engine.sh —— 由 Stats 的 DirectStatus 模块「安装/更新后台引擎」按钮调用(需 root)
# 源文件全部来自 DirectStatus.framework/Resources 内置副本; 仅安装 root 守护进程运行必需的系统副本。
# 设计原则: 快(约 3 秒, 不跑 dig 巡检)、幂等(内容一致不重载守护)、不动用户 conf、不写 ~/Library。
set -u

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
ENGINE_DST=/usr/local/bin/svn-routes.sh
SLEEP_DST=/usr/local/bin/sleep-doctor.sh
ROUTE_LABEL=com.bruce.svn-routes
SLEEP_LABEL=com.bruce.sleep-doctor
ROUTE_PLIST=/Library/LaunchDaemons/${ROUTE_LABEL}.plist
SLEEP_PLIST=/Library/LaunchDaemons/${SLEEP_LABEL}.plist
CONF=/usr/local/etc/directstatus.conf
NETS_FILE=/usr/local/etc/china-nets.txt

[ "$(id -u)" -eq 0 ] || { echo "ERROR: 需要 root 权限运行"; exit 1; }

changed=0

install_if_diff() {
    # $1=src $2=dst $3=mode
    [ -f "$1" ] || { echo "ERROR: 内置文件缺失 $1"; exit 1; }
    if [ ! -f "$2" ] || ! /usr/bin/cmp -s "$1" "$2"; then
        /usr/bin/install -m "$3" -o root -g wheel "$1" "$2" || exit 1
        changed=1
    fi
}

mkdir -p /usr/local/bin /usr/local/etc

# 1. 安装脚本与 plist
install_if_diff "$SRC_DIR/svn-routes.sh" "$ENGINE_DST" 755
install_if_diff "$SRC_DIR/sleep-doctor.sh" "$SLEEP_DST" 755
plist_changed=0
if [ ! -f "$ROUTE_PLIST" ] || ! /usr/bin/cmp -s "$SRC_DIR/com.bruce.svn-routes.plist" "$ROUTE_PLIST"; then
    /usr/bin/install -m 644 -o root -g wheel "$SRC_DIR/com.bruce.svn-routes.plist" "$ROUTE_PLIST" || exit 1
    plist_changed=1
fi
if [ ! -f "$SLEEP_PLIST" ] || ! /usr/bin/cmp -s "$SRC_DIR/com.bruce.sleep-doctor.plist" "$SLEEP_PLIST"; then
    /usr/bin/install -m 644 -o root -g wheel "$SRC_DIR/com.bruce.sleep-doctor.plist" "$SLEEP_PLIST" || exit 1
    /bin/launchctl bootout "system/${SLEEP_LABEL}" >/dev/null 2>&1 || true
    /bin/sleep 1
    /bin/launchctl bootstrap system "$SLEEP_PLIST" >/dev/null 2>&1 || true
fi

# 2. 默认配置与网段表(仅首次不存在时写入, 绝不覆盖用户配置)
if [ ! -f "$CONF" ]; then
    cat > "$CONF" <<'CONFEOF'
# DirectStatus 直连路由配置(由 Stats DirectStatus 模块维护后台引擎)
# 常用可调项(取消注释即可覆盖引擎默认值):
# ENABLE_APPLE_CDN_DIRECT=1
# APPLE_CDN_IPS="221.195.4.41 60.9.0.84 218.12.78.91 218.12.78.92"
# DYNAMIC_APPS="ToDesk|WeChat|红果"
# AUTO_RESTART=1
CONFEOF
    chmod 644 "$CONF"
    changed=1
fi
if [ ! -f "$NETS_FILE" ] && [ -f "$SRC_DIR/china-nets.txt" ]; then
    /usr/bin/install -m 644 -o root -g wheel "$SRC_DIR/china-nets.txt" "$NETS_FILE" || exit 1
    changed=1
fi

# 3. 路由引擎守护: plist 变更必须 bootout+bootstrap; 未变更则 kickstart 跑最新脚本
rm -f /var/run/directstatus-heal.state 2>/dev/null || true
if [ "$plist_changed" = "1" ]; then
    /bin/launchctl bootout "system/${ROUTE_LABEL}" >/dev/null 2>&1 || true
    /bin/sleep 1
    if /bin/launchctl bootstrap system "$ROUTE_PLIST" >/dev/null 2>&1; then
        echo "route_daemon=bootstrapped"
    else
        echo "ERROR: 路由守护 bootstrap 失败"
        exit 1
    fi
elif /bin/launchctl print "system/${ROUTE_LABEL}" >/dev/null 2>&1; then
    /bin/launchctl kickstart -k "system/${ROUTE_LABEL}" >/dev/null 2>&1 || true
else
    /bin/launchctl bootstrap system "$ROUTE_PLIST" >/dev/null 2>&1 || exit 1
    echo "route_daemon=bootstrap_first"
fi

# sleep-doctor 守护若未加载则兜底拉起
if ! /bin/launchctl print "system/${SLEEP_LABEL}" >/dev/null 2>&1; then
    /bin/launchctl bootstrap system "$SLEEP_PLIST" >/dev/null 2>&1 || true
fi

# 4. 立即跑一轮引擎让配置与状态生效
/bin/bash "$ENGINE_DST" >/dev/null 2>&1 || true

src_ver=$(/usr/bin/sed -n '2p' "$ENGINE_DST" 2>/dev/null | /usr/bin/grep -oE 'v[0-9]+(\.[0-9]+)*' | /usr/bin/head -1)
echo "engine_version=${src_ver:-未知}"
echo "changed=$changed"
echo "OK"
exit 0
