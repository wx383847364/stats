//
//  reader.swift
//  DirectStatus
//
//  每 3 秒采样一次（单次全量进程遍历实测仅约 1ms CPU 时间）：
//  1) 读取 DirectStatus 引擎的状态文件（国外延迟三段拆解、DNS 预热、引擎版本）
//  2) 卡顿侦探：监测 WindowServer 合成负载、高 CPU 进程和内存压力，记录卡顿前后 Top 进程
//

import Foundation
import Kit
import Darwin

internal class DSReader: Reader<DSStatus> {
    private let sampleQueue = DispatchQueue(label: "eu.exelban.Stats.DirectStatus.monitor", qos: .utility)
    private let scriptQueue = DispatchQueue(label: "eu.exelban.Stats.DirectStatus.script", qos: .utility)
    private let lock = NSLock()

    private var menuSnapshot = DSMenuSnapshot()
    private var scriptInFlight = false
    private var lastScriptAttempt: Date = .distantPast
    private var refreshingNetwork = false

    private var prevCPUTimes: [pid_t: UInt64] = [:]
    private var prevWallTime: Date? = nil
    private var events: [StutterEvent] = []
    private var lastEventAt: Date = Date.distantPast
    private var lastReasonCategory: String = ""

    private var windowServerCPU: Double = 0
    private var topNow: [ProcessLoad] = []
    private var pressureLevel: Int = 1
    private var swapUsedMB: Int = 0
    private var wsStreak: Int = 0
    private var cpuStreak: Int = 0
    private var pressureStreak: Int = 0

    // 阈值：在设置页可配置
    // WindowServer CPU 超过此值记一次（默认 60%）
    private var wsThreshold: Double {
        Double(Store.shared.int(key: "directstatus_wsThreshold", defaultValue: 60))
    }
    private var processThreshold: Double {
        Double(Store.shared.int(key: "directstatus_cpuThreshold", defaultValue: 150))
    }

