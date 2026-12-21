import XCTest
@testable import DJI4GManager

final class DiagnosticLogReporterTests: XCTestCase {

    func testMaskIdentifier() {
        XCTAssertEqual(DiagnosticLogReporter.maskIdentifier(""), "")
        XCTAssertEqual(DiagnosticLogReporter.maskIdentifier("   "), "")
        XCTAssertEqual(DiagnosticLogReporter.maskIdentifier("123456"), "[REDACTED]")
        XCTAssertEqual(DiagnosticLogReporter.maskIdentifier("860123456789012"), "8601*********12")
        XCTAssertEqual(DiagnosticLogReporter.maskIdentifier("13800138000"), "1380*****00")
        XCTAssertEqual(
            DiagnosticLogReporter.maskIdentifier("89049032000001234567890123456789"),
            "8904**************************89"
        )
    }

    func testBuildReportRedactsSecretsAndExcludesSMSContent() {
        let imei = "860123456789012"
        let phone = "13800138000"
        let manualPhone = "13911112222"
        let eid = "89049032000001234567890123456789"
        let iccid = "89860118801234567890"

        var status = ModuleStatus()
        status.isPresent = true
        status.manufacturer = "Quectel"
        status.model = "EG91"
        status.imei = imei
        status.phoneNumber = phone
        status.phoneNumberSource = "AT+CNUM"
        status.simState = "READY"
        status.signalLevel = 20
        status.operatorName = "China Mobile"
        status.usbNetMode = 1

        let esim = ESIMState(
            eid: eid,
            detectedAID: "ISD-R",
            profiles: [
                ESIMProfile(iccid: iccid, name: "Main", state: "Enabled", serviceProvider: "CMCC", isDefault: true)
            ]
        )

        let now = Date(timeIntervalSince1970: 1_766_294_400)
        let snapshot = DiagnosticLogReporter.Snapshot(
            appVersion: "0.2.7",
            osVersion: "Version 26.0 (Build 25A123)",
            architecture: "arm64",
            phaseDescription: "connected",
            detectedGeneration: "一代",
            status: status,
            manualPhoneNumber: manualPhone,
            pdp: PDPStatus(
                contexts: [PDPContextInfo(id: 1, pdn: "IP", apn: "cmnet")],
                activeIDs: [1],
                addresses: [1: "10.0.0.2"]
            ),
            network: NetworkSnapshot(
                interfaces: [MacInterfaceInfo(name: "en5", status: "active", ipv4: "192.168.42.10")],
                defaultRouteInterface: "en5",
                defaultGateway: "192.168.42.1",
                activeInterface: "en5",
                isAvailable: true,
                usingModuleAsDefault: true,
                sessionRX: 1024,
                sessionTX: 512,
                pathStatus: "已连接互联网"
            ),
            networkServices: [NetworkServiceInfo(name: "Baiwang", port: "Baiwang USB", device: "en5")],
            esim: esim,
            smsCount: 5,
            lastError: "查询 \(imei) 失败，号码 \(manualPhone)",
            events: [AppState.EventLogEntry(date: now, category: "test", message: "涉及 \(phone) 与 \(iccid)")],
            atLog: [AppState.ATLogEntry(command: "AT+CGSN", response: "\(imei)\r\nOK", date: now)]
        )

        let report = DiagnosticLogReporter.buildReport(from: snapshot, generatedAt: now)

        // 原始敏感标识不得出现在报告中
        for secret in [imei, phone, manualPhone, eid, iccid] {
            XCTAssertFalse(report.contains(secret), "Expected report to redact \(secret)")
        }

        // 脱敏后的标识和短信数量应当存在
        XCTAssertTrue(report.contains(DiagnosticLogReporter.maskIdentifier(imei)))
        XCTAssertTrue(report.contains(DiagnosticLogReporter.maskIdentifier(phone)))
        XCTAssertTrue(report.contains(DiagnosticLogReporter.maskIdentifier(manualPhone)))
        XCTAssertTrue(report.contains(DiagnosticLogReporter.maskIdentifier(eid)))
        XCTAssertTrue(report.contains(DiagnosticLogReporter.maskIdentifier(iccid)))
        XCTAssertTrue(report.contains("短信数量: 5"))
    }

    func testBuildIssueURLNormalReport() {
        let report = "# DJI 4G Manager 诊断日志\n- 应用版本: 0.2.7"
        let result = DiagnosticLogReporter.buildIssueURL(report: report, appVersion: "0.2.7")

        XCTAssertFalse(result.truncated)
        let components = URLComponents(url: result.url, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.scheme, "https")
        XCTAssertEqual(components?.host, "github.com")
        XCTAssertEqual(components?.path, "/zhengchangr/dji-4g-manager/issues/new")

        let title = components?.queryItems?.first(where: { $0.name == "title" })?.value
        let body = components?.queryItems?.first(where: { $0.name == "body" })?.value
        XCTAssertEqual(title, "日志上报：DJI 4G Manager 0.2.7")
        XCTAssertTrue(body?.contains(report) == true)
    }

    func testBuildIssueURLTruncatesLongReport() {
        let longReport = String(repeating: "AT+CSQ -> +CSQ: 20,99 OK\n", count: 700)
        XCTAssertGreaterThan(longReport.count, 15_000)

        let result = DiagnosticLogReporter.buildIssueURL(report: longReport, appVersion: "0.2.7")

        XCTAssertTrue(result.truncated)
        XCTAssertLessThanOrEqual(result.url.absoluteString.count, 6000)

        let components = URLComponents(url: result.url, resolvingAgainstBaseURL: false)
        let body = components?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertTrue(body.contains("⌘V"))
    }
}
