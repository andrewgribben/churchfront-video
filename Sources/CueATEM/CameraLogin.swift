import Foundation
import Security

/// One login kept in this Mac's Keychain. The password never leaves the Keychain; the user
/// name is also kept in the app's preferences, so Setup can show it without opening the
/// Keychain (which makes macOS ask for the Mac's password whenever the app has been rebuilt,
/// and Setup redraws often). It isn't a secret.
struct KeychainLogin {
    let service: String
    let account: String
    let userKey: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func load() -> CameraLogin.Credential? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let s = String(data: data, encoding: .utf8), let nl = s.firstIndex(of: "\n") else { return nil }
        return CameraLogin.Credential(user: String(s[..<nl]), password: String(s[s.index(after: nl)...]))
    }

    /// Saves (or replaces) the login. Returns false if the Keychain refused.
    func save(user: String, password: String) -> Bool {
        clear()
        UserDefaults.standard.set(user, forKey: userKey)
        var item = query
        item[kSecAttrLabel as String] = service
        item[kSecValueData as String] = Data("\(user)\n\(password)".utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func clear() {
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: userKey)
    }

    /// Asks the Keychain only whether the item is there, not for what's in it, so macOS never
    /// asks for the Mac's password to answer this.
    var isSaved: Bool {
        var q = query
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    var savedUser: String? { UserDefaults.standard.string(forKey: userKey) }
}

/// The cameras' admin login, kept in this Mac's Keychain (never in the config file).
/// Only needed for changing presets stored on the cameras themselves; everyday control
/// and CueVideo's own shots work without it. One login is used for every Canon camera.
public enum CameraLogin {
    private static let item = KeychainLogin(service: "CueVideo camera admin login", account: "canon", userKey: "cameraLoginUser")

    public struct Credential: Sendable {
        public let user: String
        public let password: String
        public init(user: String, password: String) { self.user = user; self.password = password }
    }

    public static func load() -> Credential? { item.load() }

    /// Saves (or replaces) the login. Returns false if the Keychain refused.
    @discardableResult
    public static func save(user: String, password: String) -> Bool { item.save(user: user, password: password) }

    public static func clear() { item.clear() }

    /// Whether a login is saved, without opening it (so macOS never asks for the Mac's password).
    public static var isSaved: Bool { item.isSaved }

    /// The saved user name, for showing in Setup (the password is never shown). Nil for a
    /// login saved before this was kept (the login still works).
    public static var savedUser: String? { item.savedUser }
}

/// A camera's stream (RTSP) login, kept in this Mac's Keychain, one per camera. It never goes
/// in the config file or the stream address, so neither the file nor Claude ever holds it.
/// Most cameras' streams need none: PTZOptics and OBSBOT don't by default.
public enum StreamLogin {
    /// Posted, with the camera's id as the object, when its stream login is saved or removed,
    /// so its streams reconnect with the new one.
    public static let changed = Notification.Name("CueVideoStreamLoginChanged")

    private static func item(_ camera: UUID) -> KeychainLogin {
        KeychainLogin(service: "CueVideo camera stream login", account: camera.uuidString, userKey: "streamLoginUser.\(camera.uuidString)")
    }

    public static func load(_ camera: UUID) -> CameraLogin.Credential? { item(camera).load() }

    /// Saves (or replaces) the camera's login. Returns false if the Keychain refused.
    @discardableResult
    public static func save(_ camera: UUID, user: String, password: String) -> Bool {
        let ok = item(camera).save(user: user, password: password)
        NotificationCenter.default.post(name: changed, object: camera)
        return ok
    }

    public static func clear(_ camera: UUID) {
        item(camera).clear()
        NotificationCenter.default.post(name: changed, object: camera)
    }

    /// Whether the camera has a login saved, without opening it (so macOS never asks for the Mac's password).
    public static func isSaved(_ camera: UUID) -> Bool { item(camera).isSaved }

    /// The saved user name, for Setup. The password is never shown.
    public static func savedUser(_ camera: UUID) -> String? { item(camera).savedUser }
}

/// A camera's ONVIF login, kept in this Mac's Keychain, one per camera. ONVIF cameras need it
/// for everything but saying who they are. It never goes in the config file, and Claude can't read it.
public enum ONVIFLogin {
    /// Posted, with the camera's id as the object, when its login is saved or removed, so its
    /// link reconnects with the new one.
    public static let changed = Notification.Name("CueVideoONVIFLoginChanged")

    private static func item(_ camera: UUID) -> KeychainLogin {
        KeychainLogin(service: "CueVideo camera ONVIF login", account: camera.uuidString, userKey: "onvifLoginUser.\(camera.uuidString)")
    }

    public static func load(_ camera: UUID) -> CameraLogin.Credential? { item(camera).load() }

    /// Saves (or replaces) the camera's login. Returns false if the Keychain refused.
    @discardableResult
    public static func save(_ camera: UUID, user: String, password: String) -> Bool {
        let ok = item(camera).save(user: user, password: password)
        NotificationCenter.default.post(name: changed, object: camera)
        return ok
    }

    public static func clear(_ camera: UUID) {
        item(camera).clear()
        NotificationCenter.default.post(name: changed, object: camera)
    }

    public static func isSaved(_ camera: UUID) -> Bool { item(camera).isSaved }
    public static func savedUser(_ camera: UUID) -> String? { item(camera).savedUser }
}

/// Answers the camera's login challenge (Basic or Digest) once with the saved login.
final class LoginDelegate: NSObject, URLSessionTaskDelegate {
    let credential: URLCredential
    init(_ c: CameraLogin.Credential) { credential = URLCredential(user: c.user, password: c.password, persistence: .forSession) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let m = challenge.protectionSpace.authenticationMethod
        if (m == NSURLAuthenticationMethodHTTPBasic || m == NSURLAuthenticationMethodHTTPDigest) && challenge.previousFailureCount == 0 {
            completionHandler(.useCredential, credential)
        } else if m == NSURLAuthenticationMethodHTTPBasic || m == NSURLAuthenticationMethodHTTPDigest {
            completionHandler(.cancelAuthenticationChallenge, nil)  // wrong login: stop rather than loop
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
