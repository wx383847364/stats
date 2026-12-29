//
//  status.swift
//  DirectStatus
//
//  DirectStatus 原始 status.sh 输出协议解析（H> / SUB> / >> / ACT> / VER> / 首行盾牌）
//  在后台线程运行脚本，不阻塞 Stats 主线程，也不重复实现引擎的路由/lsof 判定逻辑。
//

import Foundation
import Cocoa

// MARK: - 菜单协议数据模型

public struct DSMenuSub: Codable {
    public var rawTitle: String
    public var label: String
    public var summary: String
    public var storageKey: String
    public var lines: [String]

    public init(rawTitle: String) {
        self.rawTitle = rawTitle
        let parts = DSStatusParser.subtitleParts(rawTitle)
        self.label = parts.label
        self.summary = parts.summary
        self.storageKey = DSStatusParser.expansionStorageKey(for: parts.label)
        self.lines = []
    }
}

public struct DSMenuItem: Codable {
    public enum Kind: String, Codable {
        case row
        case action
        case sub
    }

    public var kind: Kind
    public var text: String
    public var command: String
    public var sub: DSMenuSub?

    public static func row(_ text: String) -> DSMenuItem {
        DSMenuItem(kind: .row, text: text, command: "", sub: nil)
    }
    public static func action(_ title: String, _ command: String) -> DSMenuItem {
        DSMenuItem(kind: .action, text: title, command: command, sub: nil)
    }
    public static func sub(_ sub: DSMenuSub) -> DSMenuItem {
        DSMenuItem(kind: .sub, text: sub.label, command: "", sub: sub)
    }
}

public struct DSMenuSection: Codable {
    public var header: String
    public var items: [DSMenuItem]

    public init(header: String, items: [DSMenuItem] = []) {
        self.header = header
        self.items = items
    }
}

public struct DSMenuSnapshot: Codable {
    public var available: Bool = false
    public var scriptPath: String = ""
    public var shieldTitle: String = "🛡✅"
    public var engineText: String = ""
    public var sections: [DSMenuSection] = []
    public var updatedAt: TimeInterval = 0
    public var diagnostic: String = ""

    public init() {}

    public var compactShield: String {
        let s = self.shieldTitle
        if s.hasPrefix("🛡❌") { return "🛡❌" }
        for prefix in ["🛡⚠️", "🛡❔", "🛡◷"] where s.hasPrefix(prefix) {
            let rest = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let digits = rest.prefix { $0.isNumber }
            return prefix + String(digits)
        }
        if s.hasPrefix("🛡") { return "🛡✅" }
        return s
    }
}

// MARK: - App 内置脚本资源定位（status.sh 与 sleep-doctor.sh 直接随 Stats 运行，不再依赖旧目录）

public enum DSResources {
    private final class Token {}

    public static func url(_ name: String) -> URL? {
        let fm = FileManager.default
        if let res = Bundle(for: Token.self).resourceURL {
            let u = res.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        // 仅兜底开发/未打包场景，不再回退 ~/Library/Application Support/DirectStatus
        switch name {
        case "status.sh":
            let p = "/Users/bruce/work/Tool/DirectStatus/status.sh"
            if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        case "sleep-doctor.sh", "svn-routes.sh":
            let p = "/usr/local/bin/" + name
            if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        default:
            break
        }
        return nil
    }

    public static func sleepDoctorShellCommand() -> String {
        let p = url("sleep-doctor.sh")?.path ?? "/usr/local/bin/sleep-doctor.sh"
        let q = p.replacingOccurrences(of: "'", with: "'\\''")
        return "bash '\(q)' check"
    }

    public static func versionOfScript(at url: URL?) -> String {
        guard let url = url, let fh = try? FileHandle(forReadingFrom: url) else { return "未安装" }
        defer { try? fh.close() }
        guard let head = String(data: fh.readData(ofLength: 1024), encoding: .utf8) else { return "未知" }
        for line in head.components(separatedBy: "\n").prefix(5) {
            if let r = line.range(of: "v[0-9]+\\.[0-9]+(\\.[0-9]+)?", options: .regularExpression) {
                return String(line[r])
            }
        }
        return "未知"
    }

    public static func bundledEngineVersion() -> String {
        versionOfScript(at: self.url("svn-routes.sh"))
    }

    public static func installedEngineVersion() -> String {
        versionOfScript(at: URL(fileURLWithPath: "/usr/local/bin/svn-routes.sh"))
    }

    public static func installEngine() -> (ok: Bool, summary: String) {
        guard let src = url("install-engine.sh") else {
            return (false, "未找到内置安装脚本 install-engine.sh")
        }
        let q = src.path.replacingOccurrences(of: "'", with: "'\\''")
        let shellCmd = "/bin/bash '\(q)'"
        let escaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return (false, "无法启动授权安装: \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if proc.terminationStatus == 0 {
            let ver = self.installedEngineVersion()
            return (true, "后台引擎已更新至 \(ver) 并重启守护完成")
        } else {
            let short = out.components(separatedBy: "\n").suffix(3).joined(separator: " ")
            return (false, short.isEmpty ? "已取消或管理员授权失败" : "安装未完成：\(short)")
        }
    }
}

// MARK: - 协议解析与排版辅助

public enum DSStatusParser {
    // 应用延迟结构化数据
    public struct AppLatency {
        public var name: String
        public var mainValue: String
        public var breakdown: String
        public var endpoint: String
        public var rawLine: String
    }

