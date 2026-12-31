import XCTest
import CoreGraphics
@testable import MacKVM

final class WebSocketFramingTests: XCTestCase {
    /// Builds a masked client frame the way a browser does.
    private func clientFrame(opcode: UInt8, payload: [UInt8], fin: Bool = true) -> Data {
        var d = Data([(fin ? 0x80 : 0) | opcode])
        let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        if payload.count < 126 {
            d.append(0x80 | UInt8(payload.count))
        } else {
            d.append(0x80 | 126)
            d.append(UInt8(payload.count >> 8))
            d.append(UInt8(payload.count & 0xFF))
        }
        d.append(contentsOf: mask)
        for (i, b) in payload.enumerated() { d.append(b ^ mask[i % 4]) }
        return d
    }

    func testParsesFramesSplitAcrossReads() throws {
        var parser = WebSocketFrameParser()
        let frame = clientFrame(opcode: 0x2, payload: Array(0..<200).map { UInt8($0) })
        parser.append(frame.prefix(3))
        XCTAssertNil(try parser.next())
        parser.append(frame.dropFirst(3))
        let parsed = try XCTUnwrap(parser.next())
        XCTAssertEqual(parsed.opcode, 0x2)
        XCTAssertEqual([UInt8](parsed.payload), Array(0..<200).map { UInt8($0) })
        XCTAssertNil(try parser.next())
    }

    func testParsesSeveralFramesInOneRead() throws {
        var parser = WebSocketFrameParser()
        parser.append(clientFrame(opcode: 0x1, payload: Array("hi".utf8)) + clientFrame(opcode: 0x2, payload: [0x10, 1, 2, 3, 4]))
        XCTAssertEqual(try parser.next()?.payload, Data("hi".utf8))
        XCTAssertEqual(try parser.next()?.payload, Data([0x10, 1, 2, 3, 4]))
    }

    func testRejectsUnmaskedClientFrames() {
        var parser = WebSocketFrameParser()
        parser.append(Data([0x82, 0x01, 0x00]))
        XCTAssertThrowsError(try parser.next())
    }

    func testEncodesLengths() {
        XCTAssertEqual(WebSocketFrameParser.encode(opcode: 2, payload: Data(count: 5)).prefix(2), Data([0x82, 5]))
        XCTAssertEqual(WebSocketFrameParser.encode(opcode: 2, payload: Data(count: 300)).prefix(4), Data([0x82, 126, 0x01, 0x2C]))
        XCTAssertEqual(WebSocketFrameParser.encode(opcode: 2, payload: Data(count: 70_000)).prefix(10),
                       Data([0x82, 127, 0, 0, 0, 0, 0, 0x01, 0x11, 0x70]))
    }

    func testAcceptKeyMatchesRFCExample() {
        XCTAssertEqual(WebSocketFrameParser.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }
}

final class DisplayPlanTests: XCTestCase {
    func testAutoUsesRetinaOnHighDensityPanels() {
        let plan = DisplayPlan.make(for: ClientScreen(pixelWidth: 2880, pixelHeight: 1800, scale: 2), scaling: .auto)
        XCTAssertEqual(plan, DisplayPlan(pixelWidth: 2880, pixelHeight: 1800, hiDPI: true))
    }

    func testAutoUsesNativePixelsOnRegularPanels() {
        let plan = DisplayPlan.make(for: ClientScreen(pixelWidth: 1920, pixelHeight: 1080, scale: 1.25), scaling: .auto)
        XCTAssertEqual(plan, DisplayPlan(pixelWidth: 1920, pixelHeight: 1080, hiDPI: false))
    }

    func testMatchWindowsScalingRendersAtTwiceTheWorkspace() {
        // 2560x1600 at 150 % = 1706x1066 workspace -> 3412x2134 backing (H.264 level 5.2 allows it)
        let plan = DisplayPlan.make(for: ClientScreen(pixelWidth: 2560, pixelHeight: 1600, scale: 1.5), scaling: .matchWindows)
        XCTAssertTrue(plan.hiDPI)
        XCTAssertEqual(plan.pixelWidth, 3414)
        XCTAssertEqual(plan.pixelHeight, 2134)
    }

