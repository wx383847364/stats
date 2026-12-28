//
//  settings.swift
//  DirectStatus
//

import Cocoa
import Kit

internal class Settings: NSStackView, Settings_v {
    public var callback: (() -> Void) = {}

    private var title: String
    private let monitorState: Bool
    private let thresholdPopup = NSPopUpButton()
    private let httpsResultField = NSTextField(labelWithString: "")
    private let legacyResultField = NSTextField(labelWithString: "")

    public init(_ module: ModuleType) {
        self.title = module.stringValue
        self.monitorState = Store.shared.bool(key: "directstatus_stutterMonitor", defaultValue: true)
        let savedThreshold = Store.shared.int(key: "directstatus_cpuThreshold", defaultValue: 150)

        super.init(frame: NSRect.zero)
        self.orientation = .vertical
        self.distribution = .gravityAreas
        self.spacing = Constants.Settings.margin

        // 1. 卡顿侦探开关
        let monitorSection = PreferencesSection(
            title: "卡顿侦探",
            subtitle: "后台每 3 秒用系统底层接口采样一次进程 CPU（每轮约 1ms，无需管理员权限），自动捕获 WindowServer 高负载与高占用进程。"
        )
        monitorSection.addArrangedSubview(PreferencesRow(
            "启用卡顿黑匣子监控",
            "关闭后不再记录新的卡顿事件，历史记录仍保留",
            component: self.switchView(action: #selector(self.toggleMonitor), state: self.monitorState)
        ))

        // 阈值下拉框
        self.thresholdPopup.addItems(withTitles: ["100%（灵敏：单进程吃满 1 核即记）", "150%（标准：推荐）", "250%（宽松：减少编译等重载误报）"])
        if savedThreshold <= 100 {
            self.thresholdPopup.selectItem(at: 0)
        } else if savedThreshold >= 250 {
            self.thresholdPopup.selectItem(at: 2)
        } else {
            self.thresholdPopup.selectItem(at: 1)
        }
        self.thresholdPopup.target = self
        self.thresholdPopup.action = #selector(self.changeThreshold)
        monitorSection.addArrangedSubview(PreferencesRow("单进程 CPU 触发阈值", "WindowServer 固定 ≥60% 即记录", component: self.thresholdPopup))

        self.addArrangedSubview(monitorSection)

        // 2. 网络与工具按钮（原生 PreferencesRow 排列）
        let toolsSection = PreferencesSection(title: "网络诊断工具", subtitle: "DirectStatus 路由引擎需保持独立后台运行（本模块只读取它的状态文件，不改动路由配置）。")
        let measureBtn = NSButton(title: "立即实测 204", target: self, action: #selector(self.measureHTTPS))
        measureBtn.bezelStyle = .rounded
        measureBtn.controlSize = .regular
        let activityBtn = NSButton(title: "活动监视器", target: self, action: #selector(self.openActivityMonitor))
        activityBtn.bezelStyle = .rounded
        activityBtn.controlSize = .regular

        toolsSection.addArrangedSubview(PreferencesRow("即时 HTTPS 测速", "测试 generate_204 往返延迟", component: measureBtn))
        toolsSection.addArrangedSubview(PreferencesRow("系统进程详情", "打开 macOS 活动监视器", component: activityBtn))
        toolsSection.addArrangedSubview(self.httpsResultField)
        self.httpsResultField.font = .systemFont(ofSize: 11)
        self.httpsResultField.textColor = .secondaryLabelColor
        self.addArrangedSubview(toolsSection)

        // 3. DirectStatus 路由引擎与菜单栏集成
        let engineSection = PreferencesSection(
            title: "DirectStatus 集成",
            subtitle: "菜单栏显示原盾牌状态（🛡✅ / 🛡⚠️ / 🛡◷）与国外延迟；弹窗内完整展示 status.sh 的应用延迟、DNS 梯队、直连路由与日志。"
        )
        let showLatencySwitch = self.switchView(
            action: #selector(self.toggleMenuBarLatency),
            state: Store.shared.bool(key: "directstatus_menubarShowLatency", defaultValue: true)
        )
        engineSection.addArrangedSubview(PreferencesRow(
            "菜单栏同时显示国外延迟",
            "例如「🛡✅ 342ms」；关闭后只显示盾牌状态",
            component: showLatencySwitch
        ))

        let scriptPath = DSStatusParser.scriptURL()?.path ?? "未找到 status.sh"
        let refreshScriptBtn = NSButton(title: "立即重读", target: self, action: #selector(self.reloadScriptClicked))
        refreshScriptBtn.bezelStyle = .rounded
        refreshScriptBtn.controlSize = .regular
        engineSection.addArrangedSubview(PreferencesRow("状态脚本 status.sh", scriptPath, component: refreshScriptBtn))

        let legacyBtn = NSButton(title: "退出旧版并打开登录项", target: self, action: #selector(self.retireLegacyClicked))
        legacyBtn.bezelStyle = .rounded
        legacyBtn.controlSize = .regular
        self.legacyResultField.stringValue = "退出 ~/Applications/DirectStatus.app 后，在系统设置的登录项里把 DirectStatus 开关关掉即可彻底停用旧版自启"
        self.legacyResultField.font = .systemFont(ofSize: 11)
        self.legacyResultField.textColor = .secondaryLabelColor
        self.legacyResultField.maximumNumberOfLines = 2
        engineSection.addArrangedSubview(PreferencesRow("旧版 DirectStatus.app", "避免菜单栏出现两个盾牌", component: legacyBtn))
        engineSection.addArrangedSubview(self.legacyResultField)
        self.addArrangedSubview(engineSection)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func load(widgets: [widget_t]) {}

    public func setInstantHTTPS(_ ms: Double?) {
        if let ms {
            self.httpsResultField.stringValue = String(format: "generate_204 实测往返：%.0f ms", ms)
            self.httpsResultField.textColor = ms > 1200 ? .systemOrange : .secondaryLabelColor
        } else {
            self.httpsResultField.stringValue = "实测超时或失败（请确认网络/隧道可用）"
            self.httpsResultField.textColor = .systemRed
        }
    }

    @objc private func toggleMonitor(_ sender: NSSwitch) {
        Store.shared.set(key: "directstatus_stutterMonitor", value: controlState(sender))
        self.callback()
    }

    @objc private func changeThreshold() {
        let values = [100, 150, 250]
        let idx = max(0, min(values.count - 1, self.thresholdPopup.indexOfSelectedItem))
        Store.shared.set(key: "directstatus_cpuThreshold", value: values[idx])
        self.callback()
    }

    @objc private func measureHTTPS() {
        self.httpsResultField.stringValue = "正在实测…"
        self.httpsResultField.textColor = .secondaryLabelColor
        // 直接执行一次 URLSession 测速，不依赖外部命令
        guard let url = URL(string: "https://www.gstatic.com/generate_204") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let start = Date()
        URLSession.shared.dataTask(with: request) { [weak self] _, resp, err in
            let ms = Date().timeIntervalSince(start) * 1000.0
            DispatchQueue.main.async {
                self?.setInstantHTTPS((err == nil && resp != nil) ? ms : nil)
            }
        }.resume()
    }

    @objc private func toggleMenuBarLatency(_ sender: NSSwitch) {
        Store.shared.set(key: "directstatus_menubarShowLatency", value: controlState(sender))
        self.callback()
    }

    @objc private func reloadScriptClicked() {
        self.callback()
    }

    @objc private func retireLegacyClicked() {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.lastPathComponent == "DirectStatus.app"
        }
        for app in running {
            app.terminate()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        self.legacyResultField.stringValue = running.isEmpty ? "旧版 DirectStatus 当前未运行；请在已打开的登录项设置中关闭其开关" : "已退出旧版 DirectStatus，请在登录项设置中关闭其自启开关"
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
