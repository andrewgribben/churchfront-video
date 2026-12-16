import XCTest
import Network
import CueATEM

/// A camera must never be left moving: these run the real camera code against pretend
/// cameras on this Mac (no hardware) and check that the stop goes out.
final class CameraStopTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "ptzCameras")
    }

    /// Lets the main thread carry on (published updates land there) for a while, or until `until` is true.
    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Next is cut to Live while the joystick is held

    /// The joystick drives the selected camera (the one on Next). When the selection moves to
    /// another camera mid-move, the first camera, now Live, has to be told to stop.
    func testSelectionChangeStopsTheCameraBeingMoved() throws {
        let a = try FakeVISCACamera(), b = try FakeVISCACamera()
        var camA = PTZCamera(); camA.name = "A"; camA.host = "127.0.0.1"; camA.port = a.port; camA.proto = .sonyUDP
        var camB = PTZCamera(); camB.name = "B"; camB.host = "127.0.0.1"; camB.port = b.port; camB.proto = .sonyUDP
        let ptz = PTZController(load: false)
        ptz.cameras = [camA, camB]
        ptz.selected = camA.id

        ptz.drive(x: 1, y: 0)                     // joystick held to the right
        wait(1) { a.moves.contains { !$0.isStop } }
        XCTAssertTrue(a.moves.contains { !$0.isStop }, "camera A should have started panning")

        ptz.selected = camB.id                    // Cut: the other camera is on Next now
        wait(1) { a.moves.last?.isStop == true }
        XCTAssertEqual(a.moves.last?.isStop, true, "camera A was left panning after the selection moved on")
        XCTAssertTrue(b.moves.isEmpty, "camera B must not move until the joystick moves again")
    }

    /// Quitting (or losing the keyboard) stops whatever is being moved or zoomed by hand.
    func testStopAllManualStopsPanAndZoom() throws {
        let a = try FakeVISCACamera()
        var cam = PTZCamera(); cam.host = "127.0.0.1"; cam.port = a.port; cam.proto = .sonyUDP
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        ptz.drive(x: 0, y: 1, camera: cam.id)
        ptz.zoom(1, camera: cam.id)
        wait(1) { a.moves.contains { !$0.isStop } && a.zooms.contains { !$0 } }

        ptz.stopAllManual()
        wait(1) { a.moves.last?.isStop == true && a.zooms.last == true }
        XCTAssertEqual(a.moves.last?.isStop, true, "pan and tilt weren't stopped")
        XCTAssertEqual(a.zooms.last, true, "zoom wasn't stopped")
    }

    // MARK: A VISCA over UDP camera that stops answering

    /// UDP has no connection to lose: a camera that goes quiet (unplugged, or the link is
    /// stuck) has to turn "Not answering" by itself, and back to "Answering" when it returns.
    func testSilentUDPCameraStopsAnswering() throws {
        PTZController.udpSilence = 1.2
        defer { PTZController.udpSilence = 10 }
        let a = try FakeVISCACamera()
        a.answers = true
        var cam = PTZCamera(); cam.host = "127.0.0.1"; cam.port = a.port; cam.proto = .sonyUDP
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        wait(2) { ptz.online.contains(cam.id) }
        XCTAssertTrue(ptz.online.contains(cam.id), "a camera that answers should show answering")

        a.answers = false
        wait(4) { !ptz.online.contains(cam.id) }
        XCTAssertFalse(ptz.online.contains(cam.id), "a silent camera still showed answering")

        a.answers = true                          // back on the network: the idle question finds it
        wait(3) { ptz.online.contains(cam.id) }
        XCTAssertTrue(ptz.online.contains(cam.id), "the camera came back but still showed not answering")
    }

    // MARK: A Canon request fails while a stop is waiting

    /// Canon commands go one at a time. If one fails (here the camera turns down an exposure
    /// value) while a stop is waiting behind it, the stop must still be sent.
    func testCanonStopSurvivesAFailedRequest() throws {
        let canon = try FakeCanonCamera()
        var cam = PTZCamera(); cam.host = "127.0.0.1"; cam.port = canon.port; cam.proto = .canonXC
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        wait(5) { ptz.controlled.contains(cam.id) }
        XCTAssertTrue(ptz.controlled.contains(cam.id), "the pretend Canon camera never gave control")

        canon.slowNextControl = 0.6               // the move is still on the wire while the rest queue up
        ptz.drive(x: 1, y: 0, camera: cam.id)
        ptz.setExposure(PTZExposure(gain: 60), camera: cam.id)   // the camera answers this with an error
        ptz.stopDrive(camera: cam.id)

        wait(5) { canon.controls.contains { $0.contains("pan=stop") } }
        let log = canon.controls
        let failed = try XCTUnwrap(log.firstIndex { $0.contains("me.gain") }, "the exposure request never arrived: \(log)")
        let stop = log.lastIndex { $0.contains("pan=stop&tilt=stop") }
        XCTAssertNotNil(stop, "the stop was dropped after the failed request, so the camera keeps panning: \(log)")
        if let stop { XCTAssertGreaterThan(stop, failed) }
    }
}