    public static func scriptURL() -> URL? {
        DSResources.url("status.sh")
    }

    public static func parse(_ output: String, scriptPath: String) -> DSMenuSnapshot {
        var snap = DSMenuSnapshot()
        snap.available = true
        snap.scriptPath = scriptPath
        snap.updatedAt = Date().timeIntervalSince1970

        let rawLines = output.components(separatedBy: "\n")
        var bodyLines: [String] = []
        if let first = rawLines.first {
            let trimmedFirst = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFirst.isEmpty {
                snap.shieldTitle = trimmedFirst
            }
        }
        if rawLines.count > 1 {
            bodyLines = Array(rawLines.dropFirst())
        }

        var sections: [DSMenuSection] = [DSMenuSection(header: "")]
        var currentSection = 0
        var currentSubIndex: Int? = nil

        for raw in bodyLines {
            let line = raw.trimmingCharacters(in: .newlines)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" { continue }

            if trimmed.hasPrefix("VER>") {
                snap.engineText = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if trimmed.hasPrefix("H>") {
                let title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                sections.append(DSMenuSection(header: title))
                currentSection = sections.count - 1
                currentSubIndex = nil
                continue
            }
            if trimmed.hasPrefix("SUB>") {
                let title = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                sections[currentSection].items.append(.sub(DSMenuSub(rawTitle: title)))
                currentSubIndex = sections[currentSection].items.count - 1
                continue
            }
            if trimmed.hasPrefix(">>") {
                let content = String(trimmed.dropFirst(2))
                if let idx = currentSubIndex, sections[currentSection].items[idx].sub != nil {
                    sections[currentSection].items[idx].sub!.lines.append(content)
                } else {
                    sections[currentSection].items.append(.row(content))
                }
                continue
            }
            if trimmed.hasPrefix("ACT>") {
                let body = String(trimmed.dropFirst(4))
                let parts = body.components(separatedBy: "\t")
                let title = parts[0].trimmingCharacters(in: .whitespaces)
                let cmd = parts.count > 1 ? parts[1] : ""
                if !cmd.isEmpty && !title.isEmpty {
                    sections[currentSection].items.append(.action(title, cmd))
                }
                currentSubIndex = nil
                continue
            }

            sections[currentSection].items.append(.row(line))
            currentSubIndex = nil
        }

        // 清理空分组，补全待机侦探条数摘要
        var cleaned: [DSMenuSection] = []
        for var sec in sections where !sec.items.isEmpty {
            for i in sec.items.indices {
                guard var sub = sec.items[i].sub else { continue }
                if sub.label.contains("待机侦探") {
                    let events = sub.lines.filter { $0.contains("[20") }.count
                    sub.summary = events > 0 ? "\(events) 条" : "无异常"
                    sec.items[i] = .sub(sub)
                }
            }
            cleaned.append(sec)
        }
        snap.sections = cleaned
        return snap
    }

    // 把 SUB 标题拆成「左侧主标签 + 右侧摘要」
    public static func subtitleParts(_ raw: String) -> (label: String, summary: String) {
        var s = raw.trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: "▸", with: " ")
        s = s.replacingOccurrences(of: "›", with: " ")
        s = s.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)

