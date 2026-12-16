import Foundation
import CryptoKit

/// SOAP 1.2 envelopes and WS-Security login for ONVIF, written by hand: ONVIF needs only a
/// handful of short messages, so no SOAP library is used.
public enum ONVIFSOAP {
    static let namespaces = [
        "xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\"",
        "xmlns:tds=\"http://www.onvif.org/ver10/device/wsdl\"",
        "xmlns:trt=\"http://www.onvif.org/ver10/media/wsdl\"",
        "xmlns:tptz=\"http://www.onvif.org/ver20/ptz/wsdl\"",
        "xmlns:timg=\"http://www.onvif.org/ver20/imaging/wsdl\"",
        "xmlns:tt=\"http://www.onvif.org/ver10/schema\"",
    ].joined(separator: " ")

    /// Escapes text for use inside an element or attribute.
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(ch)
            }
        }
        return out
    }

    /// A whole message: the body's XML (already escaped where needed) and an optional login header.
    public static func envelope(body: String, security: String? = nil) -> String {
        let header = security.map { "<s:Header>\($0)</s:Header>" } ?? ""
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?><s:Envelope \(namespaces)>\(header)<s:Body>\(body)</s:Body></s:Envelope>"
    }

    /// The time format WS-Security uses: UTC, with milliseconds.
    static func timestamp(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }

    /// Base64(SHA-1(nonce + created + password)), as WS-Security's UsernameToken profile says.
    /// The password itself is never sent.
    public static func passwordDigest(nonce: Data, created: String, password: String) -> String {
        var d = Data()
        d.append(nonce)
        d.append(Data(created.utf8))
        d.append(Data(password.utf8))
        return Data(Insecure.SHA1.hash(data: d)).base64EncodedString()
    }

    /// The WS-Security header for a login, stamped `created` (the camera's idea of now).
    public static func usernameToken(user: String, password: String, created: Date, nonce: Data? = nil) -> String {
        let n = nonce ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let c = timestamp(created)
        let digest = passwordDigest(nonce: n, created: c, password: password)
        return "<wsse:Security s:mustUnderstand=\"1\" "
            + "xmlns:wsse=\"http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd\" "
            + "xmlns:wsu=\"http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd\">"
            + "<wsse:UsernameToken><wsse:Username>\(escape(user))</wsse:Username>"
            + "<wsse:Password Type=\"http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest\">\(digest)</wsse:Password>"
            + "<wsse:Nonce EncodingType=\"http://docs.oasis-open.org/wss/2004/01/oasis-200401-soap-message-security-1.0#Base64Binary\">\(n.base64EncodedString())</wsse:Nonce>"
            + "<wsu:Created>\(c)</wsu:Created></wsse:UsernameToken></wsse:Security>"
    }

    /// A SOAP fault the camera sent back.
    public struct Fault: Error, Equatable, CustomStringConvertible {
        public var code: String
        public var subcodes: [String]
        public var reason: String
        /// The camera turned down the login (or wants one).
        public var notAuthorized: Bool {
            subcodes.contains { $0.hasSuffix("NotAuthorized") || $0.hasSuffix("FailedAuthentication") }
                || reason.localizedCaseInsensitiveContains("not authorized")
                || reason.localizedCaseInsensitiveContains("authority failure")
        }
        public var description: String { reason.isEmpty ? ([code] + subcodes).joined(separator: " / ") : reason }
    }

    /// The Body of a reply, if the reply is a SOAP envelope.
    public static func body(_ root: ONVIFElement) -> ONVIFElement? {
        root.name == "Envelope" ? root["Body"] : nil
    }

    /// The fault in a reply's body, if it holds one.
    public static func fault(_ body: ONVIFElement) -> Fault? {
        guard let f = body["Fault"] else { return nil }
        var subs: [String] = []
        var sub = f.path("Code", "Subcode")
        while let s = sub, subs.count < 8 {
            subs.append(ONVIFXML.local(s["Value"]?.value ?? ""))
            sub = s["Subcode"]
        }
        let reason = f.path("Reason", "Text")?.value ?? f["faultstring"]?.value ?? ""
        return Fault(code: ONVIFXML.local(f.path("Code", "Value")?.value ?? f["faultcode"]?.value ?? ""),
                     subcodes: subs, reason: String(reason.prefix(300)))
    }
}
