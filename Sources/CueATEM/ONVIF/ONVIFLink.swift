import Foundation

/// A PTZ camera driven over ONVIF: joystick and zoom as continuous moves, home, focus, and the
/// camera's own presets (listed, recalled, saved into free slots).
///
/// Everything here runs on the controller's `queue`; requests go out on Swift tasks and their
/// results come back to `queue`. Another controller (a hardware joystick, the camera's web
/// page) may drive the same camera at the same time: nothing here holds the camera exclusively.
final class ONVIFLink: PTZLink, @unchecked Sendable {   // state is only touched on `queue`
    let camera: PTZCamera
    private let queue: DispatchQueue
    var onState: ((Bool) -> Void)?
    var onPresets: (([Int: String]) -> Void)?
    var onModel: ((String) -> Void)?
    var onExposurePresets: ((Set<Int>) -> Void)?
    var onExposure: ((CameraExposure) -> Void)?
    var onControl: ((Bool) -> Void)?
    var onDriveTiming: ((DriveTiming) -> Void)?
    private var online = false { didSet { if online != oldValue { onState?(online) } } }

    /// How often the camera is asked whether it's moving, to know it's still there.
    static var heartbeat: TimeInterval = 5
    /// A continuous move lasts this long unless renewed: if CueVideo stops talking to the
    /// camera mid-move (the Mac sleeps, the network drops), the camera stops by itself.
    static let deadMan: TimeInterval = 2
    /// How fast the camera turns at an ONVIF velocity v (0…1): about fullSpeedDegrees · v^speedCurve
    /// degrees a second. Measured from the picture on two Tenveo PTZCameras (#6), as frame widths
    /// a second at their preset 1 and given in degrees for the 40° view the tracker assumes
    /// when a camera can't report its zoom:
    ///
    ///     v       0.05   0.1    0.2    0.3    0.4
    ///     .173    0.08   0.16   0.40   0.80   1.18   frame widths a second
    ///     .20     0.04   0.18   0.47   0.46   0.90
    ///     curve   0.07   0.17   0.41   0.69   1.00   (3.24 · v^1.28)
    ///
    /// The cameras turn in steps (speed about doubles from one to the next, and where the steps
    /// fall differs a little between the two), so any v gets within a step of the curve. Tilt
    /// matches pan. Faster than 0.4 wasn't measured: the curve is carried on to full speed.
    static let fullSpeedDegrees = 130.0
    static let speedCurve = 1.28

    /// The ONVIF velocity (-1…1) for a speed in degrees a second.
    static func velocity(degrees d: Double) -> Double {
        guard d != 0, d.isFinite else { return 0 }
        let v = pow(min(1, abs(d) / fullSpeedDegrees), 1 / speedCurve)
        return d < 0 ? -v : v
    }
    /// For tests: how requests reach the camera (a pretend camera). Nil means the network.
    static var sessionConfiguration: (() -> URLSessionConfiguration)?

    private var client: ONVIFClient?
    private var profile: ONVIFProfile?
    /// Bumped on every start and stop, so replies from an older connection are ignored.
    private var generation = 0
    private var timer: DispatchSourceTimer?
    private var misses = 0
    private var lastBeat = Date.distantPast
    private var lastPresetRead = Date.distantPast
    /// The camera's presets by CueVideo's preset number, and their tokens.
    private var tokens: [Int: String] = [:]

    // Motion: pan, tilt and zoom together, latest wins.
    struct Motion: Equatable {
        var pan = 0.0, tilt = 0.0, zoom = 0.0
        var isStop: Bool { pan == 0 && tilt == 0 && zoom == 0 }
    }
    private var want = Motion()
    private var sent: Motion?
    private var sentAt = Date.distantPast
    private var sending = false
    private var stopTries = 0
    private var stopEchoed = true

    init(_ camera: PTZCamera, queue: DispatchQueue) {
        self.camera = camera
        self.queue = queue
    }

