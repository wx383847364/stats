//
//  popup.swift
//  DirectStatus
//
//  完全使用 Stats Kit 原生弹窗组件：
//  Dashboard(PieChartView + PopupDashboardDetailsRow)、LineChartView、
//  SeparatorView + PopupButton、popupRow(LabelField + ValueField)、ProcessesView。
//  原 DirectStatus 的 SUB> 子菜单映射为原生可折叠行（记忆展开状态），ACT> 映射为原生小按钮。
//

import Cocoa
import Kit

public class Popup: PopupWrapper {
    private let cache = PopupCache<DSStatus>()
    private let history: LineChartData

    // Dashboard
    private var preheatCircle: PieChartView?
    private var routeDashField: NSTextField?
    private var latencyDashField: NSTextField?
    private var pressureDashField: NSTextField?

    // 动态分组容器（由 status.sh 驱动，内容变化时才重建）
    private var appMenuStack: NSStackView?
    private var networkMenuStack: NSStackView?
    private var diagMenuStack: NSStackView?

    // 网络区固定尾部（不随重建销毁）
    private var networkRefreshButton: NSButton?
    private var instantRow: NSView?
    private var instantField: ValueField?

    // 卡顿侦探
    private var monitorField: ValueField?
    private var wsField: ValueField?
    private var swapField: ValueField?
    private var processes: ProcessesView?
    private var eventsStack: NSStackView?

    // 底部版本行
    private var versionButton: NSButton?

    public var onRefresh: (() -> Void)?
    public var onRefreshNetwork: (() -> Void)?
    public var onRunAction: ((String) -> Void)?
    public var onMeasureHTTPS: (() -> Void)?
    public var onClearStutter: (() -> Void)?

    private var expandedCache: [String: Bool] = [:]
    private var menuRevision = 0
    private var lastMenuSignature = ""
    private var lastEventsSignature = ""
    private var lastStatus: DSStatus? = nil
    private var instantText: String? = nil

    private let processRowCount = 5
    private let contentWidth: CGFloat = Constants.Popup.width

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
        self.addSection(self.initAppSection())
        self.addSection(self.initNetworkSection())
        self.addSection(self.initStutterMonitor())
        self.addSection(self.initProcesses())
        self.addSection(self.initEvents())
        self.addSection(self.initDiagnostics())
        self.addSection(self.initFooter())

