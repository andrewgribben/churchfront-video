import Foundation

// MARK: - What a camera tells us

public struct ONVIFDeviceInfo: Equatable, Sendable {
    public var manufacturer = "", model = "", firmware = "", serial = ""
}

public struct ONVIFProfile: Equatable, Sendable {
    public var token: String
    public var name: String
    /// The PTZ configuration in this profile, if it has one. Only profiles with one can move the camera.
    public var ptzConfiguration: String?
    public var videoSource: String?
}

public struct ONVIFPreset: Equatable, Sendable {
    public var token: String
    public var name: String
}

public struct ONVIFNode: Equatable, Sendable {
    public var token: String
    public var maxPresets: Int
    public var homeSupported: Bool
    public var continuous: Bool
    public var absolute: Bool
    public var relative: Bool
}

public struct ONVIFStatus: Equatable, Sendable {
    /// True while moving, false when idle, nil when the camera didn't say.
    public var panTiltMoving: Bool?
    public var zoomMoving: Bool?
    public init(panTiltMoving: Bool?, zoomMoving: Bool?) { self.panTiltMoving = panTiltMoving; self.zoomMoving = zoomMoving }
}

public enum ONVIFError: Error, Equatable, CustomStringConvertible {
    /// No login saved, or the camera turned it down.
    case notAuthorized
    case fault(ONVIFSOAP.Fault)
    case http(Int)
    case network(String)
    case badReply(String)
    case noService(String)
    /// A preset save would have written over a preset that's already on the camera.
    case presetTaken(String)

    public var description: String {
        switch self {
        case .notAuthorized: return "The camera turned down the login. Check the ONVIF user name and password."
        case .fault(let f): return "The camera said: \(f)"
        case .http(let c): return "The camera answered HTTP \(c)."
        case .network(let m): return "Couldn't reach the camera: \(m)"
        case .badReply(let m): return "The camera's reply didn't make sense (\(m))."
        case .noService(let s): return "The camera has no ONVIF \(s) service."
        case .presetTaken(let t): return "Camera preset \(t) is already in use, so it wasn't written over."
        }
    }
}

// MARK: - Client

