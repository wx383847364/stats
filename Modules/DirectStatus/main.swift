//
//  main.swift
//  DirectStatus
//
//  DirectStatus × Stats 原生状态模块
//  展示 DirectStatus 网络/DNS 状态，并内置后台「卡顿侦探」记录系统卡顿元凶。
//

import Foundation
import Cocoa
import Kit

public struct ProcessLoad: Codable {
    public var name: String
    public var cpu: Double
    public var pid: Int?

    public init(name: String, cpu: Double, pid: Int? = nil) {
        self.name = name
        self.cpu = cpu
        self.pid = pid
    }
}

public struct StutterEvent: Codable {
    public var id: String
    public var timestamp: Date
    public var duration: Double
    public var reason: String
    public var topProcesses: [ProcessLoad]
    public var memoryPressureLevel: Int
    public var swapUsedMB: Int

    public init(id: String = UUID().uuidString, timestamp: Date = Date(), duration: Double, reason: String, topProcesses: [ProcessLoad], memoryPressureLevel: Int, swapUsedMB: Int) {
        self.id = id
        self.timestamp = timestamp
        self.duration = duration
        self.reason = reason
        self.topProcesses = topProcesses
        self.memoryPressureLevel = memoryPressureLevel
        self.swapUsedMB = swapUsedMB
    }
}

public struct ProbeState: Codable {
    public init() {}
    public var timestamp: TimeInterval = 0
    public var code: String = ""
    public var dnsMs: Double = -1
    public var tlsMs: Double = -1
    public var ttfbMs: Double = -1
    public var url: String = ""
    public var valid: Bool = false
}

public struct DSStatus: Codable {
    public var id: String = UUID().uuidString
    public var enabled: Bool = true

    public var probe: ProbeState = ProbeState()
    public var preheatRaw: String = ""
    public var preheatText: String = "n/a"
    public var engineVersion: String = "未安装"
    public var stutterEvents: [StutterEvent] = []
    public var stutterMonitorEnabled: Bool = true
    public var windowServerCPU: Double = 0
    public var topProcessesNow: [ProcessLoad] = []
    public var memoryPressureLevel: Int = 1
    public var swapUsedMB: Int = 0
    public var lastInstantHTTPSMs: Double? = nil
    public var menuSnapshot: DSMenuSnapshot = DSMenuSnapshot()
    public var refreshingNetwork: Bool = false

    public init() {}
}

public class DirectStatus: Module {
    // 供「网络」Preview 等其它原生页面共享同一个后台 Reader 与采样结果（避免重复跑 status.sh / 进程采样）
    public static weak var shared: DirectStatus? = nil
    public static let statusDidUpdateNotification = Notification.Name("eu.exelban.Stats.DirectStatus.statusDidUpdate")

    public let popupView: Popup
    private let settingsView: Settings
    private var reader: DSReader?
    public let chartHistory = LineChartData(capacity: 180)
    public private(set) var latestStatus: DSStatus = DSStatus()

    public init() {
        self.popupView = Popup(.directstatus, history: self.chartHistory)
        self.settingsView = Settings(.directstatus)

        super.init(
            moduleType: .directstatus,
            popup: self.popupView,
            settings: self.settingsView
        )
        DirectStatus.shared = self
        guard self.available else { return }

        self.reader = DSReader(.directstatus) { [weak self] value in
            self?.callback(value)
        }

        self.settingsView.callback = { [weak self] in
            guard let self, let reader = self.reader else { return }
            reader.readNow()
        }

        self.popupView.onRefresh = { [weak self] in
            guard let self, let reader = self.reader else { return }
            reader.readNow()
        }
        self.popupView.onRefreshNetwork = { [weak self] in
            guard let self, let reader = self.reader else { return }
            reader.refreshNetworkEnvironment()
        }
        self.popupView.onRunAction = { [weak self] cmd in
            guard let self, let reader = self.reader else { return }
            reader.runActionCommand(cmd)
        }
        self.popupView.onMeasureHTTPS = { [weak self] in
            self?.measureHTTPSNow()
        }
        self.popupView.onClearStutter = { [weak self] in
            self?.reader?.clearStutterHistory()
            if let snap = self?.reader?.snapshot() {
                self?.popupView.callback(snap)
            }
        }

        self.setReaders([self.reader])
        self.retireLegacyDirectStatusOnceIfNeeded()
    }