    func testHugePanelsAreCappedForH264() {
        let plan = DisplayPlan.make(for: ClientScreen(pixelWidth: 3840, pixelHeight: 2400, scale: 1), scaling: .matchWindows)
        XCTAssertLessThanOrEqual(plan.pixelWidth * plan.pixelHeight, DisplayPlan.maxPixels)
        XCTAssertEqual(plan.pixelWidth % 4, 0)
    }
}

final class FlowControlTests: XCTestCase {
    func testStopsEncodingWhenClientFallsBehind() {
        let flow = FlowControl(maxInFlight: 2)
        XCTAssertTrue(flow.tryBeginEncode())
        XCTAssertEqual(flow.didEncode(), 1)
        XCTAssertTrue(flow.tryBeginEncode())
        XCTAssertEqual(flow.didEncode(), 2)
        XCTAssertFalse(flow.tryBeginEncode())
        flow.ack(1)
        XCTAssertTrue(flow.tryBeginEncode())
    }

    func testIgnoresStaleAndFutureAcks() {
        let flow = FlowControl(maxInFlight: 1)
        XCTAssertTrue(flow.tryBeginEncode())
        _ = flow.didEncode()
        flow.ack(5)  // never sent
        XCTAssertFalse(flow.tryBeginEncode())
        flow.ack(1)
        XCTAssertTrue(flow.tryBeginEncode())
    }

    func testAccessCodeComparison() {
        XCTAssertTrue(ClientSession.constantTimeEquals("123456", "123456"))
        XCTAssertFalse(ClientSession.constantTimeEquals("123456", "123457"))
        XCTAssertFalse(ClientSession.constantTimeEquals("12345", "123456"))
        XCTAssertFalse(ClientSession.constantTimeEquals("", "123456"))
    }
}

final class DirectLinkTests: XCTestCase {
    private func ip(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 { a << 24 | b << 16 | c << 8 | d }

    func testLoopbackAndLinkLocalAreDirect() {
        XCTAssertTrue(NetworkInfo.isDirectLinkIPv4(ip(127, 0, 0, 1)))
        XCTAssertTrue(NetworkInfo.isDirectLinkIPv4(ip(169, 254, 14, 159)))
        XCTAssertTrue(NetworkInfo.isDirectLinkIPv4(ip(169, 254, 255, 255)))
    }

    func testOrdinaryNetworksAreNotDirect() {
        XCTAssertFalse(NetworkInfo.isDirectLinkIPv4(ip(8, 8, 8, 8)))
        XCTAssertFalse(NetworkInfo.isDirectLinkIPv4(ip(169, 253, 1, 1)))
        XCTAssertFalse(NetworkInfo.isDirectLinkIPv4(ip(10, 255, 255, 1)))
    }

    func testDiscoveryReplyDescribesTheMac() throws {
        let data = DiscoveryResponder.reply(settings: Settings.shared, directLink: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["service"] as? String, "mackvm")
        XCTAssertEqual(json["port"] as? Int, Int(Settings.shared.port))
        XCTAssertNotNil(json["name"] as? String)
        let lan = try XCTUnwrap(JSONSerialization.jsonObject(with: DiscoveryResponder.reply(settings: Settings.shared, directLink: false)) as? [String: Any])
        XCTAssertEqual(lan["codeRequired"] as? Bool, true)
    }
}

/// Discovery must answer on the interface the request came from: with several 169.254.x.x
/// interfaces, the routing table alone can send the answer away from the cable.
final class DiscoveryInterfaceTests: XCTestCase {
    private func openSocket() throws -> (fd: Int32, address: sockaddr_in) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 ? getsockname(fd, $0, &length) : -1 }
        }
        XCTAssertEqual(result, 0)
        return (fd, address)
    }

    func testAnswersOnTheInterfaceTheRequestCameFrom() throws {
        let mac = try openSocket(), laptop = try openSocket()
        defer { close(mac.fd); close(laptop.fd) }
        let loopback = if_nametoindex("lo0")
        DiscoveryResponder.reportArrivalInterface(mac.fd)

        XCTAssertTrue(DiscoveryResponder.send(Data("MACKVM-DISCOVER 1".utf8), to: mac.address, interface: 0, from: laptop.fd))
        let request = try XCTUnwrap(DiscoveryResponder.receive(mac.fd))
        XCTAssertEqual(String(decoding: request.data, as: UTF8.self), "MACKVM-DISCOVER 1")
        XCTAssertEqual(request.interface, loopback)
        XCTAssertEqual(request.sender.sin_port, laptop.address.sin_port)

        XCTAssertTrue(DiscoveryResponder.send(Data("reply".utf8), to: request.sender, interface: request.interface, from: mac.fd))
        XCTAssertEqual(try XCTUnwrap(DiscoveryResponder.receive(laptop.fd)).data, Data("reply".utf8))
    }

    func testTheInterfaceOverridesTheRoutingTable() throws {
        let mac = try openSocket()
        defer { close(mac.fd) }
        XCTAssertFalse(DiscoveryResponder.send(Data("reply".utf8), to: mac.address, interface: 0xFFFF, from: mac.fd),
                       "An interface that does not exist must not fall back to the routing table")
    }
}

