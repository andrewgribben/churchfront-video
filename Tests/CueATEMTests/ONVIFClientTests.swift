import XCTest
import CueATEM

/// The ONVIF client against replies recorded from the church's Tenveo cameras, served by a
/// pretend camera inside the test (nothing listens on the network).
final class ONVIFClientTests: XCTestCase {

    override func tearDown() { FakeONVIF.reset() }

    private let login = CameraLogin.Credential(user: "operator", password: "s3cret&<pw>")

    private func client(credential: CameraLogin.Credential? = nil) -> ONVIFClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FakeONVIF.self]
        return ONVIFClient(host: "192.0.2.10", port: 8080, credential: credential ?? login, configuration: cfg)
    }

    // MARK: XML

    func testXMLKeepsLocalNamesAndReadsTheLastStatus() throws {
        let root = try ONVIFXML.parse(Data(ONVIFFixtures.status.utf8))
        let body = try XCTUnwrap(ONVIFSOAP.body(root))
        // The Tenveo sends an empty GetStatusResponse, then the real one.
        XCTAssertEqual(body.all("GetStatusResponse").count, 2)
        XCTAssertEqual(body.descendants("PTZStatus").last?.path("MoveStatus", "PanTilt")?.value, "IDLE")
    }

    func testXMLRefusesHugeDeepOrEntityReplies() {
        let big = Data(("<a>" + String(repeating: "x", count: ONVIFXML.maxBytes) + "</a>").utf8)
        XCTAssertThrowsError(try ONVIFXML.parse(big)) { XCTAssertEqual($0 as? ONVIFXML.Failure, .tooBig) }
        let deep = Data((String(repeating: "<a>", count: 40) + String(repeating: "</a>", count: 40)).utf8)
        XCTAssertThrowsError(try ONVIFXML.parse(deep)) { XCTAssertEqual($0 as? ONVIFXML.Failure, .tooDeep) }
        let many = Data(("<a>" + String(repeating: "<b/>", count: ONVIFXML.maxElements + 1) + "</a>").utf8)
        XCTAssertThrowsError(try ONVIFXML.parse(many)) { XCTAssertEqual($0 as? ONVIFXML.Failure, .tooMany) }
        let bomb = Data(#"<?xml version="1.0"?><!DOCTYPE a [<!ENTITY x "xxxxxxxx">]><a>&x;&x;</a>"#.utf8)
        XCTAssertThrowsError(try ONVIFXML.parse(bomb))
        XCTAssertThrowsError(try ONVIFXML.parse(Data("not xml".utf8)))
    }

    // MARK: SOAP and login

    func testPasswordDigestMatchesTheStandard() {
        // Base64(SHA-1(nonce + created + password)), worked out separately.
        let d = ONVIFSOAP.passwordDigest(nonce: Data(0..<16), created: "2026-12-16T00:00:00.000Z", password: "secret")
        XCTAssertEqual(d, "tr6GTTTWclAhzKpphd9J2XfWkQM=")
    }

    func testLoginHeaderNeverHoldsThePasswordAndEscapesTheUser() {
        let h = ONVIFSOAP.usernameToken(user: "a<b>&\"c'", password: "s3cret&<pw>", created: Date())
        XCTAssertFalse(h.contains("s3cret"))
        XCTAssertTrue(h.contains("<wsse:Username>a&lt;b&gt;&amp;&quot;c&apos;</wsse:Username>"))
        XCTAssertTrue(h.contains("#PasswordDigest"))
    }

    func testFaultSaysNotAuthorized() throws {
        let body = try XCTUnwrap(ONVIFSOAP.body(try ONVIFXML.parse(Data(ONVIFFixtures.notAuthorized.utf8))))
        let f = try XCTUnwrap(ONVIFSOAP.fault(body))
        XCTAssertTrue(f.notAuthorized, "\(f)")
    }

    // MARK: Client

    func testConnectFindsServicesOnTheCamerasOwnAddress() async throws {
        FakeONVIF.serveTenveo()
        // A reply naming another machine must not send the login there.
        FakeONVIF.replies["GetCapabilities"] = (200, ONVIFFixtures.capabilities
            .replacingOccurrences(of: "http://192.0.2.10:8080/onvif/ptz_service", with: "http://203.0.113.9:8080/onvif/ptz_service"))
        let c = client()
        let info = try await c.connect()
        XCTAssertEqual(info.model, "PTZCamera")
        XCTAssertEqual(info.firmware, "2.1.0-build:20230222104706")
        let ptz = await c.services[.ptz]
        XCTAssertEqual(ptz?.absoluteString, "http://192.0.2.10:8080/onvif/ptz_service")
        XCTAssertFalse(FakeONVIF.requests.contains { $0.url?.host == "203.0.113.9" })
        XCTAssertFalse(FakeONVIF.bodies.contains { $0.contains("s3cret") }, "the password went out in a request")
    }

    func testProfilesNodesPresetsAndStatus() async throws {
        FakeONVIF.serveTenveo()
        let c = client()
        try await c.connect()
        let profiles = try await c.profiles()
        XCTAssertEqual(profiles.map(\.token), ["ProfileToken0", "ProfileToken1"])
        XCTAssertEqual(profiles.first?.ptzConfiguration, "PTZConfig0")
        XCTAssertEqual(profiles.first?.videoSource, "VideoSource0")
        let node = try await c.nodes().first
        XCTAssertEqual(node?.maxPresets, 256)
        XCTAssertEqual(node?.homeSupported, true)
        XCTAssertEqual(node?.continuous, true)
        let presets = try await c.presets(profile: "ProfileToken0")
        XCTAssertEqual(Set(presets.map(\.token)), ["1", "2", "3", "4", "5", "6", "7", "8", "33"])
        let status = try await c.status(profile: "ProfileToken0")
        XCTAssertEqual(status, ONVIFStatus(panTiltMoving: false, zoomMoving: false))
    }

    /// A preset that's already on the camera is never written over unless asked to.
    func testSetPresetNeverWritesOverAnExistingPreset() async throws {
        FakeONVIF.serveTenveo()
        FakeONVIF.replies["SetPreset"] = (200, Self.envelope("<tptz:SetPresetResponse><tptz:PresetToken>200</tptz:PresetToken></tptz:SetPresetResponse>"))
        let c = client()
        try await c.connect()
        do {
            try await c.setPreset(profile: "ProfileToken0", token: "33", name: "Test")
            XCTFail("preset 33 was written over")
        } catch let e as ONVIFError {
            XCTAssertEqual(e, .presetTaken("33"))
        }
        XCTAssertFalse(FakeONVIF.bodies.contains { $0.contains("SetPreset>") })
        let t = try await c.setPreset(profile: "ProfileToken0", token: "200", name: "Test")
        XCTAssertEqual(t, "200")
        XCTAssertTrue(FakeONVIF.bodies.contains { $0.contains("<tptz:PresetToken>200</tptz:PresetToken></tptz:SetPreset>") })
    }

    func testMoveAndStopRequests() async throws {
        FakeONVIF.serveTenveo()
        let c = client()
        try await c.connect()
        try await c.continuousMove(profile: "ProfileToken0", pan: 0.5, tilt: -2, zoom: 0, timeout: 2)
        try await c.stop(profile: "ProfileToken0")
        let move = try XCTUnwrap(FakeONVIF.bodies.first { $0.contains("ContinuousMove") })
        XCTAssertTrue(move.contains("<tt:PanTilt x=\"0.500\" y=\"-1.000\"/>"), "speeds are kept within -1…1")
        XCTAssertTrue(move.contains("<tptz:Timeout>PT2.0S</tptz:Timeout>"))
        XCTAssertTrue(FakeONVIF.bodies.contains { $0.contains("<tptz:PanTilt>true</tptz:PanTilt><tptz:Zoom>true</tptz:Zoom></tptz:Stop>") })
    }

    func testWrongLoginAndEmptyErrors() async throws {
        FakeONVIF.serveTenveo()
        FakeONVIF.replies["GetDeviceInformation"] = (401, ONVIFFixtures.notAuthorized)
        let c = client()
        do { try await c.connect(); XCTFail("a refused login was accepted") }
        catch let e as ONVIFError { XCTAssertEqual(e, .notAuthorized) }

        FakeONVIF.serveTenveo()
        FakeONVIF.replies["GetServiceCapabilities"] = (400, "")
        do { _ = try await c.call(.ptz, "<tptz:GetServiceCapabilities/>"); XCTFail() }
        catch let e as ONVIFError { XCTAssertEqual(e, .http(400)) }
    }

    func testNoLoginMeansNoAuthorizedRequests() async throws {
        FakeONVIF.serveTenveo()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FakeONVIF.self]
        let c = ONVIFClient(host: "192.0.2.10", port: 8080, credential: nil, configuration: cfg)
        do { try await c.connect(); XCTFail() } catch let e as ONVIFError { XCTAssertEqual(e, .notAuthorized) }
    }

    /// One of the church's cameras has its time zone set the wrong way round, so its "UTC"
    /// clock is 16 hours ahead. If it turns down a login stamped with real UTC, the client
    /// tries once more on the camera's clock.
    func testLoginRetriedOnTheCamerasClock() async throws {
        FakeONVIF.serveTenveo()
        let skew = Self.clock(Date().addingTimeInterval(16 * 3600))
        FakeONVIF.replies["GetSystemDateAndTime"] = (200, skew)
        FakeONVIF.acceptLogin = { created in abs(created.timeIntervalSinceNow - 16 * 3600) < 60 }
        let c = client()
        let info = try await c.connect()
        XCTAssertEqual(info.model, "PTZCamera")
        let stamps = FakeONVIF.bodies.filter { $0.contains("GetDeviceInformation") }.count
        XCTAssertEqual(stamps, 2, "one try on real UTC, one on the camera's clock")
        // Later requests go straight to the clock that worked.
        _ = try await c.profiles()
        XCTAssertEqual(FakeONVIF.bodies.filter { $0.contains("GetProfiles") }.count, 1)
    }

    // MARK: Helpers

    static func envelope(_ body: String) -> String {
        #"<?xml version="1.0" encoding="UTF-8"?><s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope" xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl" xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema"><s:Body>"# + body + "</s:Body></s:Envelope>"
    }

    static func clock(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return envelope("<tds:GetSystemDateAndTimeResponse><tds:SystemDateAndTime><tt:DateTimeType>NTP</tt:DateTimeType><tt:UTCDateTime>"
            + "<tt:Time><tt:Hour>\(c.hour!)</tt:Hour><tt:Minute>\(c.minute!)</tt:Minute><tt:Second>\(c.second!)</tt:Second></tt:Time>"
            + "<tt:Date><tt:Year>\(c.year!)</tt:Year><tt:Month>\(c.month!)</tt:Month><tt:Day>\(c.day!)</tt:Day></tt:Date>"
            + "</tt:UTCDateTime></tds:SystemDateAndTime></tds:GetSystemDateAndTimeResponse>")
    }
}

