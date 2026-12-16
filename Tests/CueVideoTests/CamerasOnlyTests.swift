import XCTest
import CueATEM
@testable import CueVideo

/// With no switcher, Operate drives the picked camera: there's always one picked when any
/// camera has an address, and a camera without an address is never picked.
final class CamerasOnlyTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "ptzCameras")
    }

    func testPicksTheFirstCameraWithAnAddress() {
        let ptz = PTZController(load: false)
        var blank = PTZCamera(); blank.name = "Not set up"
        var a = PTZCamera(); a.name = "Cam 1"; a.host = "127.0.0.1"; a.port = 1
        var b = PTZCamera(); b.name = "Cam 2"; b.host = "127.0.0.1"; b.port = 2
        ptz.cameras = [blank, a, b]
        ptz.selected = blank.id
        XCTAssertNil(ptz.picked, "a camera with no address can't be driven")

        ptz.pickFirstIfNeeded()
        XCTAssertEqual(ptz.picked?.id, a.id)

        ptz.selected = b.id
        ptz.pickFirstIfNeeded()
        XCTAssertEqual(ptz.picked?.id, b.id, "a camera picked by hand stays picked")

        ptz.cameras = [blank]
        ptz.pickFirstIfNeeded()
        XCTAssertNil(ptz.picked)
    }
}