// MARK: - Pretend cameras

/// Listens on a UDP port and records the VISCA pan/tilt and zoom commands it's sent.
final class FakeVISCACamera {
    struct Move { let isStop: Bool }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake.visca")
    private let lock = NSLock()
    private var _moves: [Move] = [], _zooms: [Bool] = []
    private(set) var port: UInt16 = 0
    private var _answers = false
    /// When true, every message is acknowledged and completed (y0 41 FF, y0 51 FF), as a
    /// camera that answers does. Off by default: most tests only count what was sent.
    var answers: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _answers }
        set { lock.lock(); _answers = newValue; lock.unlock() }
    }

    var moves: [Move] { lock.lock(); defer { lock.unlock() }; return _moves }
    /// One entry per zoom command: true for a zoom stop.
    var zooms: [Bool] { lock.lock(); defer { lock.unlock() }; return _zooms }

    init() throws {
        listener = try NWListener(using: .udp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.receive(c)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let p = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        port = p
    }

    deinit { listener.cancel() }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, err in
            guard let self else { return }
            if let data, data.count > 8 {
                let v = [UInt8](data.dropFirst(8))  // after the VISCA over IP header
                self.lock.lock()
                // Pan/tilt drive: 81 01 06 01 speed speed pan tilt FF; 03 03 is stop.
                if v.count == 9, v[2] == 0x06, v[3] == 0x01 { self._moves.append(Move(isStop: v[6] == 0x03 && v[7] == 0x03)) }
                // Zoom: 81 01 04 07 xx FF; 00 is stop.
                if v.count == 6, v[2] == 0x04, v[3] == 0x07 { self._zooms.append(v[4] == 0x00) }
                let reply = self._answers
                self.lock.unlock()
                if reply {
                    let seq = [UInt8](data[4..<8])
                    for m: [UInt8] in [[0x90, 0x41, 0xFF], [0x90, 0x51, 0xFF]] {
                        c.send(content: Data([0x01, 0x11, 0x00, UInt8(m.count)] + seq + m), completion: .contentProcessed { _ in })
                    }
                }
            }
            if err == nil { self.receive(c) }
        }
    }
}

/// A tiny HTTP server that answers like a Canon camera's control interface: gives a session
/// and control, accepts pan, tilt and zoom, and turns down exposure values with an error.
final class FakeCanonCamera {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake.canon")
    private let lock = NSLock()
    private var _controls: [String] = []
    private var _slow = 0.0
    private(set) var port: UInt16 = 0

    /// The control.cgi requests received, in order.
    var controls: [String] { lock.lock(); defer { lock.unlock() }; return _controls }
    /// Holds back the answer to the next control request by this many seconds.
    var slowNextControl: Double {
        get { lock.lock(); defer { lock.unlock() }; return _slow }
        set { lock.lock(); _slow = newValue; lock.unlock() }
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let p = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        port = p
    }

    deinit { listener.cancel() }

