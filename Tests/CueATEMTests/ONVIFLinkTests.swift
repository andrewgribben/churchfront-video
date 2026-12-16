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

    // MARK: Shots saved as camera presets (#5)

    /// The Tenveo's presets (1–8 and 33) with one more, as the camera lists them after a save.
    private static func presets173(adding token: String, name: String) -> String {
        ONVIFFixtures.presets173.replacingOccurrences(of: "</tptz:GetPresetsResponse>",
            with: "<tptz:Preset token=\"\(token)\"><tt:Name>\(name)</tt:Name></tptz:Preset></tptz:GetPresetsResponse>")
    }

    private func saveShot(_ ptz: PTZController, _ cam: PTZCamera, _ name: String) -> Result<Int, PresetError>? {
        var result: Result<Int, PresetError>?
        ptz.saveCameraPreset(name, camera: cam.id) { result = $0 }
        wait(3) { result != nil }
        return result
    }

    func testCamerasThatCantSayWhereTheyPointSaveShotsAsPresets() {
        let (ptz, cam) = camera()
        XCTAssertFalse(ptz.reportsPosition(cam))
        var visca = PTZCamera(); visca.proto = .sonyUDP
        XCTAssertTrue(ptz.reportsPosition(visca))
    }

    /// "Save shot" puts the view in the lowest slot the camera doesn't list (9 here), names it,
    /// and shows it once the camera lists it. Nothing already on the camera is written to.
    func testSaveShotMakesANewPresetInAFreeSlot() {
        FakeONVIF.replies["SetPreset"] = (200, ONVIFClientTests.envelope("<tptz:SetPresetResponse><tptz:PresetToken>9</tptz:PresetToken></tptz:SetPresetResponse>"))
        FakeONVIF.onRequest = { op, _ in
            if op == "SetPreset" { FakeONVIF.replies["GetPresets"] = (200, Self.presets173(adding: "9", name: "Pulpit")) }
        }
        let (ptz, cam) = camera()
        XCTAssertEqual(saveShot(ptz, cam, "Pulpit"), .success(9))
        let sets = bodies("SetPreset")
        XCTAssertEqual(sets.count, 1)
        XCTAssertTrue(sets[0].contains("<tptz:PresetToken>9</tptz:PresetToken>"), "not the free slot")
        XCTAssertTrue(sets[0].contains("<tptz:PresetName>Pulpit</tptz:PresetName>"))
        XCTAssertTrue(bodies("RemovePreset").isEmpty)
        wait(1) { ptz.reportedPresets[cam.id]?[9] != nil }
        XCTAssertEqual(ptz.reportedPresets[cam.id]?[9], "Pulpit")
    }

    /// The Tenveo accepts a preset in a slot it doesn't list and then doesn't list it (#8).
    /// Such a save is taken back (that slot only) and reported, never shown as a shot.
    func testPresetTheCameraDoesntListIsTakenBackAndReported() {
        FakeONVIF.replies["SetPreset"] = (200, ONVIFClientTests.envelope("<tptz:SetPresetResponse><tptz:PresetToken>9</tptz:PresetToken></tptz:SetPresetResponse>"))
        FakeONVIF.replies["RemovePreset"] = (200, ONVIFClientTests.envelope("<tptz:RemovePresetResponse/>"))
        let (ptz, cam) = camera()
        guard case .failure(let e) = saveShot(ptz, cam, "Pulpit") else { return XCTFail("reported as saved") }
        XCTAssertTrue(e.description.contains("doesn't list"), e.description)
        let removes = bodies("RemovePreset")
        XCTAssertEqual(removes.count, 1)
        XCTAssertTrue(removes[0].contains("<tptz:PresetToken>9</tptz:PresetToken>"), "removed something other than the new slot")
        XCTAssertNil(ptz.reportedPresets[cam.id]?[9])
    }

    /// Replacing a preset writes over that one preset only, keeping its name.
    func testReplaceWritesOverOnlyThatPreset() {
        let (ptz, cam) = camera()
        var why: String?? = .none
        ptz.replaceCameraPreset(3, camera: cam.id) { why = .some($0) }
        wait(3) { why != nil }
        XCTAssertEqual(why, .some(nil))
        let sets = bodies("SetPreset")
        XCTAssertEqual(sets.count, 1)
        XCTAssertTrue(sets[0].contains("<tptz:PresetToken>3</tptz:PresetToken>"))
        XCTAssertTrue(sets[0].contains("<tptz:PresetName>3</tptz:PresetName>"))
    }

    /// A preset the camera doesn't have can't be "replaced" (that would be a new one).
    func testReplaceRefusesAPresetTheCameraDoesntHave() {
        let (ptz, cam) = camera()
        var why: String?? = .none
        ptz.replaceCameraPreset(20, camera: cam.id) { why = .some($0) }
        wait(2) { why != nil }
        XCTAssertNotNil(why ?? nil)
        XCTAssertTrue(bodies("SetPreset").isEmpty)
    }

    // MARK: Tracking speeds (#6)

    /// Tracking asks for degrees a second; the link sends the velocity that the measured
    /// curve says gives that speed, both ways, never past full speed.
    func testTrackingSpeedsFollowTheMeasuredCurve() {
        func degrees(_ v: Double) -> Double { ONVIFLink.fullSpeedDegrees * pow(v, ONVIFLink.speedCurve) }
        for v in [0.05, 0.1, 0.2, 0.4, 1.0] {
            XCTAssertEqual(ONVIFLink.velocity(degrees: degrees(v)), v, accuracy: 1e-9)
            XCTAssertEqual(ONVIFLink.velocity(degrees: -degrees(v)), -v, accuracy: 1e-9)
        }
        // Measured on the Tenveo: velocity 0.1 turned about 0.17 of a 40° view a second.
        XCTAssertEqual(ONVIFLink.velocity(degrees: 0.17 * 40), 0.1, accuracy: 0.01)
        XCTAssertEqual(ONVIFLink.velocity(degrees: 0), 0)
        XCTAssertEqual(ONVIFLink.velocity(degrees: 10_000), 1)
        XCTAssertEqual(ONVIFLink.velocity(degrees: .infinity), 0)
    }

    func testTrackingDriveSendsTheCurvesVelocity() {
        let (ptz, cam) = camera()
        ptz.trackDriveRaw(pan: 680, tilt: 0, camera: cam.id)   // 6.8° a second
        wait(1) { !self.bodies("ContinuousMove").isEmpty }
        guard let move = bodies("ContinuousMove").first else { return XCTFail("no move was sent") }
        let x = move.range(of: #"PanTilt x="[-0-9.]+"#, options: .regularExpression).map { String(move[$0].split(separator: "\"")[1]) }
        XCTAssertEqual(Double(x ?? "") ?? -1, 0.1, accuracy: 0.01)
        ptz.trackDriveRaw(pan: 0, tilt: 0, camera: cam.id)
        wait(1) { !self.bodies("Stop").isEmpty }
    }

    // MARK: Cameras that keep only the presets they have (owner's answer on #8)

    /// After a new preset isn't kept, the camera is remembered as one whose shots go over an
    /// existing preset, so "Save shot" asks which one rather than failing again.
    func testCameraThatDoesntKeepNewPresetsIsRemembered() {
        FakeONVIF.replies["SetPreset"] = (200, ONVIFClientTests.envelope("<tptz:SetPresetResponse><tptz:PresetToken>9</tptz:PresetToken></tptz:SetPresetResponse>"))
        FakeONVIF.replies["RemovePreset"] = (200, ONVIFClientTests.envelope("<tptz:RemovePresetResponse/>"))
        FakeONVIF.replies["GetDeviceInformation"] = (200, ONVIFFixtures.deviceInfo.replacingOccurrences(of: "PTZCamera", with: "OtherModel"))
        let (ptz, cam) = camera()
        XCTAssertTrue(ptz.keepsNewPresets(cam))
        guard case .failure(let e) = saveShot(ptz, cam, "Pulpit") else { return XCTFail("reported as saved") }
        XCTAssertTrue(e.notKept)
        XCTAssertFalse(ptz.keepsNewPresets(cam))
    }

    /// A save the camera refuses for another reason doesn't count as "doesn't keep new presets".
    func testOtherSaveFailuresDontChangeTheWayShotsAreSaved() {
        FakeONVIF.replies["SetPreset"] = (500, "")
        FakeONVIF.replies["GetDeviceInformation"] = (200, ONVIFFixtures.deviceInfo.replacingOccurrences(of: "PTZCamera", with: "OtherModel"))
        let (ptz, cam) = camera()
        guard case .failure(let e) = saveShot(ptz, cam, "Pulpit") else { return XCTFail("reported as saved") }
        XCTAssertFalse(e.notKept)
        XCTAssertTrue(ptz.keepsNewPresets(cam))
    }

    /// The shot goes over the preset the person picked, that one only, and takes the shot's name.
    func testShotSavedOverAPickedPresetTakesItsName() {
        let (ptz, cam) = camera()
        var why: String?? = .none
        ptz.replaceCameraPreset(3, name: "Pulpit", camera: cam.id) { why = .some($0) }
        wait(3) { why != nil }
        XCTAssertEqual(why, .some(nil))
        let sets = bodies("SetPreset")
        XCTAssertEqual(sets.count, 1)
        XCTAssertTrue(sets[0].contains("<tptz:PresetToken>3</tptz:PresetToken>"))
        XCTAssertTrue(bodies("RemovePreset").isEmpty)
        XCTAssertEqual(ptz.presetNames(ptz.cameras[0])[3], "Pulpit")
    }

    /// If the camera refuses the replace, the preset keeps its old name.
    func testRefusedReplaceKeepsTheOldName() {
        FakeONVIF.replies["SetPreset"] = (500, "")
        let (ptz, cam) = camera()
        var why: String?? = .none
        ptz.replaceCameraPreset(3, name: "Pulpit", camera: cam.id) { why = .some($0) }
        wait(3) { why != nil }
        XCTAssertNotNil(why ?? nil)
        XCTAssertEqual(ptz.presetNames(ptz.cameras[0])[3], "3")
    }

    /// The Tenveo is known not to keep new presets: shots go straight to replacing one, with no
    /// trial save into a slot that might hold an unlisted joystick preset.
    func testTenveoGoesStraightToReplacing() {
        let (ptz, cam) = camera()
        XCTAssertEqual(ptz.models[cam.id], "IP Camera PTZCamera")
        XCTAssertFalse(ptz.keepsNewPresets(cam))
    }
}
