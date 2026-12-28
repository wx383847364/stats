//
//  popup.swift
//  DirectStatus
//

import Cocoa
import Kit

internal class Popup: PopupWrapper {
    private let cache = PopupCache<DSStatus>()

    // 网络卡片
    private let latencyValueField = NSTextField(labelWithString: "—")
    private let latencyBadgeField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let preheatField = NSTextField(labelWithString: "")
    private let engineField = NSTextField(labelWithString: "")
    private let httpsField = NSTextField(labelWithString: "")

    // 卡顿侦探区域
    private let monitorStatusField = NSTextField(labelWithString: "")
    private let liveLoadField = NSTextField(labelWithString: "")
    private let eventContainer = NSStackView()

    public var onRefresh: (() -> Void)?
    public var onMeasureHTTPS: (() -> Void)?
    public var onClearStutter: (() -> Void)?

    public init(_ module: ModuleType) {
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        self.orientation = .vertical
        self.spacing = Constants.Popup.spacing
        self.edgeInsets = NSEdgeInsets(
            top: Constants.Popup.margins,
            left: Constants.Popup.margins,
            bottom: Constants.Popup.margins,
            right: Constants.Popup.margins
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadContent() {
        // 1. 网络与 DNS 区块
        self.addSection(SeparatorView(label: "国外延迟与 DNS"))

        let netCard = self.makeCard()
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .fill

        self.latencyValueField.font = .systemFont(ofSize: 20, weight: .semibold)
        self.latencyBadgeField.font = .systemFont(ofSize: 11, weight: .medium)
        self.latencyBadgeField.alignment = .right

        headerRow.addArrangedSubview(self.latencyValueField)
        headerRow.addArrangedSubview(self.latencyBadgeField)
        netCard.addArrangedSubview(headerRow)

        [self.detailField, self.preheatField, self.engineField, self.httpsField].forEach { field in
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
            field.maximumNumberOfLines = 2
            field.cell?.wraps = true
            field.widthAnchor.constraint(equalTo: netCard.widthAnchor, constant: -2 * Constants.Popup.margins).isActive = true
            netCard.addArrangedSubview(field)
        }
        self.httpsField.isHidden = true

        let netButtons = NSStackView()
        netButtons.orientation = .horizontal
        netButtons.spacing = 8
        netButtons.addArrangedSubview(NSButton(title: "立即刷新", target: self, action: #selector(self.refreshClicked)))
        netButtons.addArrangedSubview(NSButton(title: "实测 204 延迟", target: self, action: #selector(self.measureClicked)))
        netButtons.addArrangedSubview(NSButton(title: "完整体检报告", target: self, action: #selector(self.reportClicked)))
        netCard.addArrangedSubview(netButtons)

        self.addSection(netCard)

        // 2. 卡顿侦探区块
        self.addSection(SeparatorView(label: "卡顿侦探 · 鼠标卡顿时谁在偷跑"))

        let summaryCard = self.makeCard()
        self.monitorStatusField.font = .systemFont(ofSize: 11, weight: .medium)
        self.liveLoadField.font = .systemFont(ofSize: 11)
        self.liveLoadField.textColor = .secondaryLabelColor
        self.liveLoadField.maximumNumberOfLines = 2
        self.liveLoadField.cell?.wraps = true
        summaryCard.addArrangedSubview(self.monitorStatusField)
        summaryCard.addArrangedSubview(self.liveLoadField)
        self.addSection(summaryCard)

        self.eventContainer.orientation = .vertical
        self.eventContainer.spacing = 6
        self.eventContainer.alignment = .leading
        self.addSection(self.eventContainer)

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.spacing = 8
        actionRow.addArrangedSubview(NSButton(title: "打开活动监视器", target: self, action: #selector(self.openActivityMonitor)))
        actionRow.addArrangedSubview(NSButton(title: "清空记录", target: self, action: #selector(self.clearStutterClicked)))
        self.addSection(actionRow)

        self.render(DSStatus())
    }

    private func makeCard() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.wantsLayer = true
        stack.layer?.cornerRadius = Constants.Popup.radius
        return stack
    }

    public func callback(_ status: DSStatus) {
        self.apply(status, to: self.cache, render: self.render)
    }

    public func setInstantHTTPS(_ ms: Double?) {
        if let ms {
            self.httpsField.isHidden = false
            self.httpsField.stringValue = String(format: "即时实测（%@）：往返 %.0f ms", "generate_204", ms)
            self.httpsField.textColor = ms > 1200 ? .systemOrange : .secondaryLabelColor
            self.resizeToFitContent()
        } else {
            self.httpsField.isHidden = false
            self.httpsField.stringValue = "即时实测失败：当前网络无法访问该地址（可能隧道未开启）"
            self.httpsField.textColor = .systemRed
            self.resizeToFitContent()
        }
    }

    private func render(_ status: DSStatus) {
        // 网络部分
        let p = status.probe
        let nowEpoch = Date().timeIntervalSince1970
        if !p.valid {
            self.latencyValueField.stringValue = "未采样"
            self.latencyBadgeField.stringValue = "引擎未运行?"
            self.latencyBadgeField.textColor = .secondaryLabelColor
            self.detailField.stringValue = "未读取到 /var/run/directstatus-probe.state，请先安装并运行 DirectStatus 路由引擎。"
        } else if p.code == "000" {
            self.latencyValueField.stringValue = "探针未通过"
            self.latencyBadgeField.stringValue = "国外可能打不开"
            self.latencyBadgeField.textColor = .systemRed
            self.detailField.stringValue = "目标 " + (p.url.isEmpty ? "generate_204" : p.url)
        } else {
            let ms = p.ttfbMs
            self.latencyValueField.stringValue = String(format: "首字节 %.0f ms", ms)
            if ms < 1200 {
                self.latencyBadgeField.stringValue = "✓ 正常"
                self.latencyBadgeField.textColor = .systemGreen
            } else if ms < 2500 {
                self.latencyBadgeField.stringValue = "⚠ 一般"
                self.latencyBadgeField.textColor = .systemOrange
            } else {
                self.latencyBadgeField.stringValue = "⚠ 很慢"
                self.latencyBadgeField.textColor = .systemRed
            }
            let age = Int(nowEpoch - p.timestamp)
            let ageStr = age < 60 ? "刚刚" : (age < 900 ? "\(age / 60) 分钟前" : "已过期 \(age / 60) 分钟")
            let tls = max(0, p.tlsMs)
            let wait = max(0, p.ttfbMs - p.dnsMs - tls)
            self.detailField.stringValue = String(
                format: "DNS %.0f · 握手 %.0f · 等响应 %.0f ms（%@）",
                max(0, p.dnsMs), tls, wait, ageStr
            )
        }
        self.preheatField.stringValue = "DNS 预热：" + status.preheatText
        self.engineField.stringValue = "引擎 \(status.engineVersion) · 卡顿记录保留最近 30 次"

        // 卡顿侦探部分
        self.monitorStatusField.stringValue = status.stutterMonitorEnabled
            ? "● 后台监控中（每 3 秒采样）"
            : "○ 卡顿监控已暂停（可在设置中开启）"
        self.monitorStatusField.textColor = status.stutterMonitorEnabled ? .systemGreen : .secondaryLabelColor

        let topStr = status.topProcessesNow.prefix(3).map { String(format: "%@ %.0f%%", $0.name, $0.cpu) }.joined(separator: " · ")
        self.liveLoadField.stringValue = String(
            format: "当前 WindowServer %.0f%% · 内存压力等级 %d · Swap %d MB\n当前最高进程：%@",
            status.windowServerCPU, status.memoryPressureLevel, status.swapUsedMB,
            topStr.isEmpty ? "暂无" : topStr
        )

        self.eventContainer.arrangedSubviews.forEach {
            self.eventContainer.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let width = self.frame.width - 2 * Constants.Popup.margins
        if status.stutterEvents.isEmpty {
            let empty = NSTextField(labelWithString: "暂未捕获到明显卡顿。捕获后会自动记录当时的元凶进程。")
            empty.font = .systemFont(ofSize: 11)
            empty.textColor = .secondaryLabelColor
            empty.widthAnchor.constraint(equalToConstant: width).isActive = true
            self.eventContainer.addArrangedSubview(empty)
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm:ss"
            for event in status.stutterEvents.prefix(6) {
                self.eventContainer.addArrangedSubview(self.makeEventCard(event, formatter: formatter, width: width))
            }
        }
        self.resizeToFitContent()
    }

    private func makeEventCard(_ event: StutterEvent, formatter: DateFormatter, width: CGFloat) -> NSView {
        let card = self.makeCard()
        let title = NSTextField(labelWithString: "\(formatter.string(from: event.timestamp)) · \(event.reason)")
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.maximumNumberOfLines = 2
        title.cell?.wraps = true

        let procs = event.topProcesses.map { String(format: "%@ %.0f%%", $0.name, $0.cpu) }.joined(separator: " · ")
        let sub = NSTextField(labelWithString: String(format: "持续约 %.0f 秒 · Top：%@", max(3, event.duration), procs))
        sub.font = .systemFont(ofSize: 10)
        sub.textColor = .secondaryLabelColor
        sub.maximumNumberOfLines = 3
        sub.cell?.wraps = true

        card.addArrangedSubview(title)
        card.addArrangedSubview(sub)
        card.widthAnchor.constraint(equalToConstant: width).isActive = true
        return card
    }

    @objc private func refreshClicked() {
        self.onRefresh?()
    }

    @objc private func measureClicked() {
        self.httpsField.isHidden = false
        self.httpsField.stringValue = "正在实测 HTTPS 往返延迟…"
        self.httpsField.textColor = .secondaryLabelColor
        self.resizeToFitContent()
        self.onMeasureHTTPS?()
    }

    @objc private func clearStutterClicked() {
        self.onClearStutter?()
    }

    @objc private func openActivityMonitor() {
        let path = "/System/Applications/Utilities/Activity Monitor.app"
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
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