/// Creates a real virtual display next to the Mac's monitor, so it only runs when asked:
/// MACKVM_DISPLAY_TEST=1 swift test --filter MonitorTests
final class MonitorTests: XCTestCase {
    @MainActor
    func testVirtualDisplayLeavesTheMonitorAlone() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MACKVM_DISPLAY_TEST"] == "1", "set MACKVM_DISPLAY_TEST=1")
        try XCTSkipUnless(VirtualDisplayManager.isSupported)
        let others = VirtualDisplayManager.otherDisplays()
        try XCTSkipIf(others.isEmpty, "needs a monitor attached")
        func describe(_ id: CGDirectDisplayID) -> String {
            guard let m = CGDisplayCopyDisplayMode(id) else { return "?" }
            return "\(m.width)x\(m.height)@\(Int(m.refreshRate.rounded()))"
        }
        let before = Dictionary(uniqueKeysWithValues: others.map { ($0, describe($0)) })
        let mainBefore = CGMainDisplayID()

        let manager = VirtualDisplayManager()
        // MACKVM_DISPLAY_TEST_SIZE=1920x1200 tries a size macOS has not seen with this monitor yet.
        let size = (ProcessInfo.processInfo.environment["MACKVM_DISPLAY_TEST_SIZE"] ?? "1920x1080").split(separator: "x").compactMap { Int($0) }
        let plan = DisplayPlan(pixelWidth: size.first ?? 1920, pixelHeight: size.last ?? 1080, hiDPI: false)
        let created = Date()
        let id = try await manager.ensure(plan)
        print(String(format: "ensure took %.2f s", Date().timeIntervalSince(created)))
        var everMirrored = false
        let end = Date().addingTimeInterval(VirtualDisplayManager.mirrorWatchSeconds + 1.5)
        while Date() < end {
            if !VirtualDisplayManager.mirrorPartners(of: id).isEmpty { everMirrored = true }
            if ProcessInfo.processInfo.environment["MACKVM_DISPLAY_TRACE"] == "1" {
                let b = CGDisplayBounds(id)
                print(String(format: "%.2f", end.timeIntervalSinceNow),
                      "virtual active \(CGDisplayIsActive(id)) online \(CGDisplayIsOnline(id)) mirrors \(CGDisplayMirrorsDisplay(id)) inSet \(CGDisplayIsInMirrorSet(id))",
                      "bounds \(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height)) mode \(describe(id))",
                      "| monitors", others.map { "\($0): \(describe($0)) mirrors \(CGDisplayMirrorsDisplay($0))" })
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let after = Dictionary(uniqueKeysWithValues: others.map { ($0, describe($0)) })
        print("monitors before \(before), after \(after); virtual \(describe(id)); mirrored at some point: \(everMirrored)")
        XCTAssertTrue(VirtualDisplayManager.mirrorPartners(of: id).isEmpty, "still mirrored")
        XCTAssertEqual(after, before, "a monitor changed mode")
        XCTAssertEqual(CGMainDisplayID(), mainBefore, "the menu bar moved")
        XCTAssertEqual(VirtualDisplayManager.pixelSize(of: id).0, plan.pixelWidth)
        manager.destroy()
    }
}

final class ConsoleStateTests: XCTestCase {
    private let first: uid_t = 501, second: uid_t = 502

    func testOnlyTheAccountOnTheScreenServes() {
        let front = ConsoleState(onConsole: true, loginDone: true, consoleUID: second)
        let back = ConsoleState(onConsole: false, loginDone: true, consoleUID: second)
        XCTAssertTrue(front.shouldServe(loginWindow: false, uid: second))
        XCTAssertFalse(back.shouldServe(loginWindow: false, uid: first))
    }