        let labelBeforeParen: String
        var paren = ""
        if let openIdx = s.firstIndex(of: "("), s.hasSuffix(")") {
            labelBeforeParen = String(s[..<openIdx]).trimmingCharacters(in: .whitespaces)
            paren = String(s[s.index(after: openIdx)..<s.index(before: s.endIndex)])
        } else {
            labelBeforeParen = s
        }

        if labelBeforeParen.hasPrefix("DNS 梯队") {
            let firstPart = paren.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return ("DNS 梯队", firstPart.isEmpty ? "自动选路" : firstPart)
        }
        if labelBeforeParen.hasPrefix("应用延迟明细") {
            return ("应用延迟明细", "DNS / IP / TLS")
        }
        if labelBeforeParen.hasPrefix("直连路由明细") {
            return ("直连路由明细", paren)
        }
        if labelBeforeParen.hasPrefix("隧道源地址连接") {
            return ("隧道源地址连接", paren)
        }
        if labelBeforeParen.hasPrefix("自动愈合") {
            return ("自动愈合", paren)
        }
        if labelBeforeParen.hasPrefix("待机侦探") {
            return ("待机侦探记录", paren)
        }
        if labelBeforeParen.hasPrefix("国外延迟") {
            if labelBeforeParen.contains("未通过") { return ("国外延迟探针", "⚠ 未通过") }
            if labelBeforeParen.contains("未采样") { return ("国外延迟探针", "未采样") }
            if let range = labelBeforeParen.range(of: "[0-9]+\\s*ms", options: .regularExpression) {
                let ms = String(labelBeforeParen[range]).replacingOccurrences(of: " ", with: " ")
                let mark = labelBeforeParen.contains("很慢") ? " ⚠" : (labelBeforeParen.contains("正常") ? " ✓" : "")
                return ("国外延迟探针", ms + mark)
            }
            return ("国外延迟探针", "")
        }
        if labelBeforeParen.hasPrefix("Apple 更新 CDN") {
            if labelBeforeParen.contains("未启用") { return ("Apple 更新 CDN", "未启用") }
            if let range = labelBeforeParen.range(of: "\\d+\\.\\d+\\.\\d+\\.\\d+", options: .regularExpression) {
                let ip = String(labelBeforeParen[range])
                let mark = labelBeforeParen.contains("✓") ? " ✓" : (labelBeforeParen.contains("⚠") ? " ⚠" : "")
                return ("Apple 更新 CDN", ip + mark)
            }
            return ("Apple 更新 CDN", "已启用")
        }

        if !paren.isEmpty {
            let shortParen = paren.count > 14 ? String(paren.prefix(14)) + "…" : paren
            return (labelBeforeParen, shortParen)
        }
        // 过长的无括号标题做折中截断，避免挤压右侧
        let label = labelBeforeParen.count > 16 ? String(labelBeforeParen.prefix(16)) + "…" : labelBeforeParen
        return (label, "")
    }

