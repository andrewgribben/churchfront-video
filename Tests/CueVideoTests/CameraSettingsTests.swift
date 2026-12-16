import XCTest
import Combine
import CueATEM
@testable import CueVideo

/// Camera edits made in Setup go to the setup file once and settle; they never bounce back.
final class CameraSettingsTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "ptzCameras")
    }

    private func wait(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Changing a camera's protocol used to set the protocol and then the port: two changes,
    /// each saved a moment later. Saving the older one put it back on the cameras, which saved
    /// it again, and the app flipped between the two for good (restarting every camera link).
    func testTwoQuickEditsSettleOnTheLatest() {
        let ptz = PTZController(load: false)
        var file: [PTZCamera] = []
        var saves = 0
        // What ConfigStore does: save to the file, then put the file's cameras on the controller.
        let follow = ConfigStore.followCameras(ptz) { cams in
            saves += 1
            file = cams
            if ptz.cameras != file { ptz.cameras = file }
        }
        var cam = PTZCamera()
        cam.name = "Cam 1"
        cam.proto = .sonyUDP
        cam.port = 52381
        ptz.cameras = [cam]
        wait(0.1)
        saves = 0

        ptz.cameras[0].proto = .rawTCP
        ptz.cameras[0].port = 5678
        wait(0.5)

        XCTAssertEqual(ptz.cameras.first?.proto, .rawTCP)
        XCTAssertEqual(ptz.cameras.first?.port, 5678)
        XCTAssertEqual(file, ptz.cameras)
        XCTAssertLessThanOrEqual(saves, 2, "camera edits kept bouncing between the app and the file")

        // Fast typing in the address field: several changes before the run loop turns.
        saves = 0
        for host in ["1", "19", "192", "192."] { ptz.cameras[0].host = host }
        ptz.cameras[0].host = ""
        wait(0.5)
        XCTAssertEqual(ptz.cameras.first?.host, "")
        XCTAssertEqual(file, ptz.cameras)
        XCTAssertLessThanOrEqual(saves, 1)
        follow.cancel()
    }
}