    func testAccountsStepBackForTheLoginWindow() {
        let account = ConsoleState(onConsole: false, loginDone: true, consoleUID: 0)
        let loginWindow = ConsoleState(onConsole: true, loginDone: false, consoleUID: 0)
        XCTAssertFalse(account.shouldServe(loginWindow: false, uid: first))
        XCTAssertTrue(loginWindow.shouldServe(loginWindow: true, uid: 0))
    }

    func testLoginWindowCopyStepsBackAfterLogin() {
        XCTAssertFalse(ConsoleState(onConsole: true, loginDone: true, consoleUID: first).shouldServe(loginWindow: true, uid: 0))
        XCTAssertFalse(ConsoleState(onConsole: false, loginDone: false, consoleUID: first).shouldServe(loginWindow: true, uid: 0))
        // macOS leaves out whether somebody logged in: go by who owns the console.
        XCTAssertFalse(ConsoleState(onConsole: true, loginDone: nil, consoleUID: first).shouldServe(loginWindow: true, uid: 0))
        XCTAssertTrue(ConsoleState(onConsole: true, loginDone: nil, consoleUID: 0).shouldServe(loginWindow: true, uid: 0))
    }

    func testWithoutASessionTheConsoleOwnerDecides() {
        XCTAssertTrue(ConsoleState(consoleUID: first).shouldServe(loginWindow: false, uid: first))
        XCTAssertFalse(ConsoleState(consoleUID: second).shouldServe(loginWindow: false, uid: first))
        XCTAssertFalse(ConsoleState().shouldServe(loginWindow: false, uid: first))
    }
}

final class SharedSettingsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mackvm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testKeepsOtherValuesAndLetsTheGroupWrite() throws {
        let shared = SharedSettings(fileURL: folder.appendingPathComponent("shared.json"))
        XCTAssertTrue(shared.set(["accessCode": "482913", "allowAnyNetwork": true]))
        XCTAssertTrue(shared.set(["allowAnyNetwork": false]))
        XCTAssertEqual(shared["accessCode"] as? String, "482913")
        XCTAssertEqual(shared["allowAnyNetwork"] as? Bool, false)
        let mode = try FileManager.default.attributesOfItem(atPath: shared.fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o660)
    }

    func testNotInstalledMeansNotShared() {
        let shared = SharedSettings(fileURL: folder.appendingPathComponent("missing/shared.json"))
        XCTAssertFalse(shared.isAvailable)
        XCTAssertFalse(shared.set(["accessCode": "482913"]))
        XCTAssertNil(shared["accessCode"])
    }

    func testSharedValuesWinOverTheAccountsOwn() {
        let shared = SharedSettings(fileURL: folder.appendingPathComponent("shared.json"))
        shared.set(["accessCode": "482913", "allowAnyNetwork": true, "requireCodeOnDirectLink": true, "port": 7999])
        let settings = Settings(shared: shared)
        XCTAssertEqual(settings.accessCode, "482913")
        XCTAssertTrue(settings.allowAnyNetwork)
        XCTAssertTrue(settings.requireCodeOnDirectLink)
        XCTAssertEqual(settings.port, 7999)
    }
}

/// Two servers on one port stand in for MacKVM in two accounts.
final class PortHandoffTests: XCTestCase {
    func testTheNextCopyTakesThePortWhenTheFirstLetsGo() {
        let port: UInt16 = 7981
        let first = HTTPServer(port: port, settings: Settings.shared)
        let second = HTTPServer(port: port, settings: Settings.shared)
        let firstReady = expectation(description: "first listens")
        let secondReady = expectation(description: "second listens")
        var firstStopped = false
        first.onListening = { if $0 { firstReady.fulfill() } }
        second.onListening = { listening in
            guard listening else { return }
            XCTAssertTrue(firstStopped, "both had the port")
            secondReady.fulfill()
        }
        first.start()
        wait(for: [firstReady], timeout: 5)
        second.start()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        firstStopped = true
        first.stop()
        wait(for: [secondReady], timeout: 5)
        second.stop()
    }
}

final class InputPathTests: XCTestCase {
    /// As Chrome Remote Desktop does on macOS 27.
    func testLoginWindowPostsToItsSession() {
        XCTAssertEqual(InputInjector(atLoginWindow: true).tap, .cgSessionEventTap)
        XCTAssertEqual(InputInjector().tap, .cghidEventTap)
    }
}
