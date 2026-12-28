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

    public init(name: String, cpu: Double) {
        self.name = name
        self.cpu = cpu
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
    public var preheatText: String = "未预热"
    public var engineVersion: String = "未安装"
    public var stutterEvents: [StutterEvent] = []
    public var stutterMonitorEnabled: Bool = true
    public var windowServerCPU: Double = 0
    public var topProcessesNow: [ProcessLoad] = []
    public var memoryPressureLevel: Int = 1
    public var swapUsedMB: Int = 0
    public var lastInstantHTTPSMs: Double? = nil

    public init() {}
}

public class DirectStatus: Module {
    private let popupView: Popup
    private let settingsView: Settings
    private var reader: DSReader?

    public init() {
        self.popupView = Popup(.directstatus)
        self.settingsView = Settings(.directstatus)

        super.init(
            moduleType: .directstatus,
            popup: self.popupView,
            settings: self.settingsView
        )
        guard self.available else { return }

        self.reader = DSReader(.directstatus) { [weak self] value in
            self?.callback(value)
        }

        self.settingsView.callback = { [weak self] in
            guard let self, let reader = self.reader else { return }
            reader.readNow()
            self.popupView.callback(reader.snapshot())
        }

        // 自定义卡顿检测参数同步给 popup 按钮动作
        self.popupView.onRefresh = { [weak self] in
            guard let self, let reader = self.reader else { return }
            reader.readNow()
            self.popupView.callback(reader.snapshot())
        }
        self.popupView.onMeasureHTTPS = { [weak self] in
            self?.measureHTTPSNow()
        }
        self.popupView.onClearStutter = { [weak self] in
            self?.reader?.clearStutterHistory()
            self?.popupView.callback(self?.reader?.snapshot() ?? DSStatus())
        }

        self.setReaders([self.reader])
    }

    private func callback(_ value: DSStatus?) {
        guard let value else { return }
        DispatchQueue.main.async {
            self.popupView.callback(value)

            // 菜单栏小组件：平时显示国外延迟，若最近 5 分钟内有卡顿记录则带提示标记
            let recentStutter = value.stutterEvents.first.map { Date().timeIntervalSince($0.timestamp) < 300 } ?? false
            var text = value.probe.valid && value.probe.code != "000" && value.probe.ttfbMs >= 0
                ? self.formatLatencyShort(value.probe.ttfbMs)
                : "—"
            if !value.probe.valid {
                text = "未采样"
            } else if value.probe.code == "000" {
                text = "探针断"
            }
            if recentStutter {
                text = "⚠ " + text
            }
            let widgetList = [Stack_t(key: "DS", value: text, label: "国外延迟")]
            self.menuBar.widgets.filter { $0.isActive }.forEach { w in
                switch w.item {
                case let widget as StackWidget:
                    widget.setValues(widgetList)
                default:
                    break
                }
            }
        }
    }

    private func formatLatencyShort(_ ms: Double) -> String {
        if ms >= 1000 {
            return String(format: "%.2fs", ms / 1000.0)
        }
        return String(format: "%.0fms", ms)
    }

    private func measureHTTPSNow() {
        guard let url = URL(string: "https://www.gstatic.com/generate_204") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let start = Date()
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let ms = Date().timeIntervalSince(start) * 1000.0
            DispatchQueue.main.async {
                guard let self else { return }
                let ok = error == nil && response != nil
                self.popupView.setInstantHTTPS(ok ? ms : nil)
                self.settingsView.setInstantHTTPS(ok ? ms : nil)
            }
        }.resume()
    }
}