    private func read(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = got
            if let data { buf.append(data) }
            if buf.range(of: Data("\r\n\r\n".utf8)) != nil {
                let first = String(decoding: buf, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                let parts = first.split(separator: " ")
                self.answer(c, parts.count > 1 ? String(parts[1]) : "")
            } else if done || err != nil {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private func answer(_ c: NWConnection, _ path: String) {
        var status = "200 OK", body = "OK\n", delay = 0.0
        if path.contains("open.cgi") { body = "s:=abc123\n" }
        else if path.contains("claim.cgi") { body = "s.control:=enabled\n" }
        else if path.contains("info.cgi") { body = "s.hardware:=Pretend Canon\n" }
        else if path.contains("control.cgi") {
            lock.lock()
            _controls.append(path.components(separatedBy: "control.cgi?").last ?? path)
            delay = _slow; _slow = 0
            lock.unlock()
            if path.contains("me.gain") { status = "406 Not Acceptable"; body = "--- WebView Livescope Http Server Error ---\nParameter Error\n" }
        }
        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        queue.asyncAfter(deadline: .now() + delay) {
            c.send(content: Data(text.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

/// Showing Setup must not open the Keychain item (macOS asks for the Mac's password when it does).
final class CameraLoginTests: XCTestCase {
    func testTheUserNameComesFromPreferencesNotTheKeychain() {
        let before = UserDefaults.standard.string(forKey: "cameraLoginUser")
        defer { UserDefaults.standard.set(before, forKey: "cameraLoginUser") }
        UserDefaults.standard.set("booth", forKey: "cameraLoginUser")
        XCTAssertEqual(CameraLogin.savedUser, "booth")
        UserDefaults.standard.removeObject(forKey: "cameraLoginUser")
        XCTAssertNil(CameraLogin.savedUser)
    }
}

// MARK: - VISCA over TCP: drives never wait on inquiries, replies matched by kind

final class VISCATCPTests: XCTestCase {
    override func tearDown() { UserDefaults.standard.removeObject(forKey: "ptzCameras") }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func camera(_ fake: FakeVISCATCPCamera) -> (PTZController, PTZCamera) {
        var cam = PTZCamera(); cam.host = "127.0.0.1"; cam.port = fake.port; cam.proto = .rawTCP
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        return (ptz, cam)
    }

    /// A moving PTZOptics takes about 0.4 s to answer a position inquiry. A drive sent while
    /// that answer is outstanding must reach the camera straight away, not after it.
    func testDriveIsNotHeldBehindASlowInquiry() throws {
        let fake = try FakeVISCATCPCamera()
        fake.inquiryDelay = 0.4
        let (ptz, cam) = camera(fake)
        wait(3) { fake.connected }
        ptz.readPosition(camera: cam.id) { _ in }
        wait(0.05)
        let asked = Date()
        ptz.trackDriveRaw(pan: 1000, tilt: 0, camera: cam.id)
        wait(1) { !fake.drives.isEmpty }
        let got = try XCTUnwrap(fake.drives.first, "the drive never arrived")
        XCTAssertLessThan(got.timeIntervalSince(asked), 0.1, "the drive waited for the inquiry's answer")
    }

    /// Both of the camera's command sockets busy (another controller, such as Companion, is
    /// driving it): it refuses with 60 03. The drive, here a stop, must be sent again.
    func testDriveRefusedForBusySocketsIsSentAgain() throws {
        let fake = try FakeVISCATCPCamera()
        fake.refuseNextCommands = 1
        let (ptz, cam) = camera(fake)
        wait(3) { fake.connected }
        ptz.trackDriveRaw(pan: 0, tilt: 0, camera: cam.id)
        wait(1) { fake.drives.count >= 2 }
        XCTAssertEqual(fake.drives.count, 2, "the refused stop wasn't sent again, so the camera could keep moving")
    }

    /// Acknowledgements and completions arriving around an inquiry's answer don't get matched
    /// to it, and each drive's acknowledgement is timed.
    func testRepliesMatchedByKindAndDrivesTimed() throws {
        let fake = try FakeVISCATCPCamera()
        fake.inquiryDelay = 0.15
        fake.zoom = 0x2000
        let (ptz, cam) = camera(fake)
        var timings: [DriveTiming] = []
        ptz.onDriveTiming = { _, t in timings.append(t) }
        wait(3) { fake.connected }
        var fov: Int?
        ptz.readZoom(camera: cam.id) { fov = $0 }
        for i in 0..<5 { ptz.trackDriveRaw(pan: 500 + i * 100, tilt: 0, camera: cam.id) }
        wait(2) { fov != nil && !timings.isEmpty }
        // Halfway along the 20x zoom range: 58° × (1/20)^0.5, about 12.97°.
        XCTAssertEqual(fov, 1297, "the zoom answer was matched to the wrong reply")
        XCTAssertFalse(timings.isEmpty, "no drive timing reported")
        XCTAssertNotNil(timings.first?.ack, "a drive's acknowledgement wasn't matched")
        XCTAssertEqual(fake.drives.count + timings.map(\.dropped).reduce(0, +), 5, "drives lost rather than replaced")
    }
}

/// A pretend PTZOptics on VISCA over TCP: acknowledges and completes commands, answers
/// pan/tilt and zoom inquiries after `inquiryDelay`, and can refuse commands as busy.
final class FakeVISCATCPCamera {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake.visca.tcp")
    private let lock = NSLock()
    private var _drives: [Date] = []
    private var _connected = false
    private(set) var port: UInt16 = 0
    var inquiryDelay = 0.0
    var refuseNextCommands = 0
    var zoom = 0

    var drives: [Date] { lock.lock(); defer { lock.unlock() }; return _drives }
    var connected: Bool { lock.lock(); defer { lock.unlock() }; return _connected }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.lock.lock(); self._connected = true; self.lock.unlock()
            self.receive(c, [])
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let p = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        port = p
    }

    deinit { listener.cancel() }

    private func receive(_ c: NWConnection, _ held: [UInt8]) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = held + (data.map { [UInt8]($0) } ?? [])
            while let end = buf.firstIndex(of: 0xFF) {
                let m = Array(buf[...end]); buf.removeSubrange(...end)
                self.handle(m, c)
            }
            if err == nil, !done { self.receive(c, buf) }
        }
    }

    private func handle(_ m: [UInt8], _ c: NWConnection) {
        func reply(_ b: [UInt8], after: Double = 0) {
            queue.asyncAfter(deadline: .now() + after) { c.send(content: Data(b), completion: .idempotent) }
        }
        if m.count >= 3, m[1] == 0x09 {
            func nib(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (12 - 4 * $0)) & 0x0F) } }
            if m[2] == 0x06, m[3] == 0x12 { reply([0x90, 0x50] + nib(100) + nib(0) + [0xFF], after: inquiryDelay) }
            if m[2] == 0x04, m[3] == 0x47 { reply([0x90, 0x50] + nib(zoom) + [0xFF], after: inquiryDelay) }
            // Exposure, asked on connecting: AE mode, white balance mode and color temperature
            // in one byte; shutter, iris and gain in two nibbles.
            if m[2] == 0x04, [0x39, 0x35, 0x20].contains(m[3]) { reply([0x90, 0x50, 0x00, 0xFF]) }
            if m[2] == 0x04, [0x4A, 0x4B, 0x4C].contains(m[3]) { reply([0x90, 0x50, 0x00, 0x00, 0x00, 0x02, 0xFF]) }
            return
        }
        lock.lock()
        let isDrive = m.count == 9 && m[2] == 0x06 && m[3] == 0x01
        if isDrive { _drives.append(Date()) }
        let refuse = refuseNextCommands > 0
        if refuse { refuseNextCommands -= 1 }
        lock.unlock()
        if refuse { reply([0x90, 0x60, 0x03, 0xFF]); return }
        reply([0x90, 0x41, 0xFF])
        reply([0x90, 0x51, 0xFF], after: 0.01)
    }
}