        self.resizeToFitContent()
    }

    public override func unloadContent() {
        self.preheatCircle = nil
        self.routeDashField = nil
        self.latencyDashField = nil
        self.pressureDashField = nil
        self.appMenuStack = nil
        self.networkMenuStack = nil
        self.diagMenuStack = nil
        self.networkRefreshButton = nil
        self.instantRow = nil
        self.instantField = nil
        self.monitorField = nil
        self.wsField = nil
        self.swapField = nil
        self.processes = nil
        self.eventsStack = nil
        self.versionButton = nil
        self.lastMenuSignature = ""
        self.lastEventsSignature = ""
    }

    public override func appear() {
        self.replay(self.cache, render: self.render)
        self.chartRefresh()
        self.onRefresh?()
    }

    public override func disappear() {
        self.processes?.setLock(false)
    }

    // MARK: - 原生分区视图

    private func makeStack() -> NSStackView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: 0))
        view.orientation = .vertical
        view.alignment = .leading
        view.distribution = .fill
        view.spacing = 0
        return view
    }

    private func initDashboard() -> NSView {
        let view = NSStackView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: Constants.Popup.dashboardHeight))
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

        let route = PopupDashboardDetailsRow(icon: "shield.lefthalf.filled", title: "直连与路由", dafaultValue: "n/a")
        self.routeDashField = route.valueView
        let latency = PopupDashboardDetailsRow(icon: "globe", title: "国外首字节", dafaultValue: "n/a")
        self.latencyDashField = latency.valueView
        let pressure = PopupDashboardDetailsRow(icon: "memorychip", title: "内存压力", dafaultValue: "n/a")
        self.pressureDashField = pressure.valueView

        details.addArrangedSubview(route)
        details.addArrangedSubview(latency)
        details.addArrangedSubview(pressure)

        view.addArrangedSubview(circle)
        view.addArrangedSubview(details)
        return view
    }

    private func initChart() -> NSView {
        let chartHeight: CGFloat = 90 + Constants.Popup.separatorHeight
        let view = NSView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: chartHeight))
        view.heightAnchor.constraint(equalToConstant: chartHeight).isActive = true

        let separator = separatorView("延迟历史 (ms)", origin: NSPoint(x: 0, y: chartHeight - Constants.Popup.separatorHeight), width: self.contentWidth)
        let chartFrame = NSRect(x: 1, y: 0, width: self.contentWidth - 2, height: separator.frame.origin.y)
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

    private func initAppSection() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(
            label: "应用延迟与 DNS",
            button: PopupButton(toolTip: "重新读取状态脚本", icon: "arrow.clockwise") { [weak self] in
                self?.onRefresh?()
            }
        ))
        let stack = self.makeStack()
        view.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        self.appMenuStack = stack
        return view
    }

    private func initNetworkSection() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(
            label: "网络与直连路由",
            button: PopupButton(toolTip: "立即刷新网络环境（root 重跑路由引擎、清 DNS 缓存）", icon: "arrow.triangle.2.circlepath") { [weak self] in
                self?.onRefreshNetwork?()
            }
        ))

        let stack = self.makeStack()
        view.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        self.networkMenuStack = stack

        // 固定尾部：立即刷新网络按钮 + 即时测速结果行
        let refreshBtn = self.makeSmallButton(
            "立即刷新网络环境",
            action: #selector(self.networkRefreshClicked),
            tip: "立即以 root 重跑路由引擎：刷新路由、DNS 缓存、hosts 锁定并应用最新配置，重连卡在隧道里的应用"
        )
        self.networkRefreshButton = refreshBtn
        view.addArrangedSubview(self.makeButtonRow(buttons: [refreshBtn]))

        let instant = popupRow(view, title: "即时实测:", value: "")
        self.instantField = instant.1
        self.instantRow = instant.2
        instant.1.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        instant.2.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        instant.2.isHidden = true

        return view
    }

    private func initStutterMonitor() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(
            label: "卡顿侦探",
            button: PopupButton(toolTip: "清空卡顿记录", icon: "trash") { [weak self] in
                self?.onClearStutter?()
            }
        ))

        self.monitorField = self.addValueRow(to: view, label: "后台监控:", value: "—")
        self.wsField = self.addValueRow(to: view, label: "WindowServer:", value: "n/a")
        self.swapField = self.addValueRow(to: view, label: "SWAP:", value: "n/a")
        return view
    }

    private func initProcesses() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(label: "当前进程 CPU 排行"))

        let container = ProcessesView(
            frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: CGFloat(self.processRowCount) * 22),
            values: [("Usage", nil)],
            n: self.processRowCount
        )
        self.processes = container
        view.addArrangedSubview(container)
        container.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        return view
    }

    private func initEvents() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(label: "最近卡顿记录"))
        let stack = self.makeStack()
        view.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        self.eventsStack = stack
        return view
    }

    private func initDiagnostics() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(SeparatorView(label: "诊断与日志"))
        let stack = self.makeStack()
        view.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        self.diagMenuStack = stack
        return view
    }

    private func initFooter() -> NSView {
        let view = self.makeStack()
        view.addArrangedSubview(self.makeButtonRow(buttons: [
            self.makeSmallButton("实测 204 延迟", action: #selector(self.measureClicked), tip: "即时测试 generate_204 往返延迟"),
            self.makeSmallButton("完整体检报告", action: #selector(self.reportClicked), tip: "在终端运行 sleep-doctor.sh check 查看完整诊断")
        ]))

        let versionBtn = NSButton(title: "", target: self, action: #selector(self.copyVersionClicked))
        versionBtn.isBordered = false
        versionBtn.alignment = .left
        versionBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        versionBtn.contentTintColor = .secondaryLabelColor
        versionBtn.toolTip = "点击复制完整版本与系统信息（方便报障直接粘贴）"
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: 26))
        versionBtn.frame = NSRect(x: 0, y: 3, width: self.contentWidth, height: 20)
        wrapper.addSubview(versionBtn)
        wrapper.heightAnchor.constraint(equalToConstant: 26).isActive = true
        view.addArrangedSubview(wrapper)
        wrapper.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        self.versionButton = versionBtn
        return view
    }

    // MARK: - 基础行构造工具（固定宽度约束，杜绝重叠）

    @discardableResult
    private func addValueRow(to stack: NSStackView, label: String, value: String, size: CGFloat = 12, tip: String? = nil) -> ValueField {
        let r = popupRow(stack, title: label, value: value)
        r.1.font = NSFont.systemFont(ofSize: size, weight: .medium)
        r.1.cell?.truncatesLastVisibleLine = true
        r.1.cell?.lineBreakMode = .byTruncatingTail
        r.0.cell?.lineBreakMode = .byTruncatingTail
        r.2.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        r.2.heightAnchor.constraint(equalToConstant: 22).isActive = true
        r.2.toolTip = tip ?? value
        return r.1
    }

    // 左对齐 11pt 次要色单行注释（紧贴上方主行，展示拆分指标；由 AutoLayout 决定高度）
    private func addSubNoteRow(to stack: NSStackView, text: String, tip: String? = nil) {
        let field = LabelField(frame: .zero, text, size: 11)
        field.textColor = .secondaryLabelColor
        field.toolTip = tip ?? text
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.addArrangedSubview(field)
        field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    // 左对齐 11pt 自动折行说明/日志行（直接放进 StackView，按 preferredMaxLayoutWidth 自适应真实高度）
    private func addNoteRow(to stack: NSStackView, text: String, maxLines: Int = 3, tip: String? = nil) {
        let maxWidth = self.contentWidth
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = NSFont.systemFont(ofSize: 11)
        field.textColor = .secondaryLabelColor
        field.alignment = .left
        field.isEditable = false
        field.isSelectable = true
        field.drawsBackground = false
        field.isBezeled = false
        field.preferredMaxLayoutWidth = maxWidth
        field.maximumNumberOfLines = maxLines
        field.lineBreakMode = .byWordWrapping
        field.toolTip = tip ?? text
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.addArrangedSubview(field)
        field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.setCustomSpacing(4, after: field)
    }

    private func makeSmallButton(_ title: String, action: Selector, tip: String? = nil, command: String? = nil) -> NSButton {
        if let command {
            let btn = DSCommandButton(title: title, target: self, action: action)
            btn.command = command
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = NSFont.systemFont(ofSize: 11)
            btn.toolTip = tip
            return btn
        }
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11)
        btn.toolTip = tip
        return btn
    }

    @discardableResult
    private func makeButtonRow(buttons: [NSButton]) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        for btn in buttons {
            row.addArrangedSubview(btn)
        }
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: 32))
        row.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor)
        ])
        wrapper.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return wrapper
    }

    // MARK: - 数据渲染

    public func callback(_ status: DSStatus) {
        self.apply(status, to: self.cache, render: self.render)
    }

    public func setInstantHTTPS(_ ms: Double?) {
        DispatchQueue.main.async {
            let text: String
            if let ms {
                text = String(format: "%.0f ms", ms)
            } else {
                text = "超时 / 不可达"
            }
            self.instantText = text
            if self.contentLoaded {
                self.instantRow?.isHidden = false
                self.instantField?.stringValue = text
                self.resizeToFitContent()
            }
        }
    }

    private func chartRefresh() {
        DispatchQueue.main.async {
            self.chartView?.historyUpdated()
            self.chartView?.display()
        }
    }

    private func clearStack(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }

    private func isExpanded(_ key: String) -> Bool {
        if let cached = self.expandedCache[key] { return cached }
        let val = Store.shared.bool(key: key, defaultValue: false)
        self.expandedCache[key] = val
        return val
    }

    private func toggleSub(_ key: String) {
        let next = !self.isExpanded(key)
        self.expandedCache[key] = next
        Store.shared.set(key: key, value: next)
        self.menuRevision += 1
        if let s = self.lastStatus {
            self.render(s)
        }
    }

    private func render(_ status: DSStatus) {
        self.lastStatus = status
        let p = status.probe
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")

        // 1. Dashboard 圆环与三行摘要
        var preheatRatio: Double = 0
        let hp = status.preheatParts
        if hp.total > 0 {
            preheatRatio = Double(hp.ok) / Double(hp.total)
        }
        self.preheatCircle?.setValue(preheatRatio)
        self.preheatCircle?.setNonActiveSegmentColor(.lightGray)
        self.preheatCircle?.display()
        self.preheatCircle?.toolTip = "DNS 预热命中率: \(Int(preheatRatio * 100))%（\(hp.ok)/\(hp.total)）"

        self.routeDashField?.stringValue = self.routeStatusText(status.menuSnapshot.shieldTitle)
        self.latencyDashField?.stringValue = (p.valid && okCode) ? String(format: "%.0f ms", p.ttfbMs) : (p.code == "000" ? "未通过" : "n/a")
        self.pressureDashField?.stringValue = self.pressureText(status.memoryPressureLevel)

        // 2. 卡顿侦探固定行 + 进程榜
        self.monitorField?.stringValue = status.stutterMonitorEnabled ? "运行中 (3s)" : "已暂停"
        self.wsField?.stringValue = String(format: "%.0f%%", status.windowServerCPU)
        self.swapField?.stringValue = "\(status.swapUsedMB) MB"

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

        self.renderStutterEvents(status.stutterEvents)
        self.renderDynamicMenu(status)

        // 底部版本行（非复制提示态时刷新文案）
        if self.versionButton?.title != "已复制版本信息 ✓" {
            let engine = status.menuSnapshot.engineText.isEmpty ? "引擎 未检测" : status.menuSnapshot.engineText
            self.setVersionButtonText("DirectStatus · \(engine)")
        }

        self.chartRefresh()
        self.resizeToFitContent()
    }

    private func setVersionButtonText(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        self.versionButton?.attributedTitle = NSAttributedString(string: text, attributes: attrs)
    }

    private func renderStutterEvents(_ events: [StutterEvent]) {
        guard let stack = self.eventsStack else { return }
        var sig = "\(events.count)"
        if let first = events.first {
            sig += "-\(first.id)-\(first.duration)-\(first.reason)"
        }
        guard sig != self.lastEventsSignature else { return }
        self.lastEventsSignature = sig

        self.clearStack(stack)
        if events.isEmpty {
            let r = self.addValueRow(to: stack, label: "历史记录:", value: "暂未捕获到卡顿")
            r.textColor = .secondaryLabelColor
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            for event in events.prefix(4) {
                self.addValueRow(to: stack, label: formatter.string(from: event.timestamp), value: event.shortCulprit, tip: event.reason)
                let others = event.topProcesses.dropFirst().prefix(2).map { String(format: "%@ %.0f%%", $0.name, $0.cpu) }.joined(separator: ", ")
                let subText = others.isEmpty ? "Swap \(event.swapUsedMB) MB" : others
                self.addSubNoteRow(to: stack, text: String(format: "持续 %.0fs · %@", max(3, event.duration), subText), tip: event.detailLine)
            }
        }
    }

    // 渲染由 status.sh 协议驱动的主功能分组
    private func renderDynamicMenu(_ status: DSStatus) {
        let sig = "\(status.menuSnapshot.updatedAt)|\(status.menuSnapshot.available)|\(status.probe.code)|\(Int(status.probe.ttfbMs))|\(self.menuRevision)|\(self.instantText ?? "")"
        guard sig != self.lastMenuSignature else { return }
        self.lastMenuSignature = sig

        guard let appStack = self.appMenuStack, let netStack = self.networkMenuStack, let diagStack = self.diagMenuStack else { return }
        self.clearStack(appStack)
        self.clearStack(netStack)
        self.clearStack(diagStack)

        let snap = status.menuSnapshot
        self.networkRefreshButton?.title = status.refreshingNetwork ? "正在刷新网络环境…" : "立即刷新网络环境"
        self.networkRefreshButton?.isEnabled = !status.refreshingNetwork

        guard snap.available else {
            self.addNoteRow(to: netStack, text: "状态脚本暂不可用：\(snap.diagnostic.isEmpty ? "请检查 status.sh 是否已安装" : snap.diagnostic)", maxLines: 3)
            self.addValueRow(to: appStack, label: "国外延迟:", value: status.probe.valid ? String(format: "%.0f ms", status.probe.ttfbMs) : "n/a")
            return
        }

        // 分组路由：应用延迟、网络与 DNS、其余归入诊断
        var appItems: [DSMenuItem] = []
        var netItems: [DSMenuItem] = []
        var diagItems: [DSMenuItem] = []
        var foreignProbeSub: DSMenuSub? = nil

        for sec in snap.sections {
            if sec.header.contains("应用延迟") {
                appItems.append(contentsOf: sec.items)
            } else if sec.header.contains("网络与 DNS") || sec.header.isEmpty {
                netItems.append(contentsOf: sec.items)
            } else {
                for item in sec.items {
                    if let sub = item.sub, sub.label == "国外延迟探针" {
                        foreignProbeSub = sub
                    } else {
                        diagItems.append(item)
                    }
                }
            }
        }

        // --- 应用延迟与 DNS ---
        if appItems.isEmpty {
            self.addNoteRow(to: appStack, text: "应用延迟尚无数据（引擎每 2 分钟采样一次）")
        }
        for item in appItems {
            self.renderTopItem(item, in: appStack, mode: .appLatency, status: status)
        }

        // --- 网络与直连路由 ---
        if netItems.isEmpty {
            self.addNoteRow(to: netStack, text: "网络状态暂无脚本输出")
        }
        for item in netItems {
            self.renderTopItem(item, in: netStack, mode: .network, status: status)
        }

        // --- 诊断与日志 ---
        // 国外延迟探针 SUB 排最前，内部补充原生三段拆解行 + 原始完整建议文本
        if let fsub = foreignProbeSub {
            self.renderProbeSub(fsub, in: diagStack, status: status)
        }
        for item in diagItems {
            self.renderTopItem(item, in: diagStack, mode: .diagnostic, status: status)
        }
        if !snap.diagnostic.isEmpty {
            self.addNoteRow(to: diagStack, text: "脚本提示: \(snap.diagnostic)", maxLines: 2)
        }
    }

    private enum SectionMode { case appLatency, network, diagnostic }

    private func renderTopItem(_ item: DSMenuItem, in stack: NSStackView, mode: SectionMode, status: DSStatus) {
        switch item.kind {
        case .sub:
            if let sub = item.sub {
                self.renderSub(sub, in: stack, mode: mode, status: status)
            }
        case .action:
            let btn = self.makeSmallButton(item.text, action: #selector(self.scriptActionClicked(_:)), tip: "执行命令: \(item.command)", command: item.command)
            self.attachActionButton(btn, into: stack)
        case .row:
            let line = item.text.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return }

            switch mode {
            case .appLatency:
                if let app = DSStatusParser.parseAppLatency(line) {
                    self.addValueRow(to: stack, label: app.name, value: app.mainValue, size: 12, tip: app.rawLine)
                    if !app.breakdown.isEmpty {
                        self.addSubNoteRow(to: stack, text: app.breakdown, tip: app.rawLine + (app.endpoint.isEmpty ? "" : "\n\(app.endpoint)"))
                    }
                } else {
                    self.addNoteRow(to: stack, text: line, maxLines: 2)
                }
            case .network:
                if line.hasPrefix("网关 ") {
                    self.addValueRow(to: stack, label: "网关", value: String(line.dropFirst(3)), size: 12, tip: line)
                } else if line.hasPrefix("国内 DNS ") {
                    let val = String(line.dropFirst("国内 DNS ".count))
                    self.addValueRow(to: stack, label: "国内 DNS", value: val.replacingOccurrences(of: " ⚠️", with: " ⚠"), size: 12, tip: line)
                } else if line.hasPrefix("国外 DNS ") {
                    let val = String(line.dropFirst("国外 DNS ".count))
                    if val.hasPrefix("未启用") {
                        self.addValueRow(to: stack, label: "国外 DNS", value: "未启用", size: 12, tip: line)
                    } else {
                        let parts = val.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
                        let dnsIP = parts.first ?? val
                        let rest = parts.dropFirst().joined(separator: " · ")
                        self.addValueRow(to: stack, label: "国外 DNS", value: dnsIP, size: 12, tip: line)
                        if !rest.isEmpty {
                            self.addSubNoteRow(to: stack, text: rest, tip: line)
                        }
                    }
                } else if line.hasPrefix("休眠 ") {
                    let val = String(line.dropFirst(3)).replacingOccurrences(of: "服务 ", with: "")
                    self.addValueRow(to: stack, label: "休眠与服务", value: val, size: 12, tip: line)
                } else {
                    self.renderGenericLine(line, in: stack)
                }
            case .diagnostic:
                self.renderGenericLine(line, in: stack)
            }
        }
    }

    private func renderSub(_ sub: DSMenuSub, in stack: NSStackView, mode: SectionMode, status: DSStatus) {
        let expanded = self.isExpanded(sub.storageKey)
        let header = DisclosureRowView(
            label: sub.label,
            summary: sub.summary,
            expanded: expanded,
            width: self.contentWidth
        )
        header.toolTip = sub.rawTitle
        let key = sub.storageKey
        header.onToggle = { [weak self] in self?.toggleSub(key) }
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        header.heightAnchor.constraint(equalToConstant: 22).isActive = true

        guard expanded else { return }
        for line in sub.lines {
            // 日志打开动作优先转成真实可点按钮
            if line.contains("在访达中打开愈合日志") {
                self.attachPlainButtonRow(stack, title: "在访达中打开愈合日志", selector: #selector(self.openHealLogClicked), tip: "/var/log/directstatus-heal.log")
            } else if line.contains("打开日志") || line.contains("在访达中打开日志") {
                self.attachPlainButtonRow(stack, title: "打开待机侦探日志", selector: #selector(self.openSleepLogClicked), tip: "/var/log/sleep-doctor.log")
            } else if sub.label == "应用延迟明细" {
                // 应用延迟明细完整保留 domain → IP，自动折行不截断
                self.addNoteRow(to: stack, text: line, maxLines: 2, tip: line)
            } else {
                self.renderSubLine(line, in: stack)
            }
        }
    }

    private func renderProbeSub(_ sub: DSMenuSub, in stack: NSStackView, status: DSStatus) {
        let expanded = self.isExpanded(sub.storageKey)
        let header = DisclosureRowView(
            label: sub.label,
            summary: sub.summary,
            expanded: expanded,
            width: self.contentWidth
        )
        header.toolTip = sub.rawTitle
        let key = sub.storageKey
        header.onToggle = { [weak self] in self?.toggleSub(key) }
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        header.heightAnchor.constraint(equalToConstant: 22).isActive = true

        guard expanded else { return }
        // 原生三段拆解键值行（实时来自探针状态文件）
        let p = status.probe
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")
        if p.valid && okCode {
            let dns = max(0, p.dnsMs)
            let tlsVal = p.tlsMs > 0 ? p.tlsMs : 0
            let wait = max(0, p.ttfbMs - dns - tlsVal)
            self.addValueRow(to: stack, label: "首字节 TTFB", value: String(format: "%.0f ms", p.ttfbMs))
            self.addValueRow(to: stack, label: "DNS 解析", value: String(format: "%.0f ms", dns))
            self.addValueRow(to: stack, label: "TLS 握手", value: p.tlsMs >= 0 ? String(format: "%.0f ms", p.tlsMs) : "—")
            self.addValueRow(to: stack, label: "服务器响应", value: String(format: "%.0f ms", wait))
        } else {
            self.addValueRow(to: stack, label: "探针状态", value: p.valid ? "⚠ 未通过 (\(p.code))" : "未采样")
        }
        if let instant = self.instantText {
            self.addValueRow(to: stack, label: "即时实测 204", value: instant)
        }
        // 原始脚本的诊断建议、预热命中率、采样时间等完整保留
        for line in sub.lines {
            self.addNoteRow(to: stack, text: line, maxLines: 2)
        }
    }

    private func renderSubLine(_ line: String, in stack: NSStackView) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        // DNS 梯队排名行: "1. 1.2.3.4  DNS 688ms · 握手 703ms · 合计 1391ms ◀ 当前"
        let parts = trimmed.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        if let firstSpace = parts.first?.range(of: " "), let firstToken = Optional(String(parts.first![..<firstSpace.lowerBound])), firstToken.hasSuffix("."), Double(String(firstToken.dropLast())) != nil, parts.count >= 3 {
            let seg0Tokens = parts[0].components(separatedBy: " ").filter { !$0.isEmpty }
            if seg0Tokens.count >= 2 {
                let rank = seg0Tokens[0]
                let ip = seg0Tokens[1]
                let isCurrent = trimmed.contains("◀")
                let totalToken = parts[2].replacingOccurrences(of: "合计", with: "").replacingOccurrences(of: "◀", with: "").replacingOccurrences(of: "当前", with: "").trimmingCharacters(in: .whitespaces)
                var val = (totalToken.contains("ms") ? totalToken : (totalToken + " ms")).replacingOccurrences(of: "  ", with: " ")
                if isCurrent { val += " ◀" }
                let label = "\(rank) \(ip)"
                let vField = self.addValueRow(to: stack, label: label, value: val, size: 12, tip: "\(trimmed)\n（DNS 查询 + 握手耗时合计）")
                if isCurrent {
                    vField.textColor = .controlAccentColor
                }
                return
            }
        }

        // 隧道源连接行: "App -> ip:port · 备注"
        if let arrowRange = trimmed.range(of: " -> "), let dotRange = trimmed.range(of: " · ") {
            let app = String(trimmed[..<arrowRange.lowerBound])
            let remote = String(trimmed[arrowRange.upperBound..<dotRange.lowerBound])
            let note = String(trimmed[dotRange.upperBound...])
            let shortApp = app.count > 12 ? String(app.prefix(12)) + "…" : app
            var suffix = ""
            if note.contains("待修复") || note.contains("当前走隧道") { suffix = " ⚠" }
            else if note.contains("已就绪") { suffix = " ◷" }
            self.addValueRow(to: stack, label: shortApp, value: remote + suffix, size: 12, tip: "\(trimmed)\n状态说明: \(note)")
            return
        }

        // 简短键值行 vs 说明文字行
        var units = 0
        for ch in trimmed {
            for sc in ch.unicodeScalars { units += sc.value > 127 ? 2 : 1 }
        }
        if units <= 32, let spaceIdx = trimmed.firstIndex(of: " ") {
            let label = String(trimmed[..<spaceIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if label.count <= 10 && (label.first?.isLetter == true || label.first?.isNumber == true) && units - (label.count * 2) <= 28 {
                self.addValueRow(to: stack, label: label, value: value, size: 12, tip: trimmed)
                return
            }
        }
        self.addNoteRow(to: stack, text: trimmed, maxLines: 2)
    }

    private func renderGenericLine(_ line: String, in stack: NSStackView) {
        var units = 0
        for ch in line {
            for sc in ch.unicodeScalars { units += sc.value > 127 ? 2 : 1 }
        }
        if units <= 32, let spaceIdx = line.firstIndex(of: " ") {
            let label = String(line[..<spaceIdx])
            let value = String(line[line.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if label.count <= 10 {
                self.addValueRow(to: stack, label: label, value: value, size: 12, tip: line)
                return
            }
        }
        self.addNoteRow(to: stack, text: line, maxLines: 2)
    }

    private func attachActionButton(_ btn: NSButton, into stack: NSStackView) {
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: self.contentWidth, height: 30))
        btn.frame = NSRect(x: 0, y: 3, width: max(160, min(self.contentWidth, btn.intrinsicContentSize.width + 16)), height: 24)
        wrapper.addSubview(btn)
        wrapper.heightAnchor.constraint(equalToConstant: 30).isActive = true
        stack.addArrangedSubview(wrapper)
        wrapper.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func attachPlainButtonRow(_ stack: NSStackView, title: String, selector: Selector, tip: String) {
        let btn = self.makeSmallButton(title, action: selector, tip: tip)
        self.attachActionButton(btn, into: stack)
    }

    private func routeStatusText(_ shield: String) -> String {
        if shield.hasPrefix("🛡❌") { return "⚠ 休眠被禁" }
        if shield.hasPrefix("🛡⚠️") { return "⚠ 待修 " + shield.replacingOccurrences(of: "🛡⚠️", with: "").trimmingCharacters(in: .whitespaces) }
        if shield.hasPrefix("🛡❔") { return "未确认 " + shield.replacingOccurrences(of: "🛡❔", with: "").trimmingCharacters(in: .whitespaces) }
        if shield.hasPrefix("🛡◷") { return "待重连 " + shield.replacingOccurrences(of: "🛡◷", with: "").trimmingCharacters(in: .whitespaces) }
        return "正常 ✓"
    }

    private func pressureText(_ level: Int) -> String {
        switch level {
        case 1, 2: return "正常"
        case 3: return "偏紧"
        default: return "临界 (\(level))"
        }
    }

    // MARK: - Actions

    @objc private func networkRefreshClicked() {
        self.networkRefreshButton?.title = "正在刷新网络环境…"
        self.networkRefreshButton?.isEnabled = false
        self.onRefreshNetwork?()
    }

    @objc private func scriptActionClicked(_ sender: DSCommandButton) {
        let cmd = sender.command
        guard !cmd.isEmpty else { return }
        let original = sender.title
        sender.title = "已触发 · 引擎处理中…"
        sender.isEnabled = false
        self.onRunAction?(cmd)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak sender] in
            sender?.title = original
            sender?.isEnabled = true
        }
    }

    @objc private func measureClicked() {
        self.instantRow?.isHidden = false
        self.instantField?.stringValue = "测试中…"
        self.instantText = "测试中…"
        self.resizeToFitContent()
        self.onMeasureHTTPS?()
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

    @objc private func openHealLogClicked() {
        let path = "/var/log/directstatus-heal.log"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-R", path]
        try? p.run()
    }

    @objc private func openSleepLogClicked() {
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

    @objc private func copyVersionClicked() {
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? ""
        let engine = self.lastStatus?.menuSnapshot.engineText ?? ""
        var detail = "DirectStatus (合并于 Stats \(ver)\(build.isEmpty ? "" : " build \(build)"))"
        if !engine.isEmpty { detail += " · \(engine)" }
        detail += "\n\(ProcessInfo.processInfo.operatingSystemVersionString)"

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(detail, forType: .string)

        self.setVersionButtonText("已复制版本信息 ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            let eng = self.lastStatus?.menuSnapshot.engineText ?? ""
            self.setVersionButtonText(eng.isEmpty ? "DirectStatus" : "DirectStatus · \(eng)")
        }
    }

}

// MARK: - 原生风格折叠行（对应原 DirectStatus 的 SUB> 子菜单）

internal final class DisclosureRowView: NSView {
    public var onToggle: (() -> Void)?
    private let valueField: ValueField
    private let chevronView = NSButton()
    private let baseSummary: String
    private var expandedState: Bool

    init(label: String, summary: String, expanded: Bool, width: CGFloat) {
        self.baseSummary = summary
        self.expandedState = expanded
        self.valueField = ValueField()

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))

        let labelField = LabelField(label)
        labelField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        labelField.textColor = .secondaryLabelColor
        labelField.cell?.lineBreakMode = .byTruncatingTail

        self.valueField.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        self.valueField.textColor = .textColor
        self.valueField.alignment = .right
        self.valueField.cell?.truncatesLastVisibleLine = true
        self.valueField.cell?.lineBreakMode = .byTruncatingTail
        self.valueField.stringValue = summary

        self.chevronView.image = iconFromSymbol(name: expanded ? "chevron.down" : "chevron.right", scale: .small)
        self.chevronView.contentTintColor = .lightGray
        self.chevronView.imageScaling = .scaleProportionallyDown
        self.chevronView.isBordered = false
        self.chevronView.bezelStyle = .regularSquare
        self.chevronView.imagePosition = .imageOnly
        self.chevronView.wantsLayer = true

        self.addSubview(labelField)
        self.addSubview(self.valueField)
        self.addSubview(self.chevronView)

        labelField.translatesAutoresizingMaskIntoConstraints = false
        self.valueField.translatesAutoresizingMaskIntoConstraints = false
        self.chevronView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            labelField.centerYAnchor.constraint(equalTo: self.centerYAnchor),
            self.valueField.leadingAnchor.constraint(greaterThanOrEqualTo: labelField.trailingAnchor, constant: 8),
            self.chevronView.leadingAnchor.constraint(greaterThanOrEqualTo: self.valueField.trailingAnchor, constant: 4),
            self.chevronView.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            self.chevronView.centerYAnchor.constraint(equalTo: self.centerYAnchor),
            self.chevronView.widthAnchor.constraint(equalToConstant: 14),
            self.chevronView.heightAnchor.constraint(equalToConstant: 14),
            self.valueField.centerYAnchor.constraint(equalTo: self.centerYAnchor)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(self.clicked))
        self.addGestureRecognizer(click)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return super.hitTest(point) == nil ? nil : self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func clicked() {
        self.expandedState.toggle()
        self.chevronView.image = iconFromSymbol(name: self.expandedState ? "chevron.down" : "chevron.right", scale: .small)
        self.onToggle?()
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

internal final class DSCommandButton: NSButton {
    public var command: String = ""
}