/// A pretend ONVIF camera served through URLProtocol: replies by the request's operation name,
/// and checks the WS-Security stamp with `acceptLogin`.
final class FakeONVIF: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var replies: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [String] = []
    /// Given the login's Created time; true to accept it.
    nonisolated(unsafe) static var acceptLogin: (Date) -> Bool = { _ in true }
    /// Called (with the lock held) for each request's operation and body, before the reply is
    /// picked: a test can change later replies, as a camera's state would change.
    nonisolated(unsafe) static var onRequest: ((String, String) -> Void)?

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        replies = [:]; requests = []; bodies = []; acceptLogin = { _ in true }; onRequest = nil
    }

    static func serveTenveo() {
        reset()
        replies = ["GetSystemDateAndTime": (200, ONVIFFixtures.clockGood), "GetCapabilities": (200, ONVIFFixtures.capabilities),
                   "GetDeviceInformation": (200, ONVIFFixtures.deviceInfo), "GetProfiles": (200, ONVIFFixtures.profiles),
                   "GetNodes": (200, ONVIFFixtures.nodes), "GetPresets": (200, ONVIFFixtures.presets173),
                   "GetStatus": (200, ONVIFFixtures.status),
                   "ContinuousMove": (200, ONVIFClientTests.envelope("<tptz:ContinuousMoveResponse/>")),
                   "Stop": (200, ONVIFClientTests.envelope("<tptz:StopResponse/>"))]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let s = request.httpBodyStream {
            s.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; body.append(buf, count: n) }
            s.close()
        }
        let text = String(decoding: body, as: UTF8.self)
        let op = text.range(of: #"<s:Body><[a-z]+:([A-Za-z]+)"#, options: .regularExpression)
            .map { String(text[$0]).components(separatedBy: ":").last ?? "" } ?? ""
        FakeONVIF.lock.lock()
        FakeONVIF.requests.append(request)
        FakeONVIF.bodies.append(text)
        FakeONVIF.onRequest?(op, text)
        var reply = FakeONVIF.replies[op] ?? (500, "")
        let accept = FakeONVIF.acceptLogin
        FakeONVIF.lock.unlock()
        if let r = text.range(of: #"<wsu:Created>[^<]+"#, options: .regularExpression) {
            let stamp = String(text[r].dropFirst("<wsu:Created>".count))
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: stamp), !accept(d) { reply = (401, ONVIFFixtures.notAuthorized) }
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/soap+xml; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
