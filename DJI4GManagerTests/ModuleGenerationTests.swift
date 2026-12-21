import XCTest
@testable import DJI4GManager

final class ModuleGenerationTests: XCTestCase {

    func testProductIDsMatchDJIModules() {
        XCTAssertEqual(DJIModuleGeneration.gen1.productID, 0x4006)
        XCTAssertEqual(DJIModuleGeneration.gen2.productID, 0x4009)
        XCTAssertEqual(DJIModuleGeneration.allCases.count, 2)
    }

    func testDisplayTextShowsGenerationAndUSBIdentifier() {
        XCTAssertEqual(DJIModuleGeneration.gen1.displayName, "一代")
        XCTAssertEqual(DJIModuleGeneration.gen2.displayName, "二代")
        XCTAssertEqual(DJIModuleGeneration.gen1.usbID, "2ca3:4006")
        XCTAssertEqual(DJIModuleGeneration.gen2.usbID, "2ca3:4009")
        XCTAssertEqual(DJIModuleGeneration.gen1.detailText, "一代模块（2ca3:4006）")
        XCTAssertEqual(DJIModuleGeneration.gen2.detailText, "二代模块（2ca3:4009）")
    }

    func testFatalUSBErrorIncludesSleepWakeErrors() {
        for code: Int32 in [-1, -4, -5, -9, -99] {
            XCTAssertTrue(LibusbTransport.isFatalUSBError(code), "Expected \(code) to be fatal")
        }
        XCTAssertFalse(LibusbTransport.isFatalUSBError(0))
        XCTAssertFalse(LibusbTransport.isFatalUSBError(-7))
    }

    func testModemSessionCloseSyncReturnsWhenQueueIsBlocked() async throws {
        final class BlockingTransport: ModemTransport {
            var isOpen = false
            var didClose = false
            let commandStarted = DispatchSemaphore(value: 0)
            let releaseCommand = DispatchSemaphore(value: 0)

            func open() throws { isOpen = true }
            func close() {
                isOpen = false
                didClose = true
            }
            func command(_ command: String, timeout: TimeInterval) throws -> String {
                commandStarted.signal()
                releaseCommand.wait()
                return "OK"
            }
            func commandWithPrompt(_ command: String, followUp: [UInt8], timeout: TimeInterval) throws -> String {
                "OK"
            }
        }

        let transport = BlockingTransport()
        let session = ModemSession()
        try await session.connect(transport)

        let inFlight = Task {
            try? await session.run { try $0.command("AT", timeout: 5) }
        }

        XCTAssertEqual(transport.commandStarted.wait(timeout: .now() + 2), .success)

        let start = Date()
        let closedInTime = session.closeSync(timeout: 0.15)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertFalse(closedInTime)
        XCTAssertLessThan(elapsed, 1.0)

        transport.releaseCommand.signal()
        _ = await inFlight.value

        // Queued close runs right after the blocked command finishes.
        XCTAssertTrue(session.closeSync(timeout: 1.0))
        XCTAssertTrue(transport.didClose)
        XCTAssertFalse(session.isConnected)
    }

    func testATCandidateFilteringSkipsCDCAndPrefersLastKnownInterface() {
        let cdcComm = LibusbTransport.ATCandidate(interfaceNumber: 0, interfaceClass: 0x02, endpointOut: 0x01, endpointIn: 0x81)
        let cdcData = LibusbTransport.ATCandidate(interfaceNumber: 1, interfaceClass: 0x0A, endpointOut: 0x02, endpointIn: 0x82)
        let diag = LibusbTransport.ATCandidate(interfaceNumber: 2, interfaceClass: 0xFF, endpointOut: 0x03, endpointIn: 0x83)
        let atPort = LibusbTransport.ATCandidate(interfaceNumber: 3, interfaceClass: 0xFF, endpointOut: 0x04, endpointIn: 0x84)
        let other = LibusbTransport.ATCandidate(interfaceNumber: 4, interfaceClass: 0xFE, endpointOut: 0x05, endpointIn: 0x85)

        let ordered = LibusbTransport.filterAndOrderCandidates(
            [cdcComm, cdcData, other, diag, atPort],
            preferredInterface: 3
        )
        XCTAssertEqual(ordered, [atPort, diag, other])
    }
}
