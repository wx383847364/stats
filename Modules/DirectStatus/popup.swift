//
//  popup.swift
//  DirectStatus
//
//  完全使用 Stats Kit 原生弹窗组件（与 RAM / Network 模块一致）：
//  Dashboard(PieChartView + PopupDashboardDetailsRow)、LineChartView、
//  SeparatorView + PopupButton、popupRow(LabelField + ValueField)、ProcessesView。
//

import Cocoa
import Kit

public class Popup: PopupWrapper {
    private let cache = PopupCache<DSStatus>()
    private let history: LineChartData

    // Dashboard
    private var preheatCircle: PieChartView?
    private var latencyDashField: NSTextField?
    private var statusDashField: NSTextField?
    private var pressureDashField: NSTextField?

    // 网络详情
    private var statusField: ValueField?
    private var ttfbField: ValueField?
    private var dnsField: ValueField?
    private var tlsField: ValueField?
    private var waitField: ValueField?
    private var preheatField: ValueField?
    private var engineField: ValueField?
    private var instantRow: NSView?
    private var instantField: ValueField?

    // 卡顿侦探
    private var monitorField: ValueField?
    private var wsField: ValueField?
    private var swapField: ValueField?
    private var processes: ProcessesView?

    // 最近卡顿记录容器
    private var eventsStack: NSStackView?

    public var onRefresh: (() -> Void)?
    public var onMeasureHTTPS: (() -> Void)?
    public var onClearStutter: (() -> Void)?

    private let processRowCount = 5

