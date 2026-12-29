#!/bin/bash
# ============================================================
# sleep-doctor —— 待机侦探
# 用途：查明"合盖后不待机"的元凶
#
#   sleep-doctor.sh check    立即体检并打印报告(手动运行)
#   sleep-doctor.sh watch    快照模式(由 LaunchDaemon 每 60 秒调用)
#   sleep-doctor.sh report   查看历史记录(合盖时谁在阻止休眠)
#
# 原理：读取系统电源断言(kIOPMAssertion)，在合盖瞬间快照所有
#       仍持有"阻止系统休眠"的进程，连进程名/持有时长/断言描述一起记录。
# ============================================================

LOG=/var/log/sleep-doctor.log
STATE=/var/run/sleep-doctor.state
# 非 root 运行时回退到 /tmp，便于手动测试
[ -w /var/log ] || LOG=/tmp/sleep-doctor.log
[ -w /var/run ] || STATE=/tmp/sleep-doctor.state

# ---------- 工具函数 ----------

lid_state() {  # 输出 yes / no / unknown
    local s
    s=$(/usr/sbin/ioreg -r -k AppleClamshellState -d 4 2>/dev/null | grep -m1 -o '"AppleClamshellState" = [A-Za-z]*' | awk '{print $3}')
    case "$s" in
        Yes) echo "yes" ;;
        No)  echo "no" ;;
        *)   echo "unknown" ;;
    esac
}

sleep_disabled() {
    /usr/bin/pmset -g 2>/dev/null | awk '/SleepDisabled/{print $2; exit}'
}

power_source() {  # 输出 ac / battery / unknown
    local s
    s=$(/usr/bin/pmset -g batt 2>/dev/null | head -1)
    case "$s" in
        *"AC Power"*)      echo "ac" ;;
        *"Battery Power"*) echo "battery" ;;
        *)                 echo "unknown" ;;
    esac
}

# 解析断言：输出 pid|进程名|持有时长|断言类型|描述
# 只保留会阻止"系统"休眠的类型；纯显示器类断言(屏保)单独标注
blockers_raw() {
    /usr/bin/pmset -g assertions 2>/dev/null | sed -n \
      's/^   pid \([0-9]*\)(\([^)]*\)): \[\([^]]*\)\] \([0-9:]*\) \([A-Za-z]*\) named: "\(.*\)"/\1|\2|\4|\5|\6/p'
}

# 取可执行文件完整路径(比 pmset 里的进程名更准)
resolve_path() {
    local pid=$1 p
    p=$(/bin/ps -p "$pid" -o comm= 2>/dev/null | head -1)
    if [ -z "$p" ]; then
        # ps 不可用时改用 lsof 取可执行文件
        p=$(/usr/sbin/lsof -p "$pid" -a -d txt -Fn 2>/dev/null | grep '^n' | head -1 | cut -c2-)
    fi
    [ -n "$p" ] && echo "$p" || echo "unknown"
}

