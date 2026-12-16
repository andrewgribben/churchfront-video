import XCTest
@testable import CueATEM

/// The ONVIF camera link against a pretend Tenveo camera (recorded replies, no network):
/// it shows answering, lists the camera's presets, never leaves the camera moving, and never
/// writes over a preset that's already on the camera.
final class ONVIFLinkTests: XCTestCase {

    override func setUp() {
        FakeONVIF.serveTenveo()
        FakeONVIF.replies["GotoPreset"] = (200, ONVIFClientTests.envelope("<tptz:GotoPresetResponse/>"))
        FakeONVIF.replies["GotoHomePosition"] = (200, ONVIFClientTests.envelope("<tptz:GotoHomePositionResponse/>"))
        FakeONVIF.replies["SetPreset"] = (200, ONVIFClientTests.envelope("<tptz:SetPresetResponse><tptz:PresetToken>200</tptz:PresetToken></tptz:SetPresetResponse>"))
        ONVIFLink.sessionConfiguration = {
            let c = URLSessionConfiguration.ephemeral
            c.protocolClasses = [FakeONVIF.self]
            return c
        }
        ONVIFLink.loginSource = { _ in CameraLogin.Credential(user: "operator", password: "pw") }
    }

    override func tearDown() {
        ONVIFLink.sessionConfiguration = nil
        ONVIFLink.loginSource = nil
        FakeONVIF.reset()
        UserDefaults.standard.removeObject(forKey: "ptzCameras")
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func bodies(_ op: String) -> [String] {
        FakeONVIF.lock.lock(); defer { FakeONVIF.lock.unlock() }
        return FakeONVIF.bodies.filter { $0.contains("<tptz:\(op)>") || $0.contains("<tptz:\(op)/>") }
    }

    private func camera(firstPreset: Int = 1) -> (PTZController, PTZCamera) {
        var cam = PTZCamera()
        cam.name = "Cam 2"; cam.host = "192.0.2.10"; cam.port = 8080; cam.proto = .onvif; cam.firstPreset = firstPreset
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        ptz.selected = cam.id
        wait(3) { ptz.online.contains(cam.id) && !(ptz.reportedPresets[cam.id] ?? [:]).isEmpty }
        return (ptz, cam)
    }

    func testAnswersAndListsTheCamerasPresets() {
        let (ptz, cam) = camera(firstPreset: 1)
        XCTAssertTrue(ptz.online.contains(cam.id))
        XCTAssertEqual(ptz.models[cam.id], "IP Camera PTZCamera")
        // Counting from 1, CueVideo's preset n is the camera's preset n.
        XCTAssertEqual(Set((ptz.reportedPresets[cam.id] ?? [:]).keys), [1, 2, 3, 4, 5, 6, 7, 8, 33])
    }

    func testNumberingFollowsCountFrom() {
        let presets = ["0", "1", "31", "home"].map { ONVIFPreset(token: $0, name: $0) }
        let from0 = ONVIFLink.numbered(presets, firstPreset: 0).mapValues(\.token)
        XCTAssertEqual(from0, [1: "0", 2: "1", 32: "31", 33: "home"])
        let from1 = ONVIFLink.numbered(presets, firstPreset: 1).mapValues(\.token)
        XCTAssertEqual(from1[1], "1")
        XCTAssertEqual(from1[31], "31")
        XCTAssertTrue(from1.values.contains("0"), "a preset with no number of its own still gets one")
    }

    /// Joystick held, then let go: moves go out, then a stop, sent twice.
    func testJoystickMovesThenStopsTwice() {
        let (ptz, _) = camera()
        ptz.drive(x: 1, y: 0)
        wait(1) { !self.bodies("ContinuousMove").isEmpty }
        XCTAssertFalse(bodies("ContinuousMove").isEmpty, "no move was sent")
        ptz.stopDrive()
        wait(1.5) { self.bodies("Stop").count >= 2 }
        XCTAssertGreaterThanOrEqual(bodies("Stop").count, 2, "the stop wasn't sent twice")
    }

    /// A joystick held still sends nothing new, so the link renews the move before the
    /// camera's dead man's timeout runs out.
    func testHeldMoveIsRenewed() {
        let (ptz, _) = camera()
        ptz.drive(x: 0, y: 1)
        wait(2.6)
        XCTAssertGreaterThanOrEqual(bodies("ContinuousMove").count, 2, "a held move wasn't renewed")
        XCTAssertTrue(bodies("ContinuousMove").allSatisfy { $0.contains("PT2.0S") })
        ptz.stopDrive()
        wait(1) { !self.bodies("Stop").isEmpty }
    }

    /// A stop that doesn't get through is tried again.
    func testFailedStopIsRetried() {
        let (ptz, _) = camera()
        ptz.drive(x: 1, y: 0)
        wait(1) { !self.bodies("ContinuousMove").isEmpty }
        FakeONVIF.lock.lock(); FakeONVIF.replies["Stop"] = (500, ""); FakeONVIF.lock.unlock()
        ptz.stopDrive()
        wait(1.5) { self.bodies("Stop").count >= 3 }
        XCTAssertGreaterThanOrEqual(bodies("Stop").count, 3, "a failed stop wasn't tried again")
    }

    func testRecallAndHome() {
        let (ptz, cam) = camera()
        ptz.recall(33, camera: cam.id)
        ptz.home(camera: cam.id)
        wait(1) { !self.bodies("GotoPreset").isEmpty && !self.bodies("GotoHomePosition").isEmpty }
        XCTAssertTrue(bodies("GotoPreset").first?.contains("<tptz:PresetToken>33</tptz:PresetToken>") ?? false)
        XCTAssertFalse(bodies("GotoHomePosition").isEmpty)
    }

    /// Saving into a preset the camera already has does nothing; a free one is saved.
    func testStoreNeverWritesOverACameraPreset() {
        let (ptz, cam) = camera()
        ptz.store(5)
        wait(0.8)
        XCTAssertTrue(bodies("SetPreset").isEmpty, "camera preset 5 was written over")
        ptz.store(200)
        wait(1) { !self.bodies("SetPreset").isEmpty }
        XCTAssertTrue(bodies("SetPreset").first?.contains("<tptz:PresetToken>200</tptz:PresetToken>") ?? false)
    }

    func testCameraThatStopsAnsweringIsNotAnswering() {
        ONVIFLink.heartbeat = 0.3
        defer { ONVIFLink.heartbeat = 5 }
        let (ptz, cam) = camera()
        XCTAssertTrue(ptz.online.contains(cam.id))
        // Unplugged: nothing answers any more.
        FakeONVIF.lock.lock(); FakeONVIF.replies = [:]; FakeONVIF.lock.unlock()
        wait(3) { !ptz.online.contains(cam.id) }
        XCTAssertFalse(ptz.online.contains(cam.id))
    }
}
