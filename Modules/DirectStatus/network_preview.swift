//
//  network_preview.swift
//  DirectStatus
//
//  嵌入 Stats 主窗口「网络」模块 Preview 页的 DirectStatus 宽屏面板。
//  全部使用 Preview 原生组件：PreferencesSection + previewRow + ProcessesView + LineChartView + PieChartView。
//  数据复用后台运行中的 DirectStatus 模块 Reader（不重复执行 status.sh / 进程采样），动作与弹窗完全一致。
//

import Cocoa
import Kit

public final class DSNetworkPreviewPanel: NSStackView {
    // 卡片 1：DirectStatus 概览
    private var networkRefreshBtn: NSButton?
    private var preheatCircle: PieChartView?
    private var routeField: ValueField?
    private var latencyField: ValueField?
    private var pressureField: ValueField?
    private var preheatTextField: ValueField?
    private var gatewayField: ValueField?
    private var engineField: ValueField?
    private var chartView: LineChartView?
    private var instantField: ValueField?
    private var versionBtn: NSButton?

    // 动态分区主体 stack（结构变化时才重建，平时只更新字段文本）
    private var appBodyStack: NSStackView?
    private var dnsBodyStack: NSStackView?
    private var dnsSection: PreferencesSection?
    private var netBodyStack: NSStackView?
    private var netSection: PreferencesSection?
    private var diagBodyStack: NSStackView?
    private var stutterBodyStack: NSStackView?

    // 卡顿侦探固定控件
    private var monitorField: ValueField?
    private var wsField: ValueField?
    private var swapField: ValueField?
    private var memPressureField: ValueField?
    private var processesView: ProcessesView?
    private var eventsStack: NSStackView?

    private let processRowCount = 5
    private var chartTimer: Timer?
    private var menuRevision = 0
    private var lastMenuSignature = ""
    private var lastEventsSignature = ""
    private var expandedCache: [String: Bool] = [:]
    private var lastStatus: DSStatus? = nil
    private var measuringInstant = false
    private var observing = false

    public init() {
        super.init(frame: NSRect.zero)
        self.orientation = .vertical
        self.distribution = .gravityAreas
        self.alignment = NSLayoutConstraint.Attribute.width
        self.spacing = Constants.Settings.margin
        self.setHuggingPriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.stop()
    }

    // MARK: - 生命周期（由 Net Preview 的 loadContent / unloadContent 调用）

    public func start() {
        self.buildSections()
        self.observeIfNeeded()

        if let shared = DirectStatus.shared {
            self.render(shared.latestStatus)
            shared.refreshNow()
        } else {
            // 极端兜底：模块实例尚未创建时后台直接跑一次脚本填充静态数据
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let snap = DSStatusScript.run()
                DispatchQueue.main.async {
                    guard let self else { return }
                    var s = self.lastStatus ?? DSStatus()
                    s.menuSnapshot = snap
                    self.render(s)
                }
            }
        }