    public static func expansionStorageKey(for label: String) -> String {
        // FNV-1a 32bit，保证跨进程启动稳定
        var hash: UInt32 = 2166136261
        for byte in label.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "directstatus_exp_%08x", hash)
    }

    public static func parseAppLatency(_ line: String) -> AppLatency? {
        let segs = line.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = segs.first else { return nil }
        let upperFirst = first.uppercased()
        guard let dnsRange = upperFirst.range(of: "DNS ") else { return nil }
        let name = String(first[..<dnsRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }

        func token(after key: String) -> String? {
            for seg in segs {
                // 第一段形如 "ChatGPT  DNS 726ms"，其余段形如 "IP 701ms*"，统一按 "KEY " 查找
                if let r = seg.range(of: key + " ") {
                    let val = String(seg[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if val.hasPrefix("查询失败") { return "查询失败" }
                    if val.hasPrefix("不可达") { return "不可达" }
                    return val.components(separatedBy: " ").first ?? val
                }
            }
            return nil
        }

        let dnsVal = token(after: "DNS")
        let ipVal = token(after: "IP")
        let tlsVal = token(after: "TLS")

        func msNumber(_ v: String?) -> Double? {
            guard let v = v else { return nil }
            let cleaned = v.replacingOccurrences(of: "ms", with: "").replacingOccurrences(of: "*", with: "")
            return Double(cleaned)
        }

        let mainMs = msNumber(tlsVal) ?? msNumber(ipVal) ?? msNumber(dnsVal)
        let ok = line.contains("✓")
        let mainValue: String
        if let m = mainMs {
            mainValue = String(format: "%.0f ms %@", m, ok ? "✓" : "⚠")
        } else {
            mainValue = ok ? "✓" : "⚠"
        }

        var parts: [String] = []
        if let dnsVal { parts.append("DNS " + dnsVal) }
        if let ipVal { parts.append("IP " + ipVal) }
        if let tlsVal { parts.append("TLS " + tlsVal) }

        var endpoint = ""
        for seg in segs where seg.contains("→") {
            endpoint = seg.replacingOccurrences(of: "✓", with: "").replacingOccurrences(of: "⚠", with: "").trimmingCharacters(in: .whitespaces)
        }
        let breakdown = parts.joined(separator: " · ")
        return AppLatency(name: name, mainValue: mainValue, breakdown: breakdown, endpoint: endpoint, rawLine: line)
    }

    public static func prettyNumberLine(_ text: String) -> String {
        text.replacingOccurrences(of: " · ", with: "  ·  ")
    }
}

// MARK: - status.sh 后台执行器（吸取原版 fd 泄漏与管道死锁教训）

public enum DSStatusScript {
    public static func run() -> DSMenuSnapshot {
        guard let url = DSStatusParser.scriptURL() else {
            var snap = DSMenuSnapshot()
            snap.diagnostic = "未找到 status.sh（请先运行 DirectStatus 安装更新脚本）"
            snap.shieldTitle = "🛡❓"
            snap.updatedAt = Date().timeIntervalSince1970
            return snap
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [url.path]
        var env = ProcessInfo.processInfo.environment
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            var snap = DSMenuSnapshot()
            snap.scriptPath = url.path
            snap.diagnostic = "启动脚本失败: \(error.localizedDescription)"
            snap.shieldTitle = "🛡❓"
            snap.updatedAt = Date().timeIntervalSince1970
            return snap
        }

        // 超时保护：脚本正常约 1 秒，若 lsof 等异常卡住最多 25 秒强制终止
        let timeoutItem = DispatchWorkItem {
            if proc.isRunning { proc.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25, execute: timeoutItem)

        // 先读完 stdout 再读 stderr，避免管道写满死锁
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timeoutItem.cancel()

        try? outPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForWriting.close()

        let text = String(decoding: outData, as: UTF8.self)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var snap = DSMenuSnapshot()
            snap.scriptPath = url.path
            snap.shieldTitle = "🛡❓"
            snap.diagnostic = "脚本无输出（退出码 \(proc.terminationStatus)）\(String(decoding: errData, as: UTF8.self).prefix(120))"
            snap.updatedAt = Date().timeIntervalSince1970
            return snap
        }

        var snap = DSStatusParser.parse(text, scriptPath: url.path)
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty {
            snap.diagnostic = String(errText.prefix(300))
        }
        return snap
    }

    public static func runShellCommand(_ cmd: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", cmd]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                return
            }
        }
    }

    public static func refreshNetworkEnvironmentNow() {
        // 与原版 main.swift refreshNow() 完全一致：touch 标志文件触发 root LaunchDaemon 立即重跑
        let flag = "/tmp/directstatus-refresh.flag"
        if !FileManager.default.fileExists(atPath: flag) {
            FileManager.default.createFile(atPath: flag, contents: Data(), attributes: nil)
        }
        let touch = Process()
        touch.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        touch.arguments = [flag]
        try? touch.run()

        let flush = Process()
        flush.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
        flush.arguments = ["-flushcache"]
        try? flush.run()
    }
}
