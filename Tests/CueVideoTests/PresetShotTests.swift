import XCTest
import CueATEM
@testable import CueVideo

/// How "Save shot" keeps a shot, by camera (#5).
final class PresetShotTests: XCTestCase {
    override func tearDown() { UserDefaults.standard.removeObject(forKey: "ptzCameras") }

    func testShotsAreKeptAsPositionsOrCameraPresets() {
        let ptz = PTZController(load: false)
        var sony = PTZCamera(); sony.proto = .sonyUDP
        var onvif = PTZCamera(); onvif.proto = .onvif
        XCTAssertEqual(ShotDeck.saveWay(sony, ptz), .position)
        XCTAssertEqual(ShotDeck.saveWay(onvif, ptz), .newPreset)
    }

    /// ONVIF cameras that don't keep new presets save shots over one the person picks.
    func testCamerasThatDontKeepNewPresetsAskWhichToReplace() {
        XCTAssertEqual(ShotDeck.saveWay(proto: .onvif, reportsPosition: false, keepsNewPresets: true), .newPreset)
        XCTAssertEqual(ShotDeck.saveWay(proto: .onvif, reportsPosition: false, keepsNewPresets: false), .replacePreset)
        XCTAssertEqual(ShotDeck.saveWay(proto: .sonyUDP, reportsPosition: false, keepsNewPresets: false), .chosenPreset)
        XCTAssertEqual(ShotDeck.saveWay(proto: .sonyUDP, reportsPosition: true, keepsNewPresets: true), .position)
    }

    func testPresetsOfferedForReplacingAreInNumberOrder() {
        let c = ShotDeck.replaceChoices([33: "33", 2: "Pulpit", 1: "1"])
        XCTAssertEqual(c.map(\.n), [1, 2, 33])
        XCTAssertEqual(c.map(\.label), ["Preset 1", "2 · Pulpit", "Preset 33"])
    }

    func testPickedPresetNumberMustBeOneTo255() {
        XCTAssertEqual(ShotDeck.slot(" 12 "), 12)
        XCTAssertNil(ShotDeck.slot("0"))
        XCTAssertNil(ShotDeck.slot("256"))
        XCTAssertNil(ShotDeck.slot("pulpit"))
    }
}

/// #9: an ONVIF camera's preset numbers match the camera's own.
final class ONVIFCountFromTests: XCTestCase {
    func testSwitchingToONVIFCountsFromOne() {
        var c = PTZCamera(); c.proto = .sonyUDP; c.firstPreset = 0
        let o = c.switched(to: .onvif)
        XCTAssertEqual(o.proto, .onvif)
        XCTAssertEqual(o.port, VISCAProtocol.onvif.defaultPort)
        XCTAssertEqual(o.firstPreset, 1)
        XCTAssertEqual(c.switched(to: .rawTCP).firstPreset, 0, "other protocols keep their setting")
    }
}