    // 合并后不再让旧版 DirectStatus.app 与 Stats 模块同时占位菜单栏（保留旧 App 本体可随时回退）
    private func retireLegacyDirectStatusOnceIfNeeded() {
        guard Store.shared.bool(key: "directstatus_retireLegacyApp", defaultValue: true) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            let running = NSWorkspace.shared.runningApplications.filter {
                $0.bundleURL?.lastPathComponent == "DirectStatus.app"
            }
            for app in running {
                app.terminate()
            }
        }
    }

    private func callback(_ value: DSStatus?) {
        guard let value else { return }

        // 无论弹窗是否打开，持续累积延迟曲线数据（180 点 × 3s ≈ 9 分钟）
        let p = value.probe
        if p.valid && (p.code.hasPrefix("2") || p.code.hasPrefix("3")) && p.ttfbMs >= 0 {
            self.chartHistory.append(DoubleValue(p.ttfbMs, at: Date()))
        }

        DispatchQueue.main.async {
            var merged = value
            if merged.lastInstantHTTPSMs == nil {
                merged.lastInstantHTTPSMs = self.latestStatus.lastInstantHTTPSMs
            }
            self.latestStatus = merged
            self.popupView.callback(merged)

            // 菜单栏：合并原 DirectStatus 盾牌状态（🛡✅/🛡⚠️N/🛡◷N/🛡❌）与国外延迟
            let okCode = value.probe.code.hasPrefix("2") || value.probe.code.hasPrefix("3")
            let latencyText: String
            if !value.probe.valid {
                latencyText = "—"
            } else if okCode {
                latencyText = self.formatLatencyShort(value.probe.ttfbMs)
            } else {
                latencyText = "断"
            }
            let showLatency = Store.shared.bool(key: "directstatus_menubarShowLatency", defaultValue: true)
            let text = showLatency ? "\(value.menuSnapshot.compactShield) \(latencyText)" : value.menuSnapshot.shieldTitle
            let widgetList = [Stack_t(key: "DS", value: text, label: "DirectStatus")]
            self.menuBar.widgets.filter { $0.isActive }.forEach { w in
                switch w.item {
                case let widget as StackWidget:
                    widget.setValues(widgetList)
                default:
                    break
                }
            }

            NotificationCenter.default.post(name: DirectStatus.statusDidUpdateNotification, object: self)
        }
    }

    // MARK: - 供 Preview 面板与弹窗共用的公开动作

    public func refreshNow() {
        self.reader?.readNow()
    }

    public func refreshNetwork() {
        self.reader?.refreshNetworkEnvironment()
        if let snap = self.reader?.snapshot() {
            self.callback(snap)
        }
    }

    public func runAction(_ command: String) {
        self.reader?.runActionCommand(command)
    }

    public func clearStutterEvents() {
        self.reader?.clearStutterHistory()
        if let snap = self.reader?.snapshot() {
            self.callback(snap)
        }
    }

    public static func openFullCheckReport() {
        let checkCmd = "bash /usr/local/bin/sleep-doctor.sh check"
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = [
            "-e", "tell application \"Terminal\" to do script \"\(checkCmd)\"",
            "-e", "tell application \"Terminal\" to activate"
        ]
        try? osa.run()
    }

    public static func revealHealLog() {
        let path = "/var/log/directstatus-heal.log"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-R", path]
        try? p.run()
    }

    public static func openSleepLog() {
        let logPath = "/var/log/sleep-doctor.log"
        let tmpLog = "/tmp/sleep-doctor.log"
        let target = FileManager.default.isReadableFile(atPath: logPath) ? logPath : tmpLog
        let reveal = Process()
        reveal.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        reveal.arguments = ["-R", target]
        try? reveal.run()
        let textEdit = Process()
        textEdit.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        textEdit.arguments = ["-a", "TextEdit", target]
        try? textEdit.run()
    }

    private func formatLatencyShort(_ ms: Double) -> String {
        if ms >= 1000 {
            return String(format: "%.2fs", ms / 1000.0)
        }
        return String(format: "%.0fms", ms)
    }

    public func measureHTTPSNow() {
        guard let url = URL(string: "https://www.gstatic.com/generate_204") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let start = Date()
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let ms = Date().timeIntervalSince(start) * 1000.0
            DispatchQueue.main.async {
                guard let self else { return }
                let ok = error == nil && (response as? HTTPURLResponse).map { $0.statusCode < 400 } ?? false
                self.latestStatus.lastInstantHTTPSMs = ok ? ms : -1
                self.popupView.setInstantHTTPS(ok ? ms : nil)
                self.settingsView.setInstantHTTPS(ok ? ms : nil)
                NotificationCenter.default.post(name: DirectStatus.statusDidUpdateNotification, object: self)
            }
        }.resume()
    }
}