    public init(_ module: ModuleType, history: LineChartData) {
        self.history = history
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))

        self.orientation = .vertical
        self.distribution = .fill
        self.spacing = 0
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadContent() {
        self.addSection(self.initDashboard())
        self.addSection(self.initChart())
        self.addSection(self.initDetails())
        self.addSection(self.initStutterMonitor())
        self.addSection(self.initProcesses())
        self.addSection(self.initEvents())

        self.resizeToFitContent()
    }

    public override func unloadContent() {
        self.preheatCircle = nil
        self.latencyDashField = nil
        self.statusDashField = nil
        self.pressureDashField = nil
        self.statusField = nil
        self.ttfbField = nil
        self.dnsField = nil
        self.tlsField = nil
        self.waitField = nil
        self.preheatField = nil
        self.engineField = nil
        self.instantRow = nil
        self.instantField = nil
        self.monitorField = nil
        self.wsField = nil
        self.swapField = nil
        self.processes = nil
        self.eventsStack = nil
    }

    public override func appear() {
        self.replay(self.cache, render: self.render)
        self.chartRefresh()
        self.onRefresh?()
    }

    public override func disappear() {
        self.processes?.setLock(false)
    }

    // MARK: - Views

    private func initDashboard() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: Constants.Popup.dashboardHeight))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        view.orientation = .horizontal
        view.distribution = .fillEqually
        view.spacing = Constants.Popup.margins
        view.edgeInsets = .init(top: Constants.Popup.margins, left: Constants.Popup.margins, bottom: Constants.Popup.margins, right: Constants.Popup.margins)

        let circle = PieChartView(drawValue: true, lineWidth: 10)
        circle.toolTip = "DNS 预热命中率"
        self.preheatCircle = circle

        let details = NSStackView()
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = Constants.Popup.spacing * 2

        let latency = PopupDashboardDetailsRow(
            icon: "globe",
            title: "国外首字节延迟",
            dafaultValue: "n/a"
        )
        self.latencyDashField = latency.valueView

        let status = PopupDashboardDetailsRow(
            icon: "checkmark.circle",
            title: "网络状态",
            dafaultValue: "n/a"
        )
        self.statusDashField = status.valueView

        let pressure = PopupDashboardDetailsRow(
            icon: "memorychip",
            title: "内存压力",
            dafaultValue: "n/a"
        )
        self.pressureDashField = pressure.valueView

        details.addArrangedSubview(latency)
        details.addArrangedSubview(status)
        details.addArrangedSubview(pressure)

        view.addArrangedSubview(circle)
        view.addArrangedSubview(details)

        return view
    }

    private func initChart() -> NSView {
        let chartHeight: CGFloat = 90 + Constants.Popup.separatorHeight
        let view = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: chartHeight))
        view.heightAnchor.constraint(equalToConstant: chartHeight).isActive = true

        let separator = separatorView("延迟历史 (ms)", origin: NSPoint(x: 0, y: chartHeight - Constants.Popup.separatorHeight), width: self.frame.width)
        let chartFrame = NSRect(x: 1, y: 0, width: view.frame.width - 2, height: separator.frame.origin.y)
        let chart = LineChartView(
            frame: chartFrame,
            suffix: " ms",
            color: .controlAccentColor,
            scale: .none,
            fixedScale: 1,
            history: self.history
        )

        view.addSubview(separator)
        view.addSubview(chart)
        self.chartView = chart

        return view
    }

    private var chartView: LineChartView?

    private func makeSmallButton(_ title: String, action: Selector, tip: String? = nil) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = .systemFont(ofSize: 11)
        btn.toolTip = tip
        return btn
    }

    private func initDetails() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        view.orientation = .vertical
        view.spacing = 0

        view.addArrangedSubview(SeparatorView(
            label: "网络与 DNS",
            button: PopupButton(toolTip: "立即刷新", icon: "arrow.clockwise") { [weak self] in
                self?.onRefresh?()
            }
        ))

        self.statusField = popupRow(view, title: "网络状态:", value: "—").1
        self.ttfbField = popupRow(view, title: "首字节延迟 (TTFB):", value: "n/a").1
        self.dnsField = popupRow(view, title: "DNS 解析:", value: "n/a").1
        self.tlsField = popupRow(view, title: "TLS 握手:", value: "n/a").1
        self.waitField = popupRow(view, title: "服务器响应:", value: "n/a").1
        self.preheatField = popupRow(view, title: "DNS 预热:", value: "n/a").1
        self.engineField = popupRow(view, title: "路由引擎:", value: "n/a").1

        let instant = popupRow(view, title: "即时实测:", value: "")
        self.instantField = instant.1
        self.instantRow = instant.2
        instant.2.isHidden = true

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 5, right: 0)
        buttons.addArrangedSubview(self.makeSmallButton("实测 204 延迟", action: #selector(self.measureClicked)))
        buttons.addArrangedSubview(self.makeSmallButton("完整体检报告", action: #selector(self.reportClicked), tip: "在终端运行 sleep-doctor.sh check"))
        view.addArrangedSubview(buttons)

        return view
    }

    private func initStutterMonitor() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        view.orientation = .vertical
        view.spacing = 0

        view.addArrangedSubview(SeparatorView(
            label: "卡顿侦探",
            button: PopupButton(toolTip: "清空卡顿记录", icon: "trash") { [weak self] in
                self?.onClearStutter?()
            }
        ))

        self.monitorField = popupRow(view, title: "后台监控:", value: "—").1
        self.wsField = popupRow(view, title: "WindowServer:", value: "n/a").1
        self.swapField = popupRow(view, title: "SWAP:", value: "n/a").1

        return view
    }

    private func initProcesses() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        view.orientation = .vertical
        view.spacing = 0

        view.addArrangedSubview(SeparatorView(label: "当前进程 CPU 排行"))

        let container = ProcessesView(
            frame: NSRect(x: 0, y: 0, width: self.frame.width, height: CGFloat(self.processRowCount) * 22),
            values: [("Usage", nil)],
            n: self.processRowCount
        )
        self.processes = container
        view.addArrangedSubview(container)

        return view
    }

    private func initEvents() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 0))
        view.orientation = .vertical
        view.spacing = 0

        view.addArrangedSubview(SeparatorView(label: "最近卡顿记录"))

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 0
        self.eventsStack = stack
        view.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true

        return view
    }

    // MARK: - Updates

    public func callback(_ status: DSStatus) {
        self.apply(status, to: self.cache, render: self.render)
    }

    public func setInstantHTTPS(_ ms: Double?) {
        guard self.contentLoaded else { return }
        DispatchQueue.main.async {
            self.instantRow?.isHidden = false
            if let ms {
                self.instantField?.stringValue = String(format: "%.0f ms", ms)
            } else {
                self.instantField?.stringValue = "超时 / 不可达"
            }
            self.resizeToFitContent()
        }
    }

    private func chartRefresh() {
        DispatchQueue.main.async {
            self.chartView?.historyUpdated()
            self.chartView?.display()
        }
    }

    private func render(_ status: DSStatus) {
        let p = status.probe
        let now = Date().timeIntervalSince1970
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")
        let stale = p.valid && (now - p.timestamp) > 900

        // Dashboard
        var preheatRatio: Double = 0
        let hp = status.preheatParts
        if hp.total > 0 {
            preheatRatio = Double(hp.ok) / Double(hp.total)
        }
        self.preheatCircle?.setValue(preheatRatio)
        self.preheatCircle?.setNonActiveSegmentColor(.lightGray)
        self.preheatCircle?.display()
        self.preheatCircle?.toolTip = "DNS 预热命中率: \(Int(preheatRatio * 100))%"

        self.latencyDashField?.stringValue = (p.valid && okCode) ? String(format: "%.0f ms", p.ttfbMs) : "n/a"
        self.statusDashField?.stringValue = self.probeStateText(status)
        self.pressureDashField?.stringValue = self.pressureText(status.memoryPressureLevel)

        // 网络详情
        self.statusField?.stringValue = self.probeStateText(status)
        if p.valid && okCode {
            let dns = max(0, p.dnsMs)
            let tlsText = p.tlsMs >= 0 ? String(format: "%.0f ms", p.tlsMs) : "—"
            let tlsVal = p.tlsMs > 0 ? p.tlsMs : 0
            let wait = max(0, p.ttfbMs - dns - tlsVal)
            self.ttfbField?.stringValue = String(format: "%.0f ms", p.ttfbMs)
            self.dnsField?.stringValue = String(format: "%.0f ms", dns)
            self.tlsField?.stringValue = tlsText
            self.waitField?.stringValue = String(format: "%.0f ms", wait)
        } else {
            self.ttfbField?.stringValue = "n/a"
            self.dnsField?.stringValue = "n/a"
            self.tlsField?.stringValue = "n/a"
            self.waitField?.stringValue = "n/a"
        }

        if p.valid {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            let timeStr = formatter.string(from: Date(timeIntervalSince1970: p.timestamp))
            self.engineField?.stringValue = "\(status.engineVersion) · \(timeStr)" + (stale ? " (已过期)" : "")
        } else {
            self.engineField?.stringValue = status.engineVersion
        }
        self.preheatField?.stringValue = status.preheatText

        // 卡顿侦探
        self.monitorField?.stringValue = status.stutterMonitorEnabled ? "运行中 (3s)" : "已暂停"
        self.wsField?.stringValue = String(format: "%.0f%%", status.windowServerCPU)
        self.swapField?.stringValue = "\(status.swapUsedMB) MB"

        // 当前进程榜
        if let procView = self.processes {
            let topList = Array(status.topProcessesNow.prefix(self.processRowCount))
            for i in 0..<self.processRowCount {
                if i < topList.count {
                    let item = topList[i]
                    let tp = TopProcess(pid: item.pid ?? 0, name: item.name, usage: item.cpu)
                    procView.set(i, tp, ["\(Int(item.cpu))%"])
                } else {
                    procView.set(i, nil, [])
                }
            }
        }

        // 最近卡顿记录（纯原生行，无卡片）
        if let stack = self.eventsStack {
            stack.arrangedSubviews.forEach {
                stack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            if status.stutterEvents.isEmpty {
                self.appendEventRow(stack, title: "历史记录:", value: "暂未捕获到卡顿", dim: true)
            } else {
                let formatter = DateFormatter()
                formatter.dateFormat = "HH:mm:ss"
                for event in status.stutterEvents.prefix(5) {
                    self.appendEventRow(stack, title: formatter.string(from: event.timestamp), value: event.shortCulprit, dim: false, tip: event.reason)

                    let sub = LabelField(event.detailLine)
                    sub.font = NSFont.systemFont(ofSize: 10)
                    sub.textColor = .secondaryLabelColor
                    let subRow = NSStackView()
                    subRow.orientation = .horizontal
                    subRow.addArrangedSubview(sub)
                    subRow.heightAnchor.constraint(equalToConstant: 17).isActive = true
                    stack.addArrangedSubview(subRow)
                    subRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    subRow.setContentCompressionResistancePriority(.required, for: .vertical)
                }
            }
        }

        self.chartRefresh()
        self.resizeToFitContent()
    }

    private func appendEventRow(_ stack: NSStackView, title: String, value: String, dim: Bool, tip: String? = nil) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        let l = LabelField(title)
        let v = ValueField(value)
        if dim { v.textColor = .secondaryLabelColor }
        v.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(l)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(v)
        row.heightAnchor.constraint(equalToConstant: 22).isActive = true
        row.toolTip = tip
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        row.setContentCompressionResistancePriority(.required, for: .vertical)
    }

    private func probeStateText(_ status: DSStatus) -> String {
        let p = status.probe
        if !p.valid { return "未采样" }
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")
        if okCode {
            if p.ttfbMs < 1200 { return "✓ 正常" }
            if p.ttfbMs < 2500 { return "· 一般" }
            return "⚠ 很慢"
        }
        return "⚠ 探针未通过"
    }

    private func pressureText(_ level: Int) -> String {
        switch level {
        case 1, 2: return "正常"
        case 3: return "偏紧"
        default: return "临界 (\(level))"
        }
    }

    // MARK: - Actions

    @objc private func refreshClicked() {
        self.onRefresh?()
    }

    @objc private func measureClicked() {
        self.instantRow?.isHidden = false
        self.instantField?.stringValue = "测试中…"
        self.resizeToFitContent()
        self.onMeasureHTTPS?()
    }

    @objc private func clearStutterClicked() {
        self.onClearStutter?()
    }

    @objc private func reportClicked() {
        let checkCmd = "bash /usr/local/bin/sleep-doctor.sh check"
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = [
            "-e", "tell application \"Terminal\" to do script \"\(checkCmd)\"",
            "-e", "tell application \"Terminal\" to activate"
        ]
        try? osa.run()
    }
}

// MARK: - 状态展示辅助

extension DSStatus {
    var preheatParts: (ok: Int, total: Int) {
        let parts = self.preheatRaw.split(separator: " ")
        guard parts.count >= 3 else { return (0, 0) }
        return (Int(parts[1]) ?? 0, Int(parts[2]) ?? 0)
    }
}

extension StutterEvent {
    var shortCulprit: String {
        guard let first = self.topProcesses.first else { return self.reason }
        return String(format: "%@ %.0f%%", first.name, first.cpu)
    }

    var detailLine: String {
        let others = self.topProcesses.dropFirst().prefix(2).map { String(format: "%@ %.0f%%", $0.name, $0.cpu) }.joined(separator: " · ")
        if others.isEmpty {
            return String(format: "持续约 %.0f 秒 · Swap %d MB", max(3, self.duration), self.swapUsedMB)
        }
        return String(format: "持续约 %.0f 秒 · %@ · Swap %d MB", max(3, self.duration), others, self.swapUsedMB)
    }
}
