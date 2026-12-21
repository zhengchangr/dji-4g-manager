import AppKit
import Foundation
import UniformTypeIdentifiers

/// 收集、脱敏并上报或导出应用诊断日志。
enum DiagnosticLogReporter {
    struct Snapshot {
        var appVersion: String
        var osVersion: String
        var architecture: String
        var phaseDescription: String
        var detectedGeneration: String
        var status: ModuleStatus
        var manualPhoneNumber: String
        var pdp: PDPStatus
        var network: NetworkSnapshot
        var networkServices: [NetworkServiceInfo]
        var esim: ESIMState
        var smsCount: Int
        var lastError: String?
        var events: [AppState.EventLogEntry]
        var atLog: [AppState.ATLogEntry]
    }

    static let maxIssueURLLength = 6000
    static let maxEventsInReport = 50
    static let maxATEntriesInReport = 30
    static let truncatedClipboardNotice = "完整诊断日志已复制到剪贴板，请直接粘贴（⌘V）或拖拽导出的日志文件到此处。"

    private static let reportDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let fileNameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    // MARK: - 隐私脱敏

    static func maskIdentifier(_ value: String, keepPrefix: Int = 4, keepSuffix: Int = 2) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.count > keepPrefix + keepSuffix else {
            return "[REDACTED]"
        }
        let prefix = trimmed.prefix(keepPrefix)
        let suffix = trimmed.suffix(keepSuffix)
        let maskedCount = max(4, trimmed.count - keepPrefix - keepSuffix)
        return "\(prefix)\(String(repeating: "*", count: maskedCount))\(suffix)"
    }

    static func redact(_ text: String, secrets: [String]) -> String {
        var result = text
        let candidates = Set(
            secrets
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 }
        )
        // 先替换更长的敏感串，避免短串提前截断长串。
        for secret in candidates.sorted(by: { $0.count > $1.count }) {
            let masked = maskIdentifier(secret)
            result = result.replacingOccurrences(of: secret, with: masked)
        }
        return result
    }

    private static func collectSecrets(from snapshot: Snapshot) -> [String] {
        var secrets: [String] = [
            snapshot.status.imei,
            snapshot.status.phoneNumber,
            snapshot.manualPhoneNumber,
            snapshot.esim.eid,
        ]
        secrets.append(contentsOf: snapshot.esim.profiles.map(\.iccid))
        return secrets.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // MARK: - 生成报告

    static func buildReport(from snapshot: Snapshot, generatedAt: Date = Date()) -> String {
        let secrets = collectSecrets(from: snapshot)
        let status = snapshot.status
        let net = snapshot.network

        let maskedPhone = maskIdentifier(status.phoneNumber)
        let maskedManualPhone = maskIdentifier(snapshot.manualPhoneNumber)
        let phoneLine: String
        if !maskedPhone.isEmpty {
            let sourceSuffix = status.phoneNumberSource.isEmpty ? "" : " (\(status.phoneNumberSource))"
            phoneLine = "\(maskedPhone)\(sourceSuffix)"
        } else if !maskedManualPhone.isEmpty {
            phoneLine = "\(maskedManualPhone) (手动填写)"
        } else {
            phoneLine = "-"
        }

        var lines: [String] = []
        lines.append("# DJI 4G Manager 诊断日志")
        lines.append("")

        lines.append("## 1. 应用与系统信息")
        lines.append("- 生成时间: \(reportDateFormatter.string(from: generatedAt))")
        lines.append("- 应用版本: \(snapshot.appVersion)")
        lines.append("- 系统版本: \(snapshot.osVersion)")
        lines.append("- 架构: \(snapshot.architecture)")
        lines.append("")

        lines.append("## 2. 模块状态")
        lines.append("- 连接阶段: \(snapshot.phaseDescription)")
        lines.append("- 检测代际: \(orDash(snapshot.detectedGeneration))")
        lines.append("- 制造商: \(orDash(status.manufacturer))")
        lines.append("- 型号: \(orDash(status.model))")
        lines.append("- 固件版本: \(orDash(status.revision))")
        lines.append("- IMEI: \(orDash(maskIdentifier(status.imei)))")
        lines.append("- 本机号码: \(phoneLine)")
        lines.append("- SIM 状态: \(orDash(status.simState))")
        lines.append("- 信号: \(status.signalDescription)")
        lines.append("- 运营商: \(orDash(status.operatorName))")
        lines.append("- 网络制式: \(orDash(status.networkMode))")
        lines.append("- 频段 / 信道: \(orDash(status.band)) / \(orDash(status.channel))")
        lines.append("- USB 模式: \(status.usbNetMode) (\(status.usbNetModeDescription))")
        lines.append("- USB 配置: \(orDash(redact(status.usbConfig, secrets: secrets)))")
        lines.append("- 模块 IP: \(orDash(status.ipAddress))")
        lines.append("- 最近错误: \(orDash(snapshot.lastError.map { redact($0, secrets: secrets) }))")
        lines.append("")

        lines.append("## 3. 网络状态")
        lines.append("- 路径状态: \(orDash(net.pathStatus))")
        lines.append("- 活动网卡: \(orDash(net.activeInterface))")
        lines.append("- 网卡可用: \(net.isAvailable ? "是" : "否")")
        lines.append("- 模块为默认出口: \(net.usingModuleAsDefault ? "是" : "否")")
        lines.append("- 默认路由网卡: \(orDash(net.defaultRouteInterface))")
        lines.append("- 默认网关: \(orDash(net.defaultGateway))")
        lines.append("- 会话流量 RX/TX: \(net.sessionRX) / \(net.sessionTX) bytes")
        if net.interfaces.isEmpty {
            lines.append("- 系统网卡列表: (空)")
        } else {
            lines.append("- 系统网卡列表:")
            for iface in net.interfaces {
                lines.append("  - \(iface.name): status=\(orDash(iface.status)), ipv4=\(orDash(iface.ipv4))")
            }
        }
        if snapshot.networkServices.isEmpty {
            lines.append("- 网络服务列表: (空)")
        } else {
            lines.append("- 网络服务列表:")
            for service in snapshot.networkServices {
                lines.append("  - \(service.name) | port=\(orDash(service.port)) | device=\(orDash(service.device))")
            }
        }
        lines.append("")

        lines.append("## 4. PDP 上下文")
        if snapshot.pdp.contexts.isEmpty && snapshot.pdp.activeIDs.isEmpty && snapshot.pdp.addresses.isEmpty {
            lines.append("- (无)")
        } else {
            let activeList = snapshot.pdp.activeIDs.sorted().map(String.init).joined(separator: ", ")
            lines.append("- 已激活 CID: \(orDash(activeList))")
            for ctx in snapshot.pdp.contexts {
                let ip = snapshot.pdp.addresses[ctx.id] ?? "-"
                lines.append("  - CID \(ctx.id): pdn=\(orDash(ctx.pdn)), apn=\(orDash(ctx.apn)), ip=\(orDash(ip))")
            }
            for cid in snapshot.pdp.addresses.keys.sorted() where !snapshot.pdp.contexts.contains(where: { $0.id == cid }) {
                lines.append("  - CID \(cid): ip=\(orDash(snapshot.pdp.addresses[cid]))")
            }
        }
        lines.append("")

        lines.append("## 5. eSIM 与短信概要")
        lines.append("- eUICC AID: \(orDash(snapshot.esim.detectedAID))")
        lines.append("- EID: \(orDash(maskIdentifier(snapshot.esim.eid)))")
        lines.append("- Profile 数量: \(snapshot.esim.profiles.count)")
        for profile in snapshot.esim.profiles {
            let provider = orDash(profile.serviceProvider)
            let maskedICCID = maskIdentifier(profile.iccid)
            lines.append("  - \(profile.state) | ICCID=\(orDash(maskedICCID)) | Provider=\(provider)")
        }
        lines.append("- eSIM 错误: \(orDash(snapshot.esim.lastError.map { redact($0, secrets: secrets) }))")
        lines.append("- 短信数量: \(snapshot.smsCount)（不含短信正文与发件人号码）")
        lines.append("")

        lines.append("## 6. 最近运行事件（最多 \(maxEventsInReport) 条）")
        let recentEvents = snapshot.events.suffix(maxEventsInReport)
        if recentEvents.isEmpty {
            lines.append("- (无)")
        } else {
            for event in recentEvents {
                let time = reportDateFormatter.string(from: event.date)
                let message = redact(event.message, secrets: secrets)
                lines.append("- [\(time)] [\(event.category)] \(message)")
            }
        }
        lines.append("")

        lines.append("## 7. 最近 AT 指令记录（最多 \(maxATEntriesInReport) 条）")
        let recentAT = snapshot.atLog.suffix(maxATEntriesInReport)
        if recentAT.isEmpty {
            lines.append("- (无)")
        } else {
            for entry in recentAT {
                let time = reportDateFormatter.string(from: entry.date)
                let cmd = redact(entry.command, secrets: secrets)
                let resp = redact(entry.response, secrets: secrets)
                    .replacingOccurrences(of: "\r\n", with: " | ")
                    .replacingOccurrences(of: "\n", with: " | ")
                lines.append("- [\(time)] `\(cmd)` → \(resp)")
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - GitHub Issue URL

    static func buildIssueURL(
        report: String,
        summary: String? = nil,
        appVersion: String = AppUpdater.currentVersion
    ) -> (url: URL, truncated: Bool) {
        let baseURLString = "https://github.com/\(AppUpdater.repo)/issues/new"
        let title = "日志上报：DJI 4G Manager \(appVersion)"

        let fullBody = """
        ### 问题描述
        <!-- 请简要描述你遇到的问题及复现步骤 -->

        <details>
        <summary>诊断日志（已自动脱敏）</summary>

        ```text
        \(report)
        ```

        </details>
        """

        if let url = makeURL(base: baseURLString, title: title, body: fullBody),
           url.absoluteString.count <= maxIssueURLLength {
            return (url, false)
        }

        // 若完整日志导致 URL 过长，保留摘要片段并提示用户粘贴剪贴板中的完整日志。
        var maxSnippetLength = 2000
        while maxSnippetLength >= 0 {
            let source = summary ?? report
            let snippet = source.count > maxSnippetLength
                ? String(source.prefix(maxSnippetLength)) + "\n…（已截断）"
                : source
            let shortBody = """
            ### 问题描述
            <!-- 请简要描述你遇到的问题及复现步骤 -->

            > \(truncatedClipboardNotice)

            <details>
            <summary>诊断日志摘要（已自动脱敏）</summary>

            ```text
            \(snippet)
            ```

            </details>
            """

            if let url = makeURL(base: baseURLString, title: title, body: shortBody),
               url.absoluteString.count <= maxIssueURLLength {
                return (url, true)
            }
            maxSnippetLength -= 400
        }

        let minimalBody = """
        ### 问题描述
        <!-- 请简要描述你遇到的问题及复现步骤 -->

        > \(truncatedClipboardNotice)
        """
        let fallbackURL = makeURL(base: baseURLString, title: title, body: minimalBody)
            ?? URL(string: baseURLString)!
        return (fallbackURL, true)
    }

    // MARK: - 界面操作

    @MainActor
    static func openGitHubIssue(with snapshot: Snapshot) -> String {
        let report = buildReport(from: snapshot)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)

        let (url, truncated) = buildIssueURL(report: report, appVersion: snapshot.appVersion)
        let opened = NSWorkspace.shared.open(url)
        if !opened {
            return "无法打开浏览器，完整诊断日志已复制到剪贴板。"
        }
        if truncated {
            return "已打开 GitHub 问题页面；日志较长，完整内容已复制到剪贴板，请直接粘贴（⌘V）。"
        }
        return "已打开 GitHub 问题页面，完整脱敏日志也已复制到剪贴板。"
    }

    @MainActor
    static func exportLogFile(with snapshot: Snapshot) -> String? {
        let report = buildReport(from: snapshot)
        let panel = NSSavePanel()
        panel.title = "导出诊断日志"
        panel.nameFieldStringValue = "DJI4GManager-log-\(fileNameDateFormatter.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        do {
            try Data(report.utf8).write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return "诊断日志已导出到「\(url.lastPathComponent)」。"
        } catch {
            return "导出诊断日志失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 工具

    static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    private static func makeURL(base: String, title: String, body: String) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
        ]
        return components.url
    }

    private static func orDash(_ value: String?) -> String {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return "-"
        }
        return value
    }
}