    /// For tests: where the login comes from. Nil means the Keychain.
    static var loginSource: ((UUID) -> CameraLogin.Credential?)?
    private static func login(_ id: UUID) -> CameraLogin.Credential? { loginSource?(id) ?? ONVIFLogin.load(id) }

    // MARK: Connecting

    func start() {
        generation += 1
        let gen = generation
        guard !camera.host.isEmpty else { return }
        let c = ONVIFClient(host: camera.host, port: camera.port, credential: Self.login(camera.id),
                            configuration: Self.sessionConfiguration?())
        client = c
        profile = nil
        sent = nil; sending = false
        Task { [weak self] in
            do {
                let info = try await c.connect()
                let profiles = try await c.profiles()
                guard let p = profiles.first(where: { $0.ptzConfiguration != nil }) ?? profiles.first else {
                    throw ONVIFError.badReply("no media profile")
                }
                self?.queue.async {
                    guard let self, gen == self.generation else { return }
                    self.profile = p
                    self.misses = 0
                    self.lastBeat = Date()
                    self.online = true
                    self.onModel?([info.manufacturer, info.model].filter { !$0.isEmpty }.joined(separator: " "))
                    self.readPresets()
                    self.watch(gen)
                    self.pump()
                }
            } catch {
                self?.queue.async {
                    guard let self, gen == self.generation else { return }
                    self.online = false
                    // Without a login there's nothing to retry until one is saved (which restarts the link).
                    let wait: TimeInterval = (error as? ONVIFError) == .notAuthorized ? 30 : 5
                    self.queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                        guard let self, gen == self.generation else { return }
                        self.start()
                    }
                }
            }
        }
    }

    func stop() {
        // Leave the camera still: a last stop if it was moving.
        if let c = client, let p = profile?.token, !(sent?.isStop ?? true) || !want.isStop {
            Task { try? await c.stop(profile: p) }
        }
        generation += 1
        timer?.cancel(); timer = nil
        client = nil; profile = nil
        online = false
    }

    /// Asks the camera whether it's moving every few seconds (to know it's there), renews a
    /// move before its dead man's timeout, and reads the presets now and then (another
    /// controller may have changed them).
    private func watch(_ gen: Int) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self, gen == self.generation else { return }
            if !self.want.isStop, Date().timeIntervalSince(self.sentAt) > Self.deadMan / 2 { self.sent = nil; self.pump() }
            if Date().timeIntervalSince(self.lastBeat) >= Self.heartbeat { self.beat(gen) }
            if Date().timeIntervalSince(self.lastPresetRead) >= 30 { self.readPresets() }
        }
        timer = t
        t.resume()
    }

    private func beat(_ gen: Int) {
        guard let c = client, let p = profile?.token else { return }
        lastBeat = Date()
        Task { [weak self] in
            let ok = (try? await c.status(profile: p)) != nil
            self?.queue.async {
                guard let self, gen == self.generation else { return }
                if ok { self.misses = 0; self.online = true; return }
                self.misses += 1
                if self.misses >= 2 { self.online = false; self.start() }   // gone: connect again from scratch
            }
        }
    }

    // MARK: Presets

    /// CueVideo numbers presets the way it does for VISCA: number n is camera preset
    /// n - 1 + firstPreset ("Count from 0" or "from 1"). Presets with tokens that aren't
    /// numbers are numbered after the others, in name order.
    static func numbered(_ presets: [ONVIFPreset], firstPreset: Int) -> [Int: ONVIFPreset] {
        var out: [Int: ONVIFPreset] = [:]
        var other: [ONVIFPreset] = []
        for p in presets {
            if let t = Int(p.token), t >= 0, t < 100_000 {
                let n = t + 1 - firstPreset
                if n >= 1 { out[n] = p } else { other.append(p) }
            } else {
                other.append(p)
            }
        }
        var next = (out.keys.max() ?? 0) + 1
        for p in other.sorted(by: { ($0.name, $0.token) < ($1.name, $1.token) }) { out[next] = p; next += 1 }
        return out
    }

    private func readPresets(then: (() -> Void)? = nil) {
        guard let c = client, let p = profile?.token else { then?(); return }
        lastPresetRead = Date()
        let gen = generation, first = camera.firstPreset
        Task { [weak self] in
            let list = try? await c.presets(profile: p)
            self?.queue.async {
                guard let self, gen == self.generation else { return }
                if let list {
                    let n = Self.numbered(list, firstPreset: first)
                    self.tokens = n.mapValues(\.token)
                    self.onPresets?(n.mapValues(\.name))
                }
                then?()
            }
        }
    }

    /// The token for preset n: the one the camera listed, or for a new one, the number's own token.
    private func token(_ n: Int) -> String { tokens[n] ?? String(n - 1 + camera.firstPreset) }

    // MARK: Moving

    func drive(pan: Double, tilt: Double) {
        // The joystick sends -1…1 with a curve for fine control near the middle; ONVIF takes -1…1 as is.
        want.pan = min(1, max(-1, pan * abs(pan)))
        want.tilt = min(1, max(-1, tilt * abs(tilt)))
        pump()
    }

    func driveRaw(pan: Int, tilt: Int) {
        // Hundredths of a degree a second to -1…1, on the measured curve (see fullSpeedDegrees).
        want.pan = Self.velocity(degrees: Double(pan) / 100)
        want.tilt = Self.velocity(degrees: Double(tilt) / 100)
        pump()
    }

    func zoom(_ v: Double) {
        want.zoom = min(1, max(-1, v))
        pump()
    }

    /// Sends the wanted motion when nothing is on its way. A stop is sent twice, a moment
    /// apart, and a stop that fails is tried again, so the camera is never left moving.
    private func pump() {
        guard !sending, let c = client, let p = profile?.token else { return }
        let m = want
        if m == sent {
            guard m.isStop, !stopEchoed else { return }
            stopEchoed = true   // the second stop
        } else if m.isStop {
            stopEchoed = false
        }
        sending = true
        let gen = generation
        Task { [weak self] in
            var ok = true
            do {
                if m.isStop { try await c.stop(profile: p) }
                else { try await c.continuousMove(profile: p, pan: m.pan, tilt: m.tilt, zoom: m.zoom, timeout: Self.deadMan) }
            } catch { ok = false }
            self?.queue.async {
                guard let self, gen == self.generation else { return }
                self.sending = false
                if ok || !m.isStop || self.stopTries >= 3 {
                    self.sent = m
                    self.sentAt = Date()
                    self.stopTries = 0
                } else {
                    self.stopTries += 1          // a stop that didn't go through: again shortly
                    self.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.pump() }
                    return
                }
                if self.want != m { self.pump() }
                else if m.isStop, !self.stopEchoed {
                    self.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.pump() }
                }
            }
        }
    }

    func home() { run { c, p in try await c.gotoHome(profile: p.token) } }

    func recall(_ n: Int) {
        let t = token(n)
        run { c, p in try await c.gotoPreset(profile: p.token, token: t) }
    }

    /// Saves where the camera is as preset n, only if the camera has no preset there yet.
    func store(_ n: Int) {
        let t = token(n)
        run({ c, p in try await c.setPreset(profile: p.token, token: t, name: "\(n)") }) { [weak self] _ in self?.readPresets() }
    }

    /// The highest preset number "Save shot" uses; slots above are left for other uses (and tests).
    static let lastShotPreset = 99

    /// Saves where the camera is as a new preset named `name`, in the lowest slot the camera
    /// doesn't list, then reads the list again to check the camera kept it. Some cameras
    /// (the Tenveo PTZCamera) accept a preset they then don't list; that one is removed again
    /// and the save is reported as failed, so a shot never points at a preset nobody can see.
    func savePreset(name: String, _ done: @escaping (Result<Int, PresetError>) -> Void) {
        let first = camera.firstPreset
        var result: Result<Int, PresetError> = .failure(PresetError("The camera didn't answer."))
        run({ c, p in
            let before = try await c.presets(profile: p.token)
            let taken = Set(before.map(\.token))
            guard let n = (1...Self.lastShotPreset).first(where: { !taken.contains(String($0 - 1 + first)) }) else {
                result = .failure(PresetError("The camera has no free preset slot up to \(Self.lastShotPreset)."))
                return
            }
            let t = String(n - 1 + first)
            let kept = try await c.setPreset(profile: p.token, token: t, name: String((name.isEmpty ? "Shot \(n)" : name).prefix(32)))
            let after = try await c.presets(profile: p.token)
            if after.contains(where: { $0.token == kept }) {
                result = .success(n)
            } else {
                try? await c.removePreset(profile: p.token, token: kept)
                result = .failure(PresetError("The camera took the preset but doesn't list it, so it wasn't kept.", notKept: true))
            }
        }) { [weak self] err in
            if let err, case .failure = result { result = .failure(PresetError("The camera refused: \(err)")) }
            guard let self else { done(result); return }
            self.readPresets { done(result) }
        }
    }

    /// Writes over preset n with where the camera is now, keeping its name.
    func replacePreset(_ n: Int, _ done: @escaping (String?) -> Void) {
        guard let t = tokens[n] else { done("The camera has no preset \(n)."); return }
        run({ c, p in
            let name = try await c.presets(profile: p.token).first(where: { $0.token == t })?.name ?? "\(n)"
            _ = try await c.setPreset(profile: p.token, token: t, name: name, replacing: true)
        }) { [weak self] err in
            guard let self else { done(err.map { "\($0)" }); return }
            self.readPresets { done(err.map { "The camera refused: \($0)" }) }
        }
    }

    func deletePreset(_ n: Int, _ done: @escaping (String?) -> Void) {
        guard tokens[n] != nil else { done("The camera has no preset \(n)."); return }
        let t = token(n)
        run({ c, p in try await c.removePreset(profile: p.token, token: t) }) { [weak self] err in
            self?.readPresets { done(err.map { "\($0)" }) }
        }
    }

    // MARK: Focus

    func autoFocus(_ on: Bool) {
        run { c, p in
            guard let v = p.videoSource else { return }
            try await c.setAutoFocus(videoSource: v, on: on)
        }
    }

    /// ONVIF has no one-push focus. A camera already on autofocus is left alone; one on manual
    /// focus gets autofocus for two seconds, then goes back to manual.
    func focusOnce() {
        run { c, p in
            guard let v = p.videoSource, try await c.autoFocusIsOn(videoSource: v) == false else { return }
            try await c.setAutoFocus(videoSource: v, on: true)
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try await c.setAutoFocus(videoSource: v, on: false)
        }
    }

    // MARK: Not available over ONVIF on these cameras

    /// ONVIF cameras like the Tenveo don't report where they are, so there's nothing to read.
    func readPosition(_ done: @escaping (PTZPosition?) -> Void) { done(nil) }
    func readZoom(_ done: @escaping (Int?) -> Void) { done(nil) }
    func goTo(_ p: PTZPosition) {}
    func readExposure() {}
    func setExposure(_ e: PTZExposure) {}
    func autoExposure() {}

    // MARK: Helpers

    /// Runs one request against the connected camera; `done` (on `queue`) gets the error, if any.
    private func run(_ work: @escaping (ONVIFClient, ONVIFProfile) async throws -> Void, done: ((Error?) -> Void)? = nil) {
        guard let c = client, let p = profile else { done?(ONVIFError.network("not connected")); return }
        let gen = generation
        Task { [weak self] in
            var err: Error?
            do { try await work(c, p) } catch { err = error }
            self?.queue.async {
                guard let self, gen == self.generation else { return }
                done?(err)
            }
        }
    }
}