# 是否系统自带守护进程(通常是瞬时行为, 不算用户元凶)
is_system_daemon() {
    case "$1" in
        /System/*|/usr/libexec/*|/usr/sbin/*) return 0 ;;
        *) return 1 ;;
    esac
}

# 分类：system=阻止系统休眠；display=仅阻止屏幕休眠
classify() {
    case "$1" in
        PreventUserIdleSystemSleep|PreventSystemSleep|NoIdleSleepAssertion) echo "system" ;;
        PreventUserIdleDisplaySleep|InternalPreventDisplaySleep|NoDisplaySleepAssertion) echo "display" ;;
        UserIsActive|BackgroundTask|ApplePushServiceTask|NetworkClientActive) echo "noise" ;;
        *) echo "other" ;;
    esac
}

# 是否系统自身常规行为(不算元凶)
is_benign() {
    case "$1" in
        *"Powerd - Prevent sleep while display is on"*) return 0 ;;
        *"com.apple.powermanagement.delayDisplayOff"*) return 0 ;;
        *"com.apple.powermanagement.lidopen"*) return 0 ;;
        *"queue.tickle"*) return 0 ;;
        *"com.apple.BTStack"*) return 0 ;;
        *) return 1 ;;
    esac
}

# 采集当前"阻止系统休眠"的进程（每行：进程名|pid|时长|类型|描述|路径）
collect_system_blockers() {
    blockers_raw | while IFS='|' read -r pid name dur type desc; do
        [ -z "$pid" ] && continue
        [ "$(classify "$type")" = "system" ] || continue
        is_benign "$desc" && continue
        local path
        path=$(resolve_path "$pid")
        echo "$name|$pid|$dur|$type|$desc|$path"
    done
}

# 全量快照文本(供 check 与 watch 共用)
full_snapshot() {
    local lid sd pwr n_user
    lid=$(lid_state); sd=$(sleep_disabled); pwr=$(power_source)
    n_user=$(collect_system_blockers | while IFS='|' read -r name pid dur type desc path; do
            is_system_daemon "$path" || echo "$name"
        done | wc -l | tr -d ' ')
    echo "合盖状态: $lid | 电源: $pwr | SleepDisabled: ${sd:-未知}"
    # 「应睡未睡」判定: 合盖 + 电池 = 本应立即待机
    if [ "$lid" = "yes" ] && [ "$pwr" = "battery" ]; then
        if [ "${sd:-0}" = "1" ]; then
            echo "!! 应睡未睡: 合盖+电池 且系统休眠被禁用"
        elif [ "$n_user" -gt 0 ]; then
            echo "!! 应睡未睡: 合盖+电池 且有 $n_user 个应用阻止休眠"
        else
            echo "   此刻无阻断项 —— 若合盖后仍长时间不睡，需进一步查系统层"
        fi
    fi
    echo
    echo "[用户应用 —— 真正的元凶候选]"
    local found=0
    while IFS='|' read -r name pid dur type desc path; do
        [ -z "$pid" ] && continue
        is_system_daemon "$path" && continue
        found=1
        echo "  - $name (PID $pid) 已持有 $dur"
        echo "      类型: $type"
        echo "      描述: $desc"
        echo "      程序: $path"
    done < <(collect_system_blockers)
    [ "$found" = 0 ] && echo "  (无)"

    echo
    echo "[系统守护进程(多为瞬时行为，一般可忽略；但后台更新类会真的拖延休眠)]"
    local sfound=0
    while IFS='|' read -r name pid dur type desc path; do
        [ -z "$pid" ] && continue
        is_system_daemon "$path" || continue
        sfound=1
        echo "  - $name (PID $pid) 已持有 $dur  [$desc]"
    done < <(collect_system_blockers)
    [ "$sfound" = 0 ] && echo "  (无)"

    echo
    echo "[仅阻止屏幕休眠/系统常规行为(参考, 通常不是元凶)]"
    blockers_raw | while IFS='|' read -r pid name dur type desc; do
        [ -z "$pid" ] && continue
        cls=$(classify "$type")
        [ "$cls" = "display" ] || [ "$cls" = "noise" ] || continue
        is_benign "$desc" && echo "  - $name: $desc (系统常规, 已忽略)" && continue
        echo "  - $name (PID $pid) $type 已持有 $dur"
    done

    echo
    echo "[计划唤醒事件]"
    /usr/bin/pmset -g sched 2>/dev/null | sed -n '2,8p' | sed 's/^/  /'
}

# ---------- check ----------
do_check() {
    echo "=============== 待机体检 $(date '+%Y-%m-%d %H:%M:%S') ==============="
    full_snapshot
    echo
    local n
    n=$(collect_system_blockers | while IFS='|' read -r name pid dur type desc path; do
            is_system_daemon "$path" || echo "$name"
        done | wc -l | tr -d ' ')
    echo "=============== 结论 ==============="
    if [ "$(sleep_disabled)" = "1" ]; then
        echo "❌ 系统休眠被全局禁用 (SleepDisabled=1) —— 合盖不会待机"
        echo "   修复: sudo pmset -a disablesleep 0"
    elif [ "$n" -gt 0 ]; then
        echo "⚠️  有 $n 个用户应用正在阻止系统休眠 —— 合盖不会待机"
        echo "   退出上述应用即可恢复"
    else
        echo "✅ 没有用户应用阻止休眠 —— 合盖应能正常待机"
        echo "   若合盖仍不睡，检查: 外接显示器、蓝牙设备、系统后台任务、计划唤醒事件"
    fi
    echo "   锁屏延迟: $(/usr/sbin/sysadminctl -screenLock status 2>&1 | grep -o 'delay is .*')"
}

# ---------- watch ----------
do_watch() {
    local lid sd now prev_lid sig prev_sig
    lid=$(lid_state); sd=$(sleep_disabled); now=$(date '+%Y-%m-%d %H:%M:%S'); pwr=$(power_source)
    prev_lid=$(awk -F= '/^lid=/{print $2}' "$STATE" 2>/dev/null)
    prev_sig=$(awk -F= '/^sig=/{print $2}' "$STATE" 2>/dev/null)
    prev_pwr=$(awk -F= '/^pwr=/{print $2}' "$STATE" 2>/dev/null)

    sig=$(collect_system_blockers | awk -F'|' '{printf "%s(%s) ", $1, $2}' | sed 's/ $//')

    local should_log=0 reason=""

    # 1) 合盖瞬间：无论有没有元凶都记录一次
    if [ "$lid" = "yes" ] && [ "$prev_lid" != "yes" ]; then
        should_log=1; reason="合盖事件"
    fi
    # 2) 电源切换(插拔电源)：电池/AC 切换是"该睡不睡"的高发时点
    if [ -n "$prev_pwr" ] && [ "$pwr" != "unknown" ] && [ "$pwr" != "$prev_pwr" ]; then
        should_log=1; reason="电源切换: $prev_pwr → $pwr"
    fi
    # 3) 合盖期间元凶名单发生变化：记录
    if [ "$lid" = "yes" ] && [ -n "$sig" ] && [ "$sig" != "$prev_sig" ]; then
        should_log=1; reason="合盖期间元凶变化"
    fi
    # 4) SleepDisabled 被打开：记录(抓"谁在偷偷改电源设置")
    if [ "$sd" = "1" ] && [ "$prev_sig" != "SleepDisabled=1" ]; then
        should_log=1; reason="SleepDisabled 被设为 1"
    fi

    if [ "$should_log" = "1" ] && [ "$lid" != "unknown" ]; then
        {
            echo "───────────────────────────────────────────"
            echo "[$now] $reason"
            full_snapshot
        } >> "$LOG"
    fi

    {
        echo "lid=$lid"
        echo "pwr=$pwr"
        if [ "$sd" = "1" ]; then echo "sig=SleepDisabled=1"; else echo "sig=$sig"; fi
    } > "$STATE" 2>/dev/null
    exit 0
}

# ---------- report ----------
do_report() {
    if [ ! -f "$LOG" ]; then
        echo "暂无记录。合盖后再运行本命令即可看到当时是谁在阻止休眠。"
        exit 0
    fi
    echo "===== 待机侦探历史记录(最近 60 行) ====="
    tail -60 "$LOG"
    echo
    echo "===== 元凶统计(出现次数最多的进程) ====="
    grep -E "^  - " "$LOG" | sed 's/ (PID.*//;s/^  - //' | sort | uniq -c | sort -rn | head -10
}

case "$1" in
    check)  do_check ;;
    watch)  do_watch ;;
    report) do_report ;;
    *) echo "用法: $0 {check|watch|report}"; exit 1 ;;
esac