        // 曲线平滑刷新（数据点本身由 DirectStatus Reader 每 3s 追加）
        self.chartTimer?.invalidate()
        self.chartTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.chartView?.historyUpdated()
        }
        RunLoop.main.add(self.chartTimer!, forMode: .common)
    }

    public func stop() {
        if self.observing {
            NotificationCenter.default.removeObserver(self, name: DirectStatus.statusDidUpdateNotification, object: nil)
            self.observing = false
        }
        self.chartTimer?.invalidate()
        self.chartTimer = nil
        self.processesView?.setLock(false)
    }

    private func observeIfNeeded() {
        guard !self.observing else { return }
        self.observing = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.statusUpdated(_:)),
            name: DirectStatus.statusDidUpdateNotification,
            object: nil
        )
    }

    @objc private func statusUpdated(_ notification: Notification) {
        guard let mod = notification.object as? DirectStatus else { return }
        self.render(mod.latestStatus)
    }

    // MARK: - 构建原生分区结构

    private func makeVStack(spacing: CGFloat = 2) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .gravityAreas
        stack.alignment = NSLayoutConstraint.Attribute.width
        stack.spacing = spacing
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        return stack
    }

    private func addFullWidth(_ view: NSView, to parent: NSStackView) {
        parent.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: parent.widthAnchor).isActive = true
    }

    private func buildSections() {
        self.arrangedSubviews.forEach { self.removeArrangedSubview($0); $0.removeFromSuperview() }

        // 1) DirectStatus 概览 + 延迟历史曲线 + 底部操作行
        self.networkRefreshBtn = self.makeButton("立即刷新网络环境", #selector(self.networkRefreshClicked), tip: "以 root 引擎立即重跑：刷新路由、清 DNS 缓存并应用最新配置")
        let topSection = PreferencesSection(title: "DirectStatus", subtitle: "直连路由与国外网络状态", accessory: self.networkRefreshBtn)

        let overviewRow = NSStackView()
        overviewRow.orientation = .horizontal
        overviewRow.distribution = .fill
        overviewRow.alignment = .centerY
        overviewRow.spacing = Constants.Settings.margin * 1.5
        overviewRow.heightAnchor.constraint(equalToConstant: 100).isActive = true

        let ringBox = NSView()
        ringBox.widthAnchor.constraint(equalToConstant: 92).isActive = true
        ringBox.heightAnchor.constraint(equalToConstant: 96).isActive = true
        let circle = PieChartView(drawValue: true, lineWidth: 9)
        circle.frame = NSRect(x: 7, y: 20, width: 76, height: 76)
        ringBox.addSubview(circle)
        self.preheatCircle = circle
        let ringLabel = LabelField("DNS 预热命中率")
        ringLabel.font = NSFont.systemFont(ofSize: 10)
        ringLabel.textColor = .secondaryLabelColor
        ringLabel.alignment = .center
        ringLabel.frame = NSRect(x: 0, y: 2, width: 92, height: 14)
        ringBox.addSubview(ringLabel)
        overviewRow.addArrangedSubview(ringBox)

        let gridStack = NSStackView()
        gridStack.orientation = .horizontal
        gridStack.distribution = .fillEqually
        gridStack.alignment = .top
        gridStack.spacing = Constants.Settings.margin * 2

        let leftCol = self.makeVStack(spacing: 2)
        self.routeField = previewRow(leftCol, title: "直连与路由:", value: "n/a")
        self.latencyField = previewRow(leftCol, title: "国外首字节:", value: "n/a")
        self.pressureField = previewRow(leftCol, title: "内存压力:", value: "n/a")

        let rightCol = self.makeVStack(spacing: 2)
        self.preheatTextField = previewRow(rightCol, title: "DNS 预热:", value: "n/a")
        self.gatewayField = previewRow(rightCol, title: "默认网关:", value: "n/a")
        self.engineField = previewRow(rightCol, title: "引擎版本:", value: "n/a")

        gridStack.addArrangedSubview(leftCol)
        gridStack.addArrangedSubview(rightCol)
        overviewRow.addArrangedSubview(gridStack)
        topSection.add(overviewRow)

        // 延迟曲线
        let chartBox = self.makeVStack(spacing: 4)
        chartBox.setHuggingPriority(.required, for: .vertical)
        let chartLabel = LabelField("国外探针延迟历史 (ms)")
        chartLabel.font = NSFont.systemFont(ofSize: 11)
        chartLabel.textColor = .secondaryLabelColor
        chartBox.addArrangedSubview(chartLabel)

        let history = DirectStatus.shared?.chartHistory ?? LineChartData(capacity: 180)
        let chart = LineChartView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 90),
            suffix: " ms",
            color: .controlAccentColor,
            scale: .none,
            fixedScale: 1,
            history: history
        )
        chart.setTransparent(true)
        chart.heightAnchor.constraint(equalToConstant: 90).isActive = true
        chartBox.addArrangedSubview(chart)
        self.chartView = chart
        topSection.add(chartBox)

        // 底部按钮 + 版本复制
        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        footerRow.heightAnchor.constraint(equalToConstant: 30).isActive = true
        footerRow.addArrangedSubview(self.makeButton("实测 204 延迟", #selector(self.measureClicked), tip: "即时测试 generate_204 往返延迟"))
        footerRow.addArrangedSubview(self.makeButton("完整体检报告", #selector(self.reportClicked), tip: "在终端运行 sleep-doctor.sh check 查看完整诊断"))
        let inst = ValueField("")
        inst.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        inst.alignment = .left
        self.instantField = inst
        footerRow.addArrangedSubview(inst)
        footerRow.addArrangedSubview(NSView())

        let vBtn = NSButton(title: "DirectStatus", target: self, action: #selector(self.copyVersionClicked))
        vBtn.isBordered = false
        vBtn.alignment = .right
        vBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        vBtn.contentTintColor = .secondaryLabelColor
        vBtn.toolTip = "点击复制完整版本与系统信息"
        footerRow.addArrangedSubview(vBtn)
        self.versionBtn = vBtn
        topSection.add(footerRow)

        self.addFullWidth(topSection, to: self)

        // 2) 应用延迟 + DNS 梯队（左右并列双卡片，与「详细信息 | 接口」一致）
        let appSplit = NSStackView()
        appSplit.orientation = .horizontal
        appSplit.distribution = .fillEqually
        appSplit.alignment = .top
        appSplit.spacing = Constants.Settings.margin

        let appStack = self.makeVStack(spacing: 4)
        self.appBodyStack = appStack
        let appCard = PreferencesSection(title: "应用延迟", subtitle: "应用访问延迟拆解", [appStack])

        let dnsStack = self.makeVStack(spacing: 4)
        self.dnsBodyStack = dnsStack
        let dnsCard = PreferencesSection(title: "DNS 梯队", subtitle: "候选测速排名", [dnsStack])
        self.dnsSection = dnsCard

        appSplit.addArrangedSubview(appCard)
        appSplit.addArrangedSubview(dnsCard)
        self.addFullWidth(appSplit, to: self)

        // 3) 网络与直连路由
        let netStack = self.makeVStack(spacing: 4)
        self.netBodyStack = netStack
        let netSec = PreferencesSection(title: "网络与直连路由", subtitle: "直连路由表与 DNS 分流", [netStack])
        self.netSection = netSec
        self.addFullWidth(netSec, to: self)

        // 4) 诊断与日志
        let diagStack = self.makeVStack(spacing: 4)
        self.diagBodyStack = diagStack
        let diagSec = PreferencesSection(title: "诊断与日志", subtitle: "探针拆解、隧道连接与引擎守护日志", [diagStack])
        self.addFullWidth(diagSec, to: self)

        // 5) 卡顿侦探
        let clearBtn = NSButton(title: "清空记录", target: self, action: #selector(self.clearStutterClicked))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        clearBtn.font = NSFont.systemFont(ofSize: 11)
        clearBtn.toolTip = "清空已捕获的卡顿历史记录"

        let stStack = self.makeVStack(spacing: 4)
        self.stutterBodyStack = stStack
        let stSec = PreferencesSection(title: "卡顿侦探", subtitle: "后台持续监控鼠标卡顿元凶", accessory: clearBtn, [stStack])

        let stGridRow = NSStackView()
        stGridRow.orientation = .horizontal
        stGridRow.distribution = .fillEqually
        stGridRow.alignment = .top
        stGridRow.spacing = Constants.Settings.margin * 1.5
        let stLeft = self.makeVStack(spacing: 2)
        self.monitorField = previewRow(stLeft, title: "后台监控:", value: "运行中 (3s)")
        self.wsField = previewRow(stLeft, title: "WindowServer:", value: "0%")
        let stRight = self.makeVStack(spacing: 2)
        self.swapField = previewRow(stRight, title: "SWAP 占用:", value: "0 MB")
        self.memPressureField = previewRow(stRight, title: "内存压力:", value: "正常")
        stGridRow.addArrangedSubview(stLeft)
        stGridRow.addArrangedSubview(stRight)
        stStack.addArrangedSubview(stGridRow)
        stGridRow.widthAnchor.constraint(equalTo: stStack.widthAnchor).isActive = true

        stStack.addArrangedSubview(self.makeSubHeading("当前进程 CPU 排行"))
        let procView = ProcessesView(
            frame: NSRect(x: 0, y: 0, width: 0, height: 0),
            values: [(localizedString("Usage"), .systemOrange)],
            n: self.processRowCount,
            showPID: true
        )
        stStack.addArrangedSubview(procView)
        procView.widthAnchor.constraint(equalTo: stStack.widthAnchor).isActive = true
        self.processesView = procView

        stStack.addArrangedSubview(self.makeSubHeading("最近卡顿记录"))
        let evStack = self.makeVStack(spacing: 2)
        stStack.addArrangedSubview(evStack)
        evStack.widthAnchor.constraint(equalTo: stStack.widthAnchor).isActive = true
        self.eventsStack = evStack

        self.addFullWidth(stSec, to: self)
    }

    // MARK: - 渲染

    private func render(_ status: DSStatus) {
        self.lastStatus = status
        let p = status.probe
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")

        // 圆环
        let hp = status.preheatParts
        let ratio = hp.total > 0 ? Double(hp.ok) / Double(hp.total) : 0
        self.preheatCircle?.setValue(ratio)
        self.preheatCircle?.setNonActiveSegmentColor(.lightGray)
        self.preheatCircle?.display()
        self.preheatCircle?.toolTip = "DNS 预热命中率: \(Int(ratio * 100))%（\(hp.ok)/\(hp.total)）"

        self.routeField?.stringValue = self.routeStatusText(status.menuSnapshot.shieldTitle)
        self.latencyField?.stringValue = (p.valid && okCode) ? String(format: "%.0f ms", p.ttfbMs) : (p.code == "000" ? "未通过" : "n/a")
        self.pressureField?.stringValue = self.pressureText(status.memoryPressureLevel)
        self.preheatTextField?.stringValue = hp.total > 0 ? "\(hp.ok)/\(hp.total) · \(status.preheatText.components(separatedBy: "·").last?.trimmingCharacters(in: .whitespaces) ?? "")" : status.preheatText
        self.engineField?.stringValue = status.menuSnapshot.engineText.isEmpty ? status.engineVersion : status.menuSnapshot.engineText.replacingOccurrences(of: "引擎 ", with: "")

        // 网关（从脚本网络区解析）
        if let gw = self.extractGateway(from: status.menuSnapshot) {
            self.gatewayField?.stringValue = gw
        }

        // 网络刷新按钮状态
        self.networkRefreshBtn?.title = status.refreshingNetwork ? "正在刷新网络环境…" : "立即刷新网络环境"
        self.networkRefreshBtn?.isEnabled = !status.refreshingNetwork

        // 即时 204 结果
        if self.measuringInstant {
            self.instantField?.stringValue = "实测中…"
        } else if let ms = status.lastInstantHTTPSMs {
            self.instantField?.stringValue = ms >= 0 ? String(format: "实测: %.0f ms", ms) : "实测: 超时 / 不可达"
        }

        if self.versionBtn?.title != "已复制版本信息 ✓" {
            let eng = status.menuSnapshot.engineText.isEmpty ? "引擎 \(status.engineVersion)" : status.menuSnapshot.engineText
            self.setVersionText("DirectStatus · \(eng)")
        }

        // 卡顿侦探固定区
        self.monitorField?.stringValue = status.stutterMonitorEnabled ? "运行中 (3s)" : "已暂停"
        self.wsField?.stringValue = String(format: "%.0f%%", status.windowServerCPU)
        self.swapField?.stringValue = "\(status.swapUsedMB) MB"
        self.memPressureField?.stringValue = self.pressureText(status.memoryPressureLevel)

        if let procView = self.processesView {
            let topList = Array(status.topProcessesNow.prefix(self.processRowCount))
            for i in 0..<self.processRowCount {
                if i < topList.count {
                    let item = topList[i]
                    procView.set(i, TopProcess(pid: item.pid ?? 0, name: item.name, usage: item.cpu), ["\(Int(item.cpu))%"])
                } else {
                    procView.set(i, nil, [])
                }
            }
        }

        self.renderStutterEvents(status.stutterEvents)
        self.renderMenuSections(status)
        self.chartView?.historyUpdated()
    }

    private func setVersionText(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        self.versionBtn?.attributedTitle = NSAttributedString(string: text, attributes: attrs)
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
            let v = previewRow(stack, title: "历史记录:", value: "暂未捕获到卡顿")
            v.textColor = .secondaryLabelColor
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        for event in events.prefix(4) {
            let title = "\(formatter.string(from: event.timestamp)) · 持续 \(Int(max(3, event.duration)))s"
            previewRow(stack, title: title, value: event.shortCulprit)
            let others = event.topProcesses.dropFirst().prefix(2).map { String(format: "%@ %.0f%%", $0.name, $0.cpu) }.joined(separator: " · ")
            let subText = others.isEmpty ? "Swap \(event.swapUsedMB) MB" : "\(others) · Swap \(event.swapUsedMB) MB"
            stack.addArrangedSubview(self.makeNoteLabel(subText, tip: event.detailLine))
        }
    }

    private func renderMenuSections(_ status: DSStatus) {
        let sig = "\(status.menuSnapshot.updatedAt)|\(status.menuSnapshot.available)|\(status.probe.code)|\(Int(status.probe.ttfbMs))|\(self.menuRevision)"
        guard sig != self.lastMenuSignature else { return }
        self.lastMenuSignature = sig

        guard let appStack = self.appBodyStack, let dnsStack = self.dnsBodyStack, let netStack = self.netBodyStack, let diagStack = self.diagBodyStack else { return }
        self.clearStack(appStack)
        self.clearStack(dnsStack)
        self.clearStack(netStack)
        self.clearStack(diagStack)

        let snap = status.menuSnapshot
        guard snap.available else {
            appStack.addArrangedSubview(self.makeNoteLabel("应用延迟暂无脚本输出"))
            dnsStack.addArrangedSubview(self.makeNoteLabel("DNS 梯队暂无脚本输出"))
            netStack.addArrangedSubview(self.makeNoteLabel("状态脚本暂不可用：\(snap.diagnostic.isEmpty ? "请检查 status.sh 是否已安装" : snap.diagnostic)"))
            diagStack.addArrangedSubview(self.makeNoteLabel("诊断信息暂不可用"))
            return
        }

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

        // --- 左卡：应用延迟（ChatGPT / WeChat 等 + 应用延迟明细折叠） ---
        var dnsTierSub: DSMenuSub? = nil
        var appRowAdded = false
        for item in appItems {
            switch item.kind {
            case .row:
                appRowAdded = true
                self.renderAppRow(item.text, in: appStack)
            case .action:
                break
            case .sub:
                if let sub = item.sub {
                    if sub.label.contains("DNS 梯队") {
                        dnsTierSub = sub
                    } else {
                        self.renderCollapsible(sub, in: appStack, kind: .plain)
                    }
                }
            }
        }
        if !appRowAdded {
            appStack.addArrangedSubview(self.makeNoteLabel("应用延迟尚无数据（引擎每 2 分钟采样一次）"))
        }

        // --- 右卡：DNS 梯队（直接平铺前 10 名 + 尾部汇总说明 + 测速切换按钮） ---
        if let dsub = dnsTierSub {
            self.dnsSection?.setSubtitle(dsub.summary.isEmpty ? "候选测速排名" : dsub.summary)
            var rankCount = 0
            var notes: [String] = []
            for line in dsub.lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if self.isDNSRankLine(trimmed) {
                    if rankCount < 6 {
                        self.addDNSRankRow(trimmed, in: dnsStack)
                        rankCount += 1
                    }
                } else {
                    notes.append(trimmed)
                }
            }
            if rankCount == 0 {
                dnsStack.addArrangedSubview(self.makeNoteLabel("DNS 梯队正在测速或暂无数据"))
            }
            let summaryText = notes.prefix(2).joined(separator: "\n")
            if !summaryText.isEmpty {
                dnsStack.addArrangedSubview(self.makeNoteLabel(summaryText, maxLines: 2, tip: notes.joined(separator: "\n")))
            }
        } else {
            self.dnsSection?.setSubtitle("候选测速排名")
            dnsStack.addArrangedSubview(self.makeNoteLabel("未获取到 DNS 梯队数据"))
        }

        // ACT> 按钮（立即测速并切换最快 DNS 等）放 DNS 卡底部
        let actionItems = appItems.filter { $0.kind == .action }
        if !actionItems.isEmpty {
            dnsStack.addArrangedSubview(self.makeButtonLine(actionItems))
        }

        // --- 网络与直连路由：基础 KV 双列平铺，SUB 折叠 ---
        self.netSection?.setSubtitle(self.routeStatusText(snap.shieldTitle))
        var kvPairs: [(String, String, String)] = []
        var netOtherViews: [NSView] = []
        for item in netItems {
            switch item.kind {
            case .row:
                if let kv = self.parseNetworkKV(item.text) {
                    kvPairs.append(kv)
                } else {
                    let s = self.makeVStack(spacing: 4)
                    s.addArrangedSubview(self.makeNoteLabel(item.text, maxLines: 2))
                    netOtherViews.append(s)
                }
            case .action:
                netOtherViews.append(self.makeButtonLine([item]))
            case .sub:
                if let sub = item.sub {
                    let holder = self.makeVStack(spacing: 4)
                    self.renderCollapsible(sub, in: holder, kind: .network)
                    netOtherViews.append(holder)
                }
            }
        }
        if !kvPairs.isEmpty {
            netStack.addArrangedSubview(self.makeTwoColumnKV(kvPairs))
        }
        for v in netOtherViews {
            netStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: netStack.widthAnchor).isActive = true
        }
        if kvPairs.isEmpty && netOtherViews.isEmpty {
            netStack.addArrangedSubview(self.makeNoteLabel("网络状态暂无脚本输出"))
        }

        // --- 诊断与日志 ---
        if let fsub = foreignProbeSub {
            self.renderProbeCollapsible(fsub, in: diagStack, status: status)
        }
        for item in diagItems {
            switch item.kind {
            case .sub:
                if let sub = item.sub {
                    self.renderCollapsible(sub, in: diagStack, kind: .diagnostic)
                }
            case .action:
                diagStack.addArrangedSubview(self.makeButtonLine([item]))
            case .row:
                let line = item.text.trimmingCharacters(in: .whitespaces)
                if !line.isEmpty {
                    self.renderGenericLine(line, in: diagStack)
                }
            }
        }
        if !snap.diagnostic.isEmpty {
            diagStack.addArrangedSubview(self.makeNoteLabel("脚本提示: \(snap.diagnostic)", maxLines: 2))
        }
    }

    // MARK: - 行构造与解析（与弹窗同一套判定规则）

    private func renderAppRow(_ rawLine: String, in stack: NSStackView) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        if let app = DSStatusParser.parseAppLatency(line) {
            let v = previewRow(stack, title: app.name, value: app.mainValue)
            v.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            if !app.breakdown.isEmpty {
                let tip = app.rawLine + (app.endpoint.isEmpty ? "" : "\n\(app.endpoint)")
                stack.addArrangedSubview(self.makeNoteLabel(app.breakdown, tip: tip))
            }
        } else {
            stack.addArrangedSubview(self.makeNoteLabel(line, maxLines: 2))
        }
    }

    private func parseNetworkKV(_ raw: String) -> (String, String, String)? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("网关 ") {
            let rest = String(line.dropFirst(3))
            let ip = rest.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? rest
            return ("网关:", ip, line)
        }
        if line.hasPrefix("国内 DNS ") {
            let val = String(line.dropFirst("国内 DNS ".count)).replacingOccurrences(of: " ⚠️", with: " ⚠")
            return ("国内 DNS:", val, line)
        }
        if line.hasPrefix("国外 DNS ") {
            let val = String(line.dropFirst("国外 DNS ".count))
            let ip = val.hasPrefix("未启用") ? "未启用" : (val.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? val)
            return ("国外 DNS:", ip, line)
        }
        if line.hasPrefix("休眠 ") {
            let val = String(line.dropFirst(3)).replacingOccurrences(of: "服务 ", with: "")
            return ("休眠与服务:", val, line)
        }
        var units = 0
        for ch in line { for sc in ch.unicodeScalars { units += sc.value > 127 ? 2 : 1 } }
        if units <= 28, let spaceIdx = line.firstIndex(of: " ") {
            let label = String(line[..<spaceIdx])
            let value = String(line[line.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if label.count <= 10 && (label.first?.isLetter == true || label.first?.isNumber == true) {
                return ("\(label):", value, line)
            }
        }
        return nil
    }

    private func extractGateway(from snap: DSMenuSnapshot) -> String? {
        for sec in snap.sections where sec.header.contains("网络与 DNS") || sec.header.isEmpty {
            for item in sec.items where item.kind == .row {
                let t = item.text.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("网关 ") {
                    return String(t.dropFirst(3)).components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    private func makeTwoColumnKV(_ pairs: [(String, String, String)]) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.alignment = .top
        row.spacing = Constants.Settings.margin * 1.5

        let left = self.makeVStack(spacing: 2)
        let right = self.makeVStack(spacing: 2)
        for (idx, kv) in pairs.enumerated() {
            let target = idx % 2 == 0 ? left : right
            let v = previewRow(target, title: kv.0, value: kv.1)
            target.toolTip = kv.2
            v.toolTip = kv.2
        }
        row.addArrangedSubview(left)
        row.addArrangedSubview(right)
        row.setHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }

    private func isDNSRankLine(_ trimmed: String) -> Bool {
        let parts = trimmed.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let spaceRange = parts.first?.range(of: " ") else { return false }
        let firstToken = String(parts.first![..<spaceRange.lowerBound])
        return firstToken.hasSuffix(".") && Double(firstToken.dropLast()) != nil && parts.count >= 3
    }

    @discardableResult
    private func addDNSRankRow(_ trimmed: String, in stack: NSStackView) -> Bool {
        let parts = trimmed.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let spaceRange = parts.first?.range(of: " ") else { return false }
        let seg0Tokens = parts[0].components(separatedBy: " ").filter { !$0.isEmpty }
        guard seg0Tokens.count >= 2 else { return false }
        let rank = seg0Tokens[0]
        let ip = seg0Tokens[1]
        let isCurrent = trimmed.contains("◀")
        let totalToken = parts[2]
            .replacingOccurrences(of: "合计", with: "")
            .replacingOccurrences(of: "◀", with: "")
            .replacingOccurrences(of: "当前", with: "")
            .trimmingCharacters(in: .whitespaces)
        var val = (totalToken.contains("ms") ? totalToken : (totalToken + " ms")).replacingOccurrences(of: "  ", with: " ")
        if isCurrent { val += "  ◀ 当前" }
        let v = previewRow(stack, title: "\(rank) \(ip)", value: val)
        v.toolTip = "\(trimmed)\n（DNS 查询 + 握手耗时合计）"
        if isCurrent {
            v.textColor = .controlAccentColor
            v.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        }
        _ = spaceRange
        return true
    }

    private enum SubKind { case plain, network, diagnostic }

    private func netExpandedKey(_ sub: DSMenuSub) -> String {
        return "directstatus_netexp_" + sub.storageKey
    }

    private func isExpanded(_ key: String) -> Bool {
        if let v = self.expandedCache[key] { return v }
        let v = Store.shared.bool(key: key, defaultValue: false)
        self.expandedCache[key] = v
        return v
    }

    private func renderCollapsible(_ sub: DSMenuSub, in stack: NSStackView, kind: SubKind) {
        let key = self.netExpandedKey(sub)
        let expanded = self.isExpanded(key)
        let header = DisclosureRowView(label: sub.label, summary: sub.summary, expanded: expanded, width: 400)
        header.toolTip = sub.rawTitle
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        header.heightAnchor.constraint(equalToConstant: 22).isActive = true
        header.onToggle = { [weak self] in
            guard let self else { return }
            let next = !self.isExpanded(key)
            self.expandedCache[key] = next
            Store.shared.set(key: key, value: next)
            self.menuRevision += 1
            self.lastMenuSignature = ""
            if let s = self.lastStatus { self.renderMenuSections(s) }
        }

        guard expanded else { return }
        let content = self.buildSubContent(sub: sub, kind: kind)
        stack.addArrangedSubview(content)
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func renderProbeCollapsible(_ sub: DSMenuSub, in stack: NSStackView, status: DSStatus) {
        let key = self.netExpandedKey(sub)
        let expanded = self.isExpanded(key)
        let header = DisclosureRowView(label: sub.label, summary: sub.summary, expanded: expanded, width: 400)
        header.toolTip = sub.rawTitle
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        header.heightAnchor.constraint(equalToConstant: 22).isActive = true
        header.onToggle = { [weak self] in
            guard let self else { return }
            let next = !self.isExpanded(key)
            self.expandedCache[key] = next
            Store.shared.set(key: key, value: next)
            self.menuRevision += 1
            self.lastMenuSignature = ""
            if let s = self.lastStatus { self.renderMenuSections(s) }
        }

        guard expanded else { return }
        let body = self.makeVStack(spacing: 2)
        let p = status.probe
        let okCode = p.code.hasPrefix("2") || p.code.hasPrefix("3")
        if p.valid && okCode {
            let dns = max(0, p.dnsMs)
            let tlsVal = p.tlsMs > 0 ? p.tlsMs : 0
            let wait = max(0, p.ttfbMs - dns - tlsVal)
            previewRow(body, title: "首字节 TTFB:", value: String(format: "%.0f ms", p.ttfbMs))
            previewRow(body, title: "DNS 解析:", value: String(format: "%.0f ms", dns))
            previewRow(body, title: "TLS 握手:", value: p.tlsMs >= 0 ? String(format: "%.0f ms", p.tlsMs) : "—")
            previewRow(body, title: "服务器响应:", value: String(format: "%.0f ms", wait))
        } else {
            previewRow(body, title: "探针状态:", value: p.valid ? "⚠ 未通过 (\(p.code))" : "未采样")
        }
        for line in sub.lines {
            body.addArrangedSubview(self.makeNoteLabel(line, maxLines: 3, tip: line))
        }
        stack.addArrangedSubview(body)
        body.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    // 展开内容：短列表直接平铺；超长列表（路由/日志）合并为原生文本视图并限制在 260pt 滚动框内，避免把网络页无限拉长
    private func buildSubContent(sub: DSMenuSub, kind: SubKind) -> NSView {
        let contentWidth: CGFloat = 460
        if sub.lines.count > 12 {
            return self.makeScrollTextBox(lines: sub.lines, width: contentWidth, maxHeight: 260, sub: sub)
        }

        let box = self.makeVStack(spacing: 4)
        for line in sub.lines {
            self.addLineToStack(line, sub: sub, kind: kind, in: box)
        }
        return box
    }

    private func addLineToStack(_ line: String, sub: DSMenuSub, kind: SubKind, in box: NSStackView) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        if trimmed.contains("在访达中打开愈合日志") {
            box.addArrangedSubview(self.makeButtonLine([NSButtonSpec(title: "在访达中打开愈合日志", action: #selector(self.openHealLogBtn), tip: "/var/log/directstatus-heal.log", command: nil)]))
            return
        }
        if trimmed.contains("打开日志") || trimmed.contains("在访达中打开日志") {
            box.addArrangedSubview(self.makeButtonLine([NSButtonSpec(title: "打开待机侦探日志", action: #selector(self.openSleepLogBtn), tip: "/var/log/sleep-doctor.log", command: nil)]))
            return
        }

        if sub.label.contains("应用延迟明细") {
            box.addArrangedSubview(self.makeNoteLabel(trimmed, maxLines: 3, tip: trimmed))
            return
        }

        // DNS 排名行
        if self.isDNSRankLine(trimmed) {
            self.addDNSRankRow(trimmed, in: box)
            return
        }

        // 隧道源连接行 "App -> ip:port · 备注"
        if let arrowRange = trimmed.range(of: " -> "), let dotRange = trimmed.range(of: " · ") {
            let app = String(trimmed[..<arrowRange.lowerBound])
            let remote = String(trimmed[arrowRange.upperBound..<dotRange.lowerBound])
            let note = String(trimmed[dotRange.upperBound...])
            let shortApp = app.count > 20 ? String(app.prefix(20)) + "…" : app
            var suffix = ""
            if note.contains("待修复") || note.contains("当前走隧道") { suffix = " ⚠" }
            else if note.contains("已就绪") { suffix = " ◷" }
            let v = previewRow(box, title: shortApp, value: remote + suffix)
            v.toolTip = "\(trimmed)\n状态说明: \(note)"
            return
        }

        // 通用短键值 vs 说明文字
        if kind == .network, let kv = self.parseNetworkKV(trimmed) {
            let v = previewRow(box, title: kv.0, value: kv.1)
            v.toolTip = kv.2
            return
        }
        var units = 0
        for ch in trimmed { for sc in ch.unicodeScalars { units += sc.value > 127 ? 2 : 1 } }
        if units <= 34, let spaceIdx = trimmed.firstIndex(of: " ") {
            let label = String(trimmed[..<spaceIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if label.count <= 12 && (label.first?.isLetter == true || label.first?.isNumber == true) {
                let v = previewRow(box, title: label, value: value)
                v.toolTip = trimmed
                return
            }
        }
        box.addArrangedSubview(self.makeNoteLabel(trimmed, maxLines: 4, tip: trimmed))
    }

    private struct NSButtonSpec {
        let title: String
        let action: Selector
        let tip: String?
        let command: String?
    }

    private func makeScrollTextBox(lines: [String], width: CGFloat, maxHeight: CGFloat, sub: DSMenuSub) -> NSView {
        // 合并成单个可选中文本视图，少量 AppKit 视图即可承载数百行日志/路由，滚动交给原生 NSScrollView
        let visibleLines = Array(lines.prefix(300))
        let text = visibleLines.joined(separator: "\n") + (lines.count > 300 ? "\n…（其余 \(lines.count - 300) 条请在引擎配置文件中查看）" : "")

        let field = NSTextField(wrappingLabelWithString: text)
        field.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        field.textColor = .labelColor
        field.isSelectable = true
        field.toolTip = "可选中复制"
        field.preferredMaxLayoutWidth = width - 12

        let docStack = NSStackView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        docStack.orientation = .vertical
        docStack.spacing = 4
        docStack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        docStack.addArrangedSubview(field)

        field.widthAnchor.constraint(equalToConstant: width - 8).isActive = true
        field.layoutSubtreeIfNeeded()
        let fieldH = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 12, height: .greatestFiniteMagnitude)).height ?? CGFloat(lines.count) * 14
        let docH = min(maxHeight, max(40, ceil(fieldH) + 12))
        docStack.setFrameSize(NSSize(width: width, height: docH))

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: docH))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.borderType = .noBorder
        scroll.documentView = docStack
        scroll.heightAnchor.constraint(equalToConstant: docH).isActive = true
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scroll.toolTip = sub.label
        return scroll
    }

    private func renderGenericLine(_ line: String, in stack: NSStackView) {
        var units = 0
        for ch in line { for sc in ch.unicodeScalars { units += sc.value > 127 ? 2 : 1 } }
        if units <= 34, let spaceIdx = line.firstIndex(of: " ") {
            let label = String(line[..<spaceIdx])
            let value = String(line[line.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if label.count <= 12 && (label.first?.isLetter == true || label.first?.isNumber == true) {
                let v = previewRow(stack, title: label, value: value)
                v.toolTip = line
                return
            }
        }
        stack.addArrangedSubview(self.makeNoteLabel(line, maxLines: 3, tip: line))
    }

    private func makeNoteLabel(_ text: String, maxLines: Int = 2, tip: String? = nil) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = NSFont.systemFont(ofSize: 11)
        field.textColor = .secondaryLabelColor
        field.isSelectable = false
        field.maximumNumberOfLines = maxLines
        field.cell?.lineBreakMode = .byWordWrapping
        field.toolTip = tip ?? text
        return field
    }

    private func makeSubHeading(_ text: String) -> NSTextField {
        let field = LabelField(text)
        field.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        field.textColor = .secondaryLabelColor
        return field
    }

    private func makeButton(_ title: String, _ action: Selector, tip: String? = nil, command: String? = nil) -> NSButton {
        let btn: NSButton
        if let command {
            let cb = DSCommandButton(title: title, target: self, action: action)
            cb.command = command
            btn = cb
        } else {
            btn = NSButton(title: title, target: self, action: action)
        }
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11)
        btn.toolTip = tip
        return btn
    }

    private func makeButtonLine(_ items: [DSMenuItem]) -> NSView {
        let specs: [NSButtonSpec] = items.map { item in
            NSButtonSpec(title: item.text, action: #selector(self.scriptActionClicked(_:)), tip: "执行命令: \(item.command)", command: item.command)
        }
        return self.makeButtonLine(specs)
    }

    private func makeButtonLine(_ specs: [NSButtonSpec]) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true
        for s in specs {
            row.addArrangedSubview(self.makeButton(s.title, s.action, tip: s.tip, command: s.command))
        }
        row.addArrangedSubview(NSView())
        return row
    }

    private func clearStack(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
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
        self.networkRefreshBtn?.title = "正在刷新网络环境…"
        self.networkRefreshBtn?.isEnabled = false
        DirectStatus.shared?.refreshNetwork()
    }

    @objc private func scriptActionClicked(_ sender: DSCommandButton) {
        let cmd = sender.command
        guard !cmd.isEmpty else { return }
        let original = sender.title
        sender.title = "已触发 · 引擎处理中…"
        sender.isEnabled = false
        DirectStatus.shared?.runAction(cmd)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak sender] in
            sender?.title = original
            sender?.isEnabled = true
        }
    }

    @objc private func measureClicked() {
        self.measuringInstant = true
        self.instantField?.stringValue = "实测中…"
        guard let shared = DirectStatus.shared else {
            self.measuringInstant = false
            self.instantField?.stringValue = "模块未就绪"
            return
        }
        shared.measureHTTPSNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) { [weak self] in
            self?.measuringInstant = false
            if let ms = self?.lastStatus?.lastInstantHTTPSMs {
                self?.instantField?.stringValue = ms >= 0 ? String(format: "实测: %.0f ms", ms) : "实测: 超时 / 不可达"
            }
        }
    }

    @objc private func reportClicked() {
        DirectStatus.openFullCheckReport()
    }

    @objc private func clearStutterClicked() {
        DirectStatus.shared?.clearStutterEvents()
        self.lastEventsSignature = ""
    }

    @objc private func openHealLogBtn() {
        DirectStatus.revealHealLog()
    }

    @objc private func openSleepLogBtn() {
        DirectStatus.openSleepLog()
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

        self.setVersionText("已复制版本信息 ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let s = self.lastStatus else { return }
            let eng = s.menuSnapshot.engineText.isEmpty ? "引擎 \(s.engineVersion)" : s.menuSnapshot.engineText
            self.setVersionText("DirectStatus · \(eng)")
        }
    }
}