    private var historyURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Stats", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("directstatus-stutter-events.json")
    }

    public override func setup() {
        self.defaultInterval = 3
        self.interval = 3
        self.loadEvents()
        self.requestScriptSample(force: true)
    }

    public override func read() {
        self.sampleQueue.async { [weak self] in
            self?.performSample()
        }
        self.requestScriptSample(force: false)
    }

    public func readNow() {
        self.sampleQueue.async { [weak self] in
            self?.performSample()
        }
        self.requestScriptSample(force: true)
    }

    // MARK: - status.sh 全量菜单脚本调度（默认 20 秒一轮，单次约 1s 且全程在后台）

    public func requestScriptSample(force: Bool) {
        self.lock.lock()
        if self.scriptInFlight || (!force && Date().timeIntervalSince(self.lastScriptAttempt) < 20) {
            self.lock.unlock()
            return
        }
        self.scriptInFlight = true
        self.lastScriptAttempt = Date()
        self.lock.unlock()

        self.scriptQueue.async { [weak self] in
            let snapshot = DSStatusScript.run()
            guard let self else { return }
            self.lock.lock()
            self.menuSnapshot = snapshot
            self.scriptInFlight = false
            let status = self.buildStatusLocked(probe: self.readProbeState(), preheat: self.readPreheatText(), engine: self.readEngineVersion())
            self.lock.unlock()
            self.deliver(status)
        }
    }

    // 原版菜单底部的「立即刷新」：touch flag 触发 root 守护立即重跑 + 清 DNS 缓存 + 6s/16s 回读
    public func refreshNetworkEnvironment() {
        self.lock.lock()
        self.refreshingNetwork = true
        let currentStatus = self.buildStatusLocked(probe: self.readProbeState(), preheat: self.readPreheatText(), engine: self.readEngineVersion())
        self.lock.unlock()
        self.deliver(currentStatus)

        self.scriptQueue.async { [weak self] in
            DSStatusScript.refreshNetworkEnvironmentNow()
            self?.requestScriptSample(force: true)
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.requestScriptSample(force: true)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 16) { [weak self] in
            self?.requestScriptSample(force: true)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 18) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.refreshingNetwork = false
            self.lock.unlock()
            self.requestScriptSample(force: true)
        }
    }

    // 原版 ACT> 动作：执行 shell 命令，6 秒后重新读取脚本结果
    public func runActionCommand(_ command: String) {
        DSStatusScript.runShellCommand(command)
        self.scriptQueue.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.requestScriptSample(force: true)
        }
    }

    public func snapshot() -> DSStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.buildStatus(probe: self.readProbeState(), preheat: self.readPreheatText(), engine: self.readEngineVersion())
    }

    public func clearStutterHistory() {
        self.lock.lock()
        self.events = []
        self.lastEventAt = .distantPast
        self.saveEventsLocked()
        self.lock.unlock()
    }

    // MARK: - 主采样流程

    private func performSample() {
        // 1. 进程 CPU 采样
        let rawSample = self.sampleProcesses()
        let now = Date()

        self.lock.lock()
        if let prevWall = self.prevWallTime, let prevMap = self.prevCPUTimes.isEmpty ? nil : self.prevCPUTimes {
            let dt = now.timeIntervalSince(prevWall)
            if dt > 0.3 && dt < 30 {
                self.evaluateLoads(current: rawSample, prev: prevMap, wallDelta: dt, now: now)
            }
        }
        self.prevCPUTimes = rawSample
        self.prevWallTime = now
        let status = self.buildStatusLocked(probe: self.readProbeState(), preheat: self.readPreheatText(), engine: self.readEngineVersion())
        self.lock.unlock()

        self.deliver(status)
    }

    private func sampleProcesses() -> [pid_t: UInt64] {
        var result: [pid_t: UInt64] = [:]
        let bytesNeeded = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytesNeeded > 0 else { return result }

        let count = Int(bytesNeeded) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: count)
        let actual = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(count * MemoryLayout<pid_t>.size))
        let n = min(count, Int(actual) / MemoryLayout<pid_t>.size)

        let raw = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
        defer { raw.deallocate() }
        let typed = raw.assumingMemoryBound(to: rusage_info_t?.self)

        for i in 0..<n {
            let pid = pids[i]
            guard pid > 0 else { continue }
            if proc_pid_rusage(pid, RUSAGE_INFO_V2, typed) == 0 {
                let v2 = raw.load(as: rusage_info_v2.self)
                result[pid] = v2.ri_user_time + v2.ri_system_time
            }
        }

        // 系统压力与 Swap（极轻量 sysctl）
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        let swMB = Int(swap.xsu_used) / 1024 / 1024

        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)
        let pLevel = Int(level)

        self.lock.lock()
        self.swapUsedMB = swMB
        self.pressureLevel = pLevel
        self.lock.unlock()

        return result
    }

    // 避免基类 callback() 把包含 30 条历史事件的 JSON 每 3 秒写入 LevelDB 并广播 SystemStats IPC
    private func deliver(_ status: DSStatus) {
        self.value = status
        self.callbackHandler(status)
    }

    // 必须在 lock 保护内调用
    private func evaluateLoads(current: [pid_t: UInt64], prev: [pid_t: UInt64], wallDelta: Double, now: Date) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var byName: [String: Double] = [:]
        var bestPidByName: [String: pid_t] = [:]
        var bestSingleCPUByName: [String: Double] = [:]
        var wsCPU: Double = 0

        for (pid, cpuNS) in current {
            guard pid != selfPID else { continue }
            guard let prevNS = prev[pid] else { continue }
            var nameBuf = [CChar](repeating: 0, count: 64)
            proc_name(pid, &nameBuf, 64)
            let name = String(cString: nameBuf)
            let pct = max(0, Double(cpuNS - prevNS) / (wallDelta * 1_000_000_000.0) * 100.0)
            if name == "WindowServer" {
                wsCPU += pct
            }
            byName[name, default: 0] += pct
            if pct >= (bestSingleCPUByName[name] ?? -1) {
                bestSingleCPUByName[name] = pct
                bestPidByName[name] = pid
            }
        }

        self.windowServerCPU = wsCPU

        let sorted = byName
            .filter { $0.key != "WindowServer" && $0.key != "kernel_task" }
            .map { ProcessLoad(name: $0.key, cpu: $0.value, pid: bestPidByName[$0.key].map { Int($0) }) }
            .sorted { $0.cpu > $1.cpu }
        self.topNow = Array(sorted.prefix(5))

        // 内存压力统计（排除 kernel_task 干扰）
        if self.pressureLevel >= 4 {
            self.pressureStreak += 1
        } else {
            self.pressureStreak = 0
        }

        // 触发判定
        let monitorOn = Store.shared.bool(key: "directstatus_stutterMonitor", defaultValue: true)
        guard monitorOn else {
            self.wsStreak = 0
            self.cpuStreak = 0
            return
        }

        self.wsStreak = wsCPU >= self.wsThreshold ? self.wsStreak + 1 : 0
        let topCPU = sorted.first?.cpu ?? 0
        self.cpuStreak = topCPU >= self.processThreshold ? self.cpuStreak + 1 : 0

        var category = ""
        var reason = ""
        if self.wsStreak >= 1 {
            category = "WindowServer"
            reason = String(format: "WindowServer 合成高负载 %.0f%%", wsCPU)
        } else if self.cpuStreak >= 2, let top = sorted.first {
            category = "CPU"
            reason = String(format: "进程高占用：%@ %.0f%%", top.name, top.cpu)
        } else if self.pressureStreak >= 2 {
            category = "Memory"
            reason = String(format: "内存压力临界（Swap 已用 %d MB）", self.swapUsedMB)
        }

        guard !category.isEmpty else { return }

        // 60 秒同类合并，避免刷屏
        var topList: [ProcessLoad] = []
        if wsCPU >= self.wsThreshold {
            topList.append(ProcessLoad(name: "WindowServer", cpu: wsCPU))
        }
        topList.append(contentsOf: sorted.prefix(4))
        let mergedTop = topList.prefix(5).map { $0 }

        if now.timeIntervalSince(self.lastEventAt) < 60, self.lastReasonCategory == category, !self.events.isEmpty {
            var ev = self.events[0]
            ev.duration = now.timeIntervalSince(ev.timestamp)
            ev.reason = reason
            ev.topProcesses = mergedTop
            ev.memoryPressureLevel = self.pressureLevel
            ev.swapUsedMB = self.swapUsedMB
            self.events[0] = ev
        } else {
            let ev = StutterEvent(
                timestamp: now,
                duration: 3.0,
                reason: reason,
                topProcesses: mergedTop,
                memoryPressureLevel: self.pressureLevel,
                swapUsedMB: self.swapUsedMB
            )
            self.events.insert(ev, at: 0)
            if self.events.count > 30 {
                self.events = Array(self.events.prefix(30))
            }
            self.lastEventAt = now
            self.lastReasonCategory = category
        }
        self.saveEventsLocked()
    }

    private func buildStatus(probe: ProbeState, preheat: String, engine: String) -> DSStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.buildStatusLocked(probe: probe, preheat: preheat, engine: engine)
    }

    private func buildStatusLocked(probe: ProbeState, preheat: String, engine: String) -> DSStatus {
        var s = DSStatus()
        s.probe = probe
        s.preheatRaw = self.readPreheatRaw()
        s.preheatText = preheat
        s.engineVersion = engine
        s.stutterEvents = self.events
        s.stutterMonitorEnabled = Store.shared.bool(key: "directstatus_stutterMonitor", defaultValue: true)
        s.windowServerCPU = self.windowServerCPU
        s.topProcessesNow = self.topNow
        s.memoryPressureLevel = self.pressureLevel
        s.swapUsedMB = self.swapUsedMB
        s.menuSnapshot = self.menuSnapshot
        s.refreshingNetwork = self.refreshingNetwork
        return s
    }

    // MARK: - 持久化

    private func loadEvents() {
        guard let data = try? Data(contentsOf: self.historyURL) else { return }
        if let decoded = try? JSONDecoder().decode([StutterEvent].self, from: data) {
            self.events = decoded
            self.lastEventAt = decoded.first?.timestamp ?? .distantPast
        }
    }

    private func saveEventsLocked() {
        if let data = try? JSONEncoder().encode(self.events) {
            try? data.write(to: self.historyURL, options: .atomic)
        }
    }

    // MARK: - DirectStatus 状态文件解析（对应 status.sh 的文件格式）

    private func readProbeState() -> ProbeState {
        var p = ProbeState()
        guard let text = try? String(contentsOfFile: "/var/run/directstatus-probe.state", encoding: .utf8) else {
            return p
        }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count >= 5, let epoch = TimeInterval(parts[0]) else { return p }
        p.timestamp = epoch
        p.code = parts[1]
        p.dnsMs = Double(parts[2]) ?? -1
        p.tlsMs = Double(parts[3]) ?? -1
        p.ttfbMs = Double(parts[4]) ?? -1
        p.url = parts.count > 5 ? parts[5] : ""
        p.valid = true
        return p
    }

    private func readPreheatRaw() -> String {
        (try? String(contentsOfFile: "/var/run/directstatus-preheat.state", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func readPreheatText() -> String {
        let raw = self.readPreheatRaw()
        guard !raw.isEmpty else { return "n/a" }
        let parts = raw.split(separator: " ")
        guard parts.count >= 4, let epoch = TimeInterval(String(parts[0])) else { return "n/a" }
        let age = Int(Date().timeIntervalSince1970 - epoch)
        if age > 900 { return "\(parts[1])/\(parts[2]) · 过期" }
        return "\(parts[1])/\(parts[2]) · \(parts[3])ms"
    }

    private func readEngineVersion() -> String {
        guard FileManager.default.fileExists(atPath: "/usr/local/bin/svn-routes.sh") else {
            return "未安装路由引擎"
        }
        guard let fh = FileHandle(forReadingAtPath: "/usr/local/bin/svn-routes.sh") else { return "未知" }
        let data = fh.readData(ofLength: 1024)
        try? fh.close()
        guard let head = String(data: data, encoding: .utf8) else { return "未知" }
        for line in head.components(separatedBy: "\n").prefix(5) where line.contains("v") {
            if let range = line.range(of: "v[0-9]+\\.[0-9]+", options: .regularExpression) {
                return String(line[range])
            }
        }
        return "已安装"
    }
}
