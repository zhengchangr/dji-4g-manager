import Foundation
import AppKit
import Network
import Observation
import UserNotifications

@MainActor
@Observable
final class AppState {
    enum Phase: Equatable {
        case searching
        case connected
        case switching
        case gen2Only
        case failed(String)
    }

    var phase: Phase = .searching
    /// 当前识别到的模块代际（未插模块时为 nil）。
    var detectedGeneration: DJIModuleGeneration?
    var status = ModuleStatus()
    var pdp = PDPStatus()
    var network = NetworkSnapshot()
    var networkServices: [NetworkServiceInfo] = []
    var messages: [SMSMessage] = []
    var esim = ESIMState()
    var lastError: String?
    var isRefreshing = false
    var autoPollSMS = true
    var notificationsEnabled = true
    var refreshInterval: TimeInterval = 4
    var currentSpeedDown: Double?
    var currentSpeedUp: Double?
    var esimBusy = false
    var manualPhoneNumber: String {
        didSet {
            UserDefaults.standard.set(manualPhoneNumber, forKey: "manualPhoneNumber")
        }
    }
    var showInDock: Bool {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: "showInDock")
            NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
        }
    }

    struct ATLogEntry: Identifiable {
        let id = UUID()
        var command: String
        var response: String
        var date: Date
    }
    var atLog: [ATLogEntry] = []

    struct EventLogEntry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let category: String
        let message: String
    }
    var eventLog: [EventLogEntry] = []
    var logReportFeedback: String?

    private static let maxEventLogEntries = 200

    /// 系统唤醒后自动恢复 4G 网络时的进度状态（为 nil 表示当前未在恢复）。
    struct WakeRecoveryProgress: Equatable {
        var step: String
        var progress: Double
    }
    var wakeRecovery: WakeRecoveryProgress?

    /// 软件更新流程的当前状态。
    enum UpdatePhase {
        case idle
        case checking
        case found(AppUpdater.UpdateInfo)
        case downloading
        case downloaded(AppUpdater.UpdateInfo, URL)
        case installing
        case upToDate
        case failed(String)
    }
    var updatePhase: UpdatePhase = .idle

    private let session = ModemSession()
    private var detectionTask: Task<Void, Never>?
    private var wakeResumeTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSystemSleeping = false
    private var hadActiveNetworkBeforeSleep = false
    private var pathMonitor: NWPathMonitor?
    private var lastCounters: (rx: UInt64, tx: UInt64, date: Date)?
    private var lastSMSPoll = Date.distantPast
    private var seenSMSIDs = Set<Int>()
    private var activeESIMChannel: UInt8?
    private var latestPathStatus = "未检测"
    private var hasLoadedStaticStatus = false

    init() {
        manualPhoneNumber = UserDefaults.standard.string(forKey: "manualPhoneNumber") ?? ""
        showInDock = UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? false
    }

    var isConnected: Bool {
        phase == .connected
    }

    /// 是否只检测到二代模块（无一代管理通道）。
    var isGen2Only: Bool {
        phase == .gen2Only
    }

    /// 页面展示的号码：优先模块读到的，其次手动填写的。
    var displayPhoneNumber: String {
        status.phoneNumber.isEmpty ? manualPhoneNumber : status.phoneNumber
    }

    /// 与模块网卡对应的系统网络服务（用于把默认出口切到模块）。
    var moduleService: NetworkServiceInfo? {
        if !network.activeInterface.isEmpty {
            if let match = networkServices.first(where: { $0.device == network.activeInterface }) {
                return match
            }
        }
        return networkServices.first { $0.port.lowercased().contains("baiwang") }
    }

    // MARK: - 生命周期

    func start() {
        guard detectionTask == nil else { return }
        recordEvent("lifecycle", "应用启动（版本 \(AppUpdater.currentVersion)）")
        requestNotificationPermission()
        startPathMonitor()
        startPowerObservers()
        detectionTask = Task { [weak self] in
            await self?.detectionLoop()
        }
    }

    /// 监听系统休眠与唤醒：
    /// 合盖休眠前必须同步释放 libusb 接口句柄，避免 macOS 挂起/恢复 USB 复合设备时冲突导致模块与网卡一起掉线；
    /// 开盖唤醒后留出短暂窗口让内核先完成 USB 重新枚举与网卡挂载，再恢复管理口连接。
    private func startPowerObservers() {
        guard workspaceObservers.isEmpty else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        let sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemWillSleep()
            }
        }

        let wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemDidWake()
            }
        }

        let terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.session.closeSync()
            }
        }

        workspaceObservers = [sleepObserver, wakeObserver, terminateObserver]
    }

    func handleSystemWillSleep() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        wakeRecovery = nil
        if network.isAvailable || status.usbNetMode == 1 {
            hadActiveNetworkBeforeSleep = true
        }
        recordEvent("power", "系统即将休眠，释放 USB 会话（休眠前网络活跃：\(hadActiveNetworkBeforeSleep)）")
        isSystemSleeping = true
        session.closeSync()
        lastCounters = nil
        currentSpeedDown = nil
        currentSpeedUp = nil
    }

    func handleSystemDidWake(delay: Duration = .seconds(2)) {
        wakeResumeTask?.cancel()
        isSystemSleeping = true
        let needsNetworkCheck = hadActiveNetworkBeforeSleep
        hadActiveNetworkBeforeSleep = false
        recordEvent("power", "系统已唤醒（需要检查 4G 网络：\(needsNetworkCheck)）")
        if needsNetworkCheck {
            wakeRecovery = WakeRecoveryProgress(step: "电脑已唤醒，正在等待系统恢复 USB 连接…", progress: 0.15)
        }
        wakeResumeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.isSystemSleeping = false
            if needsNetworkCheck {
                await self.verifyAndRecoverNetworkAfterWake()
            }
        }
    }

    /// 唤醒后检测大疆一代模块的 CDC ECM 网卡（Baiwang）是否卡在 media inactive：
    /// 若休眠前处于上网状态，但唤醒后网卡未自动恢复，则自动重启模块（AT+CFUN=1,1）或重置 USB，
    /// 触发 macOS 重新挂载网卡并重新获取 DHCP IP，同时通过 wakeRecovery 展示进度。
    private func verifyAndRecoverNetworkAfterWake() async {
        wakeRecovery = WakeRecoveryProgress(step: "正在检查 4G 网卡状态…", progress: 0.25)

        for attempt in 0 ..< 2 {
            guard !Task.isCancelled, !isSystemSleeping else {
                wakeRecovery = nil
                return
            }
            refreshNetworkState()
            if network.isAvailable {
                recordEvent("wake", "唤醒后 4G 网卡已正常就绪")
                wakeRecovery = nil
                return
            }
            if attempt == 0 {
                wakeRecovery = WakeRecoveryProgress(step: "正在等待 4G 网卡就绪…", progress: 0.35)
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }

        guard !Task.isCancelled, !isSystemSleeping else {
            wakeRecovery = nil
            return
        }
        guard LibusbTransport.presentGenerations().contains(.gen1) else {
            recordEvent("wake", "唤醒后未检测到一代模块，取消自动恢复")
            wakeRecovery = nil
            return
        }

        recordEvent("wake", "检测到 4G 网卡掉线，尝试重启模块恢复")
        wakeRecovery = WakeRecoveryProgress(step: "检测到 4G 网卡掉线，正在重启模块以恢复网络…", progress: 0.45)

        if !session.isConnected {
            await connect()
        }

        var triggeredRecovery = false
        if session.isConnected {
            do {
                try await session.run { try ATClient.reboot(transport: $0) }
                phase = .switching
                await session.close()
                lastError = nil
                triggeredRecovery = true
            } catch {
                await session.close()
            }
        }

        if !triggeredRecovery {
            if LibusbTransport.resetPresentDevice() {
                phase = .switching
                lastError = nil
                triggeredRecovery = true
            }
        }

        guard triggeredRecovery else {
            wakeRecovery = nil
            let message = "唤醒后无法自动恢复模块，请尝试重新插拔 USB 线。"
            lastError = message
            recordEvent("wake", message)
            return
        }

        // 模块软重启/重新枚举通常需要 10~15 秒，持续检测直到 Baiwang 网卡重新 active。
        let maxChecks = 24
        for stepIndex in 1 ... maxChecks {
            guard !Task.isCancelled, !isSystemSleeping else {
                wakeRecovery = nil
                return
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, !isSystemSleeping else {
                wakeRecovery = nil
                return
            }

            refreshNetworkState()
            if network.isAvailable {
                recordEvent("wake", "唤醒后 4G 网络已自动恢复（耗时约 \(stepIndex) 秒）")
                wakeRecovery = WakeRecoveryProgress(step: "4G 网络已恢复", progress: 1.0)
                lastError = nil
                try? await Task.sleep(for: .milliseconds(900))
                if !Task.isCancelled {
                    wakeRecovery = nil
                }
                return
            }

            let fraction = 0.45 + (0.50 * Double(stepIndex) / Double(maxChecks))
            let deviceBack = LibusbTransport.presentGenerations().contains(.gen1)
            let message = (stepIndex >= 4 && deviceBack)
                ? "模块已重新上线，正在等待 4G 网卡恢复连接…"
                : "正在重启模块并重新枚举 USB 接口…"
            wakeRecovery = WakeRecoveryProgress(step: message, progress: min(0.95, fraction))
        }

        wakeRecovery = nil
        let timeoutMessage = "自动恢复 4G 网络超时，请尝试重新插拔模块或在「上网」页点击仅重启。"
        lastError = timeoutMessage
        recordEvent("wake", timeoutMessage)
    }

    // MARK: - 软件更新

    func checkForUpdates() async {
        updatePhase = .checking
        do {
            let releases = try await AppUpdater.fetchReleases()
            if let update = AppUpdater.pickUpdate(from: releases) {
                updatePhase = .found(update)
            } else {
                updatePhase = .upToDate
            }
        } catch {
            let message = "无法检查更新：\(error.localizedDescription)"
            updatePhase = .failed(message)
            recordEvent("update", message)
        }
    }

    func downloadUpdate(_ update: AppUpdater.UpdateInfo) async {
        updatePhase = .downloading
        do {
            let stagedApp = try await AppUpdater.prepareUpdate(update)
            updatePhase = .downloaded(update, stagedApp)
        } catch {
            let message = "下载失败：\(error.localizedDescription)"
            updatePhase = .failed(message)
            recordEvent("update", message)
        }
    }

    func installUpdate(_ update: AppUpdater.UpdateInfo, stagedApp: URL) {
        do {
            try AppUpdater.scheduleInstall(stagedApp: stagedApp)
            updatePhase = .installing
            recordEvent("update", "已安排安装更新：\(update.tagName)")
        } catch {
            let message = "安装失败：\(error.localizedDescription)"
            updatePhase = .failed(message)
            recordEvent("update", message)
        }
    }

    // MARK: - 轮询

    private func detectionLoop() async {
        while !Task.isCancelled {
            if isSystemSleeping {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let generations = LibusbTransport.presentGenerations()
            if generations.contains(.gen1) {
                detectedGeneration = .gen1
                if !session.isConnected {
                    await connect()
                }
                if isConnected {
                    await refreshAll()
                }
            } else if generations.contains(.gen2) {
                detectedGeneration = .gen2
                if session.isConnected {
                    await session.close()
                }
                if phase != .gen2Only {
                    phase = .gen2Only
                    status = ModuleStatus()
                    lastError = nil
                    hasLoadedStaticStatus = false
                    recordEvent("usb", "检测到二代模块（无管理口通道）")
                }
                refreshNetworkState()
            } else {
                detectedGeneration = nil
                if session.isConnected {
                    await session.close()
                }
                hasLoadedStaticStatus = false
                if phase != .searching {
                    phase = .searching
                    status = ModuleStatus()
                    network = NetworkSnapshot()
                    networkServices = []
                    lastCounters = nil
                    recordEvent("usb", "模块已断开，等待重新连接")
                }
            }
            let sleepSeconds = isConnected ? max(2, refreshInterval) : 2
            try? await Task.sleep(for: .seconds(sleepSeconds))
        }
    }

    private func connect() async {
        do {
            try await session.connect(LibusbTransport())
            hasLoadedStaticStatus = false
            phase = .connected
            recordEvent("usb", "已连接一代模块管理口")
        } catch {
            phase = .searching
            recordEvent("usb", "连接模块失败：\(error.localizedDescription)")
        }
    }

    func refreshAll() async {
        guard isConnected else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let cached = hasLoadedStaticStatus ? status : nil
            status = try await session.run { try ATClient.refreshStatus(transport: $0, cachedStatic: cached) }
            hasLoadedStaticStatus = true
            pdp = try await session.run { try ATClient.queryPDPStatus(transport: $0) }
            lastError = nil
        } catch let error as ModemError where error.isTransportFailure {
            lastError = error.localizedDescription
            hasLoadedStaticStatus = false
            phase = .searching
            recordEvent("refresh", "传输故障，关闭会话：\(error.localizedDescription)")
            await session.close()
        } catch {
            lastError = error.localizedDescription
            recordEvent("refresh", "刷新状态失败：\(error.localizedDescription)")
        }

        refreshNetworkState()

        if autoPollSMS, Date().timeIntervalSince(lastSMSPoll) > 15 {
            lastSMSPoll = Date()
            await refreshSMS()
        }
    }

    /// 刷新模块网卡、系统网络服务与实时流量。
    private func refreshNetworkState() {
        var snapshot = NetworkMonitor.snapshot()
        snapshot.pathStatus = latestPathStatus
        network = snapshot
        networkServices = NetworkMonitor.services()
        updateSpeeds()
    }

    private func updateSpeeds() {
        guard !network.activeInterface.isEmpty,
              let counter = network.counters[network.activeInterface] else {
            currentSpeedDown = nil
            currentSpeedUp = nil
            return
        }
        let now = Date()
        if let last = lastCounters {
            let elapsed = now.timeIntervalSince(last.date)
            if elapsed > 0.5, counter.rx >= last.rx, counter.tx >= last.tx {
                currentSpeedDown = Double(counter.rx - last.rx) / elapsed
                currentSpeedUp = Double(counter.tx - last.tx) / elapsed
            } else if counter.rx < last.rx || counter.tx < last.tx {
                currentSpeedDown = nil
                currentSpeedUp = nil
            }
        }
        lastCounters = (counter.rx, counter.tx, now)
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let text: String
            switch path.status {
            case .satisfied: text = "已连接互联网"
            case .requiresConnection: text = "需要连接"
            case .unsatisfied: text = "无互联网"
            @unknown default: text = "未知"
            }
            Task { @MainActor [weak self] in
                self?.latestPathStatus = text
                self?.network.pathStatus = text
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.dji4gmanager.pathmonitor"))
        pathMonitor = monitor
    }

    // MARK: - 用户操作：模式与重启

    func setUSBNetMode(_ mode: Int) async {
        guard isConnected else { return }
        do {
            try await session.run { try ATClient.setUSBNetMode(transport: $0, mode: mode) }
            status.usbNetMode = mode
            phase = .switching
            await session.close()
            lastError = "已切换，模块正在重启并重新枚举 USB 接口…"
            recordEvent("modem", "切换 USB 模式为 \(mode)")
        } catch {
            lastError = error.localizedDescription
            recordEvent("modem", "切换 USB 模式 \(mode) 失败：\(error.localizedDescription)")
        }
    }

    func rebootModule() async {
        guard isConnected else { return }
        do {
            try await session.run { try ATClient.reboot(transport: $0) }
            phase = .switching
            await session.close()
            lastError = "模块已重启，等待重新连接…"
            recordEvent("modem", "手动触发模块重启")
        } catch {
            lastError = error.localizedDescription
            recordEvent("modem", "模块重启失败：\(error.localizedDescription)")
        }
    }

    /// 把系统默认出口切换到模块网卡（调整网络服务顺序，需要输入 Mac 密码授权）。
    func makeModuleDefaultRoute() async {
        networkServices = NetworkMonitor.services()
        guard let service = moduleService else {
            let message = "没有找到模块对应的网络服务（Baiwang / \(network.activeInterface)），请先确认模块网卡已就绪。"
            lastError = message
            recordEvent("network", message)
            return
        }
        do {
            try NetworkMonitor.setDefaultService(service.name, allServices: networkServices)
            lastError = "已把「\(service.name)」设为默认网络出口，正在生效…"
            recordEvent("network", "已将「\(service.name)」设为默认网络出口")
            var snapshot = NetworkMonitor.snapshot()
            snapshot.pathStatus = latestPathStatus
            network = snapshot
        } catch {
            lastError = error.localizedDescription
            recordEvent("network", "切换默认网络出口失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 短信

    func refreshSMS() async {
        guard isConnected else { return }
        do {
            let fresh = try await session.run { try ATClient.listSMS(transport: $0) }
            if notificationsEnabled {
                for message in fresh where message.isIncoming && !seenSMSIDs.contains(message.id) {
                    postNotification(title: "新短信", body: "\(message.phoneNumber)：\(message.text)")
                }
            }
            for message in fresh {
                seenSMSIDs.insert(message.id)
            }
            messages = fresh
        } catch {
            lastError = error.localizedDescription
        }
    }

    func sendSMS(to phoneNumber: String, text: String) async throws {
        guard isConnected else { throw ModemError.notOpen }
        try await session.run { try ATClient.sendSMS(transport: $0, to: phoneNumber, text: text) }
        await refreshSMS()
    }

    func deleteSMS(at index: Int) async {
        guard isConnected else { return }
        do {
            try await session.run { try ATClient.deleteSMS(transport: $0, index: index) }
            messages.removeAll { $0.id == index }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - eSIM

    func refreshESIM() async {
        guard isConnected else { return }
        esimBusy = true
        defer { esimBusy = false }
        var state = ESIMState()

        do {
            try await session.run { transport in
                for candidate in ATClient.euiccAIDs {
                    do {
                        let channel = try ATClient.openEUICCChannel(transport: transport, aid: candidate.aid)
                        defer { try? ATClient.closeEUICCChannel(transport: transport, channel: channel) }
                        if candidate.name == "ISD-R" {
                            state.eid = try ESIMProtocol.getEID(transport: transport, channel: channel)
                            state.profiles = try ESIMProtocol.getProfilesInfo(transport: transport, channel: channel)
                        }
                        state.detectedAID = candidate.name
                        break
                    } catch {
                        continue
                    }
                }
            }
            esim = state
        } catch {
            state.lastError = error.localizedDescription
            esim = state
        }
    }

    func enableProfile(iccid: String) async {
        await runProfileCommand("enable", iccid: iccid) { transport, channel in
            try ESIMProtocol.enableProfile(transport: transport, channel: channel, iccid: iccid)
        }
    }

    func disableProfile(iccid: String) async {
        await runProfileCommand("disable", iccid: iccid) { transport, channel in
            try ESIMProtocol.disableProfile(transport: transport, channel: channel, iccid: iccid)
        }
    }

    func deleteProfile(iccid: String) async {
        await runProfileCommand("delete", iccid: iccid) { transport, channel in
            try ESIMProtocol.deleteProfile(transport: transport, channel: channel, iccid: iccid)
        }
    }

    func renameProfile(iccid: String, nickname: String) async {
        await runProfileCommand("rename", iccid: iccid) { transport, channel in
            try ESIMProtocol.setNickname(transport: transport, channel: channel, iccid: iccid, nickname: nickname)
        }
    }

    private func runProfileCommand(
        _ operation: String,
        iccid: String,
        body: @escaping (any ModemTransport, UInt8) throws -> Void
    ) async {
        guard isConnected else { return }
        do {
            try await session.run { transport in
                guard let aid = ATClient.euiccAIDs.first(where: { $0.name == "ISD-R" })?.aid else { return }
                let channel = try ATClient.openEUICCChannel(transport: transport, aid: aid)
                defer { try? ATClient.closeEUICCChannel(transport: transport, channel: channel) }
                try body(transport, channel)
            }
            await refreshESIM()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - AT 透传

    func runAT(_ command: String) async -> String {
        guard isConnected else {
            let message = "模块未连接"
            atLog.append(ATLogEntry(command: command, response: message, date: Date()))
            return message
        }
        do {
            let response = try await session.run { try ATClient.execute(transport: $0, command: command) }
            atLog.append(ATLogEntry(command: command, response: response, date: Date()))
            return response
        } catch {
            atLog.append(ATLogEntry(command: command, response: error.localizedDescription, date: Date()))
            return error.localizedDescription
        }
    }

    // MARK: - 诊断日志与上报

    func recordEvent(_ category: String, _ message: String) {
        eventLog.append(EventLogEntry(date: Date(), category: category, message: message))
        if eventLog.count > Self.maxEventLogEntries {
            eventLog.removeFirst(eventLog.count - Self.maxEventLogEntries)
        }
    }

    var phaseDescription: String {
        switch phase {
        case .searching: "searching"
        case .connected: "connected"
        case .switching: "switching"
        case .gen2Only: "gen2Only"
        case .failed(let message): "failed(\(message))"
        }
    }

    func diagnosticSnapshot() -> DiagnosticLogReporter.Snapshot {
        DiagnosticLogReporter.Snapshot(
            appVersion: AppUpdater.currentVersion,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: DiagnosticLogReporter.currentArchitecture,
            phaseDescription: phaseDescription,
            detectedGeneration: detectedGeneration?.displayName ?? "",
            status: status,
            manualPhoneNumber: manualPhoneNumber,
            pdp: pdp,
            network: network,
            networkServices: networkServices,
            esim: esim,
            smsCount: messages.count,
            lastError: lastError,
            events: eventLog,
            atLog: atLog
        )
    }

    func reportLogsToGitHub() {
        recordEvent("log", "用户发起 GitHub 日志上报")
        logReportFeedback = DiagnosticLogReporter.openGitHubIssue(with: diagnosticSnapshot())
    }

    func exportDiagnosticLog() {
        if let feedback = DiagnosticLogReporter.exportLogFile(with: diagnosticSnapshot()) {
            logReportFeedback = feedback
        }
    }

    // MARK: - 通知

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