/// Talks ONVIF to one camera: finds its services, logs in with WS-Security (or HTTP Digest),
/// and sends the few PTZ, media and imaging requests CueVideo uses. It never changes the
/// camera's settings beyond moving it, focusing it and presets the caller asks for.
public actor ONVIFClient {
    public enum Service: String { case device, media, ptz, imaging }

    public nonisolated let host: String
    public nonisolated let port: UInt16
    public private(set) var credential: CameraLogin.Credential?
    private let session: URLSession
    private let timeout: TimeInterval
    /// Service addresses the camera gave, always on `host` (see `rebase`).
    public private(set) var services: [Service: URL] = [:]
    /// The camera's clock minus this Mac's, when its UTC clock is set wrong. WS-Security
    /// stamps are sent in real UTC first; this is tried once when the camera turns that down.
    private var cameraClockOffset: TimeInterval?
    private var useCameraClock = false

    public init(host: String, port: UInt16, credential: CameraLogin.Credential?, configuration: URLSessionConfiguration? = nil, timeout: TimeInterval = 3) {
        self.host = host
        self.port = port
        self.credential = credential
        self.timeout = timeout
        let cfg = configuration ?? .ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: cfg, delegate: credential.map(DigestOnlyDelegate.init), delegateQueue: nil)
        services[.device] = URL(string: "http://\(Self.hostForURL(host)):\(port)/onvif/device_service")
    }

    deinit { session.invalidateAndCancel() }

    nonisolated static func hostForURL(_ h: String) -> String { h.contains(":") && !h.hasPrefix("[") ? "[\(h)]" : h }

    // MARK: Device

    /// Reads the camera's clock and service addresses (neither needs a login), then who made it
    /// (which does), proving the login works.
    @discardableResult
    public func connect() async throws -> ONVIFDeviceInfo {
        try? await readClock()
        let caps = try await call(.device, "<tds:GetCapabilities><tds:Category>All</tds:Category></tds:GetCapabilities>", auth: false)
        for (name, svc) in [("Media", Service.media), ("PTZ", .ptz), ("Imaging", .imaging), ("Device", .device)] {
            if let x = caps.descendants(name).first?["XAddr"]?.value, let u = rebase(x) { services[svc] = u }
        }
        let info = try await call(.device, "<tds:GetDeviceInformation/>")
        return ONVIFDeviceInfo(manufacturer: info["Manufacturer"]?.value ?? "", model: info["Model"]?.value ?? "",
                               firmware: info["FirmwareVersion"]?.value ?? "", serial: info["SerialNumber"]?.value ?? "")
    }

    /// Keeps a service address's port and path but always on the camera's own address, so a
    /// reply can never send the login (or anything else) to another machine.
    nonisolated func rebase(_ xaddr: String) -> URL? {
        let first = xaddr.split(separator: " ").first.map(String.init) ?? xaddr
        guard var c = URLComponents(string: first), c.scheme == "http" || c.scheme == "https" else { return nil }
        c.host = host
        if c.port == nil { c.port = c.scheme == "https" ? 443 : 80 }
        c.query = nil
        c.fragment = nil
        return c.url
    }

    private func readClock() async throws {
        let r = try await call(.device, "<tds:GetSystemDateAndTime/>", auth: false)
        guard let utc = r.descendants("UTCDateTime").first,
              let y = Int(utc.path("Date", "Year")?.value ?? ""), let mo = Int(utc.path("Date", "Month")?.value ?? ""),
              let d = Int(utc.path("Date", "Day")?.value ?? ""), let h = Int(utc.path("Time", "Hour")?.value ?? ""),
              let mi = Int(utc.path("Time", "Minute")?.value ?? ""), let s = Int(utc.path("Time", "Second")?.value ?? "") else { return }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        guard let t = cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)) else { return }
        let off = t.timeIntervalSinceNow
        cameraClockOffset = abs(off) > 5 ? off : nil
    }

    // MARK: Media

    public func profiles() async throws -> [ONVIFProfile] {
        let r = try await call(.media, "<trt:GetProfiles/>")
        return r.all("Profiles").prefix(32).compactMap { p in
            guard let token = p.attributes["token"], !token.isEmpty else { return nil }
            return ONVIFProfile(token: token, name: p["Name"]?.value ?? token,
                                ptzConfiguration: p["PTZConfiguration"]?.attributes["token"],
                                videoSource: p["VideoSourceConfiguration"]?["SourceToken"]?.value)
        }
    }

    // MARK: PTZ

    public func nodes() async throws -> [ONVIFNode] {
        let r = try await call(.ptz, "<tptz:GetNodes/>")
        return r.all("PTZNode").prefix(8).map { n in
            let spaces = n["SupportedPTZSpaces"]
            return ONVIFNode(token: n.attributes["token"] ?? "",
                             maxPresets: Int(n["MaximumNumberOfPresets"]?.value ?? "") ?? 0,
                             homeSupported: n["HomeSupported"]?.value == "true",
                             continuous: spaces?["ContinuousPanTiltVelocitySpace"] != nil,
                             absolute: spaces?["AbsolutePanTiltPositionSpace"] != nil,
                             relative: spaces?["RelativePanTiltTranslationSpace"] != nil)
        }
    }

    public func presets(profile: String) async throws -> [ONVIFPreset] {
        let r = try await call(.ptz, "<tptz:GetPresets><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken></tptz:GetPresets>")
        return r.all("Preset").prefix(1024).compactMap { p in
            guard let token = p.attributes["token"], !token.isEmpty, token.count <= 64 else { return nil }
            return ONVIFPreset(token: token, name: String((p["Name"]?.value ?? token).prefix(64)))
        }
    }

    /// Whether the camera is moving. Some cameras (the Tenveo PTZCamera, for one) send an empty
    /// GetStatusResponse before the real one, so the last status in the reply is used.
    public func status(profile: String) async throws -> ONVIFStatus {
        let body = try await callBody(.ptz, "<tptz:GetStatus><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken></tptz:GetStatus>")
        guard let s = body.descendants("PTZStatus").last else { throw ONVIFError.badReply("no PTZStatus") }
        func moving(_ e: ONVIFElement?) -> Bool? { e.map { $0.value.uppercased() == "MOVING" } }
        return ONVIFStatus(panTiltMoving: moving(s.path("MoveStatus", "PanTilt")), zoomMoving: moving(s.path("MoveStatus", "Zoom")))
    }

    /// Moves at a speed, each from -1 to 1, until `Stop` or until `timeout` runs out (a dead
    /// man's switch: a camera that stops hearing from us stops by itself).
    public func continuousMove(profile: String, pan: Double, tilt: Double, zoom: Double, timeout: TimeInterval = 2) async throws {
        func v(_ x: Double) -> String { String(format: "%.3f", min(1, max(-1, x.isFinite ? x : 0))) }
        // Both axes every time: cameras differ on what an axis left out does.
        let velocity = "<tt:PanTilt x=\"\(v(pan))\" y=\"\(v(tilt))\"/><tt:Zoom x=\"\(v(zoom))\"/>"
        let t = String(format: "PT%.1fS", max(0.5, min(30, timeout)))
        _ = try await call(.ptz, "<tptz:ContinuousMove><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken>"
            + "<tptz:Velocity>\(velocity)</tptz:Velocity><tptz:Timeout>\(t)</tptz:Timeout></tptz:ContinuousMove>")
    }

    public func stop(profile: String, panTilt: Bool = true, zoom: Bool = true) async throws {
        _ = try await call(.ptz, "<tptz:Stop><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken>"
            + "<tptz:PanTilt>\(panTilt)</tptz:PanTilt><tptz:Zoom>\(zoom)</tptz:Zoom></tptz:Stop>")
    }

    public func gotoPreset(profile: String, token: String) async throws {
        _ = try await call(.ptz, "<tptz:GotoPreset><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken>"
            + "<tptz:PresetToken>\(ONVIFSOAP.escape(token))</tptz:PresetToken></tptz:GotoPreset>")
    }

    public func gotoHome(profile: String) async throws {
        _ = try await call(.ptz, "<tptz:GotoHomePosition><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken></tptz:GotoHomePosition>")
    }

    /// Saves where the camera is as preset `token`. Refuses (`presetTaken`) if the camera
    /// already has a preset with that token, unless `replacing` is set: presets other people
    /// made are never written over by accident.
    @discardableResult
    public func setPreset(profile: String, token: String, name: String, replacing: Bool = false) async throws -> String {
        if !replacing, try await presets(profile: profile).contains(where: { $0.token == token }) {
            throw ONVIFError.presetTaken(token)
        }
        let r = try await call(.ptz, "<tptz:SetPreset><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken>"
            + "<tptz:PresetName>\(ONVIFSOAP.escape(name))</tptz:PresetName><tptz:PresetToken>\(ONVIFSOAP.escape(token))</tptz:PresetToken></tptz:SetPreset>")
        return r["PresetToken"]?.value ?? token
    }

    public func removePreset(profile: String, token: String) async throws {
        _ = try await call(.ptz, "<tptz:RemovePreset><tptz:ProfileToken>\(ONVIFSOAP.escape(profile))</tptz:ProfileToken>"
            + "<tptz:PresetToken>\(ONVIFSOAP.escape(token))</tptz:PresetToken></tptz:RemovePreset>")
    }

    // MARK: Imaging (focus)

    /// Pulls focus at a speed (negative is near). Cameras give their own range; the Tenveo's is -7…7.
    public func focusMove(videoSource: String, speed: Double) async throws {
        _ = try await call(.imaging, "<timg:Move><timg:VideoSourceToken>\(ONVIFSOAP.escape(videoSource))</timg:VideoSourceToken>"
            + "<timg:Focus><tt:Continuous><tt:Speed>\(String(format: "%.2f", speed))</tt:Speed></tt:Continuous></timg:Focus></timg:Move>")
    }

    public func focusStop(videoSource: String) async throws {
        _ = try await call(.imaging, "<timg:Stop><timg:VideoSourceToken>\(ONVIFSOAP.escape(videoSource))</timg:VideoSourceToken></timg:Stop>")
    }

    /// Whether autofocus is on, if the camera says.
    public func autoFocusIsOn(videoSource: String) async throws -> Bool? {
        let r = try await call(.imaging, "<timg:GetImagingSettings><timg:VideoSourceToken>\(ONVIFSOAP.escape(videoSource))</timg:VideoSourceToken></timg:GetImagingSettings>")
        return r.descendants("AutoFocusMode").first.map { $0.value.uppercased() == "AUTO" }
    }

    /// Turns autofocus on or off. Not kept over a restart of the camera (ForcePersistence false).
    public func setAutoFocus(videoSource: String, on: Bool) async throws {
        _ = try await call(.imaging, "<timg:SetImagingSettings><timg:VideoSourceToken>\(ONVIFSOAP.escape(videoSource))</timg:VideoSourceToken>"
            + "<timg:ImagingSettings><tt:Focus><tt:AutoFocusMode>\(on ? "AUTO" : "MANUAL")</tt:AutoFocusMode></tt:Focus></timg:ImagingSettings>"
            + "<timg:ForcePersistence>false</timg:ForcePersistence></timg:SetImagingSettings>")
    }

    // MARK: Sending

    /// Sends one request and gives back the first element in the reply's body.
    @discardableResult
    public func call(_ service: Service, _ body: String, auth: Bool = true) async throws -> ONVIFElement {
        let b = try await callBody(service, body, auth: auth)
        guard let first = b.children.first else { throw ONVIFError.badReply("empty body") }
        return first
    }

    /// Sends one request and gives back the reply's whole body. A login the camera turns down
    /// is tried once more with the camera's own clock, for cameras whose UTC clock is wrong.
    func callBody(_ service: Service, _ body: String, auth: Bool = true) async throws -> ONVIFElement {
        guard let url = services[service] ?? (service == .device ? nil : services[.device]) else { throw ONVIFError.noService(service.rawValue) }
        do {
            return try await send(url, body, auth: auth)
        } catch ONVIFError.notAuthorized where auth && !useCameraClock && cameraClockOffset != nil {
            useCameraClock = true
            do { return try await send(url, body, auth: auth) } catch { useCameraClock = false; throw error }
        }
    }

    private func send(_ url: URL, _ body: String, auth: Bool) async throws -> ONVIFElement {
        var security: String?
        if auth {
            guard let c = credential else { throw ONVIFError.notAuthorized }
            let now = Date().addingTimeInterval(useCameraClock ? (cameraClockOffset ?? 0) : 0)
            security = ONVIFSOAP.usernameToken(user: c.user, password: c.password, created: now)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/soap+xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(ONVIFSOAP.envelope(body: body, security: security).utf8)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw ONVIFError.network((error as? URLError)?.localizedDescription ?? "\(error)")
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard data.count <= ONVIFXML.maxBytes else { throw ONVIFError.badReply("too big") }
        // Some cameras answer HTTP 400 or 500 with a SOAP fault, others with nothing at all.
        let root = data.isEmpty ? nil : try? ONVIFXML.parse(data)
        if let root, let b = ONVIFSOAP.body(root) {
            if let f = ONVIFSOAP.fault(b) { throw f.notAuthorized || code == 401 ? ONVIFError.notAuthorized : ONVIFError.fault(f) }
            if (200..<300).contains(code) { return b }
        }
        if code == 401 || code == 403 { throw ONVIFError.notAuthorized }
        if !(200..<300).contains(code) { throw ONVIFError.http(code) }
        throw ONVIFError.badReply(root == nil ? "not XML" : "not a SOAP envelope")
    }
}

/// Answers an HTTP login challenge with Digest only. Basic would send the password in the
/// clear over HTTP, so it's turned down (the camera then offers Digest, or WS-Security does).
final class DigestOnlyDelegate: NSObject, URLSessionTaskDelegate {
    let credential: URLCredential
    init(_ c: CameraLogin.Credential) { credential = URLCredential(user: c.user, password: c.password, persistence: .forSession) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodHTTPDigest:
            if challenge.previousFailureCount == 0 { completionHandler(.useCredential, credential) }
            else { completionHandler(.cancelAuthenticationChallenge, nil) }   // wrong login: stop, don't loop
        case NSURLAuthenticationMethodHTTPBasic:
            completionHandler(.rejectProtectionSpace, nil)
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
