import Foundation

/// A small XML element tree for ONVIF replies. Names are kept without their namespace
/// prefix ("tt:Preset" is "Preset"), since cameras use whatever prefixes they like.
/// Everything in here came from the network: callers treat it as untrusted.
public struct ONVIFElement: Equatable {
    public var name: String
    public var attributes: [String: String] = [:]
    public var text = ""
    public var children: [ONVIFElement] = []

    /// The first child with this name, if any.
    public subscript(_ name: String) -> ONVIFElement? { children.first { $0.name == name } }

    /// Children with this name.
    public func all(_ name: String) -> [ONVIFElement] { children.filter { $0.name == name } }

    /// Follows a path of child names: `el.path("PTZStatus", "MoveStatus", "PanTilt")`.
    public func path(_ names: String...) -> ONVIFElement? {
        var e: ONVIFElement? = self
        for n in names { e = e?[n] }
        return e
    }

    /// Every element with this name at any depth below this one, in document order.
    public func descendants(_ name: String) -> [ONVIFElement] {
        var out: [ONVIFElement] = []
        for c in children {
            if c.name == name { out.append(c) }
            out += c.descendants(name)
        }
        return out
    }

    /// Text with surrounding white space removed.
    public var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Reads XML into `ONVIFElement`, refusing anything too big, too deep or too busy to be an
/// ONVIF reply, so a broken or hostile device can't make the app use lots of memory.
public enum ONVIFXML {
    public static let maxBytes = 256 * 1024
    public static let maxElements = 4000
    public static let maxDepth = 32

    public enum Failure: Error, Equatable { case tooBig, tooDeep, tooMany, notXML(String) }

    public static func parse(_ data: Data) throws -> ONVIFElement {
        guard data.count <= maxBytes else { throw Failure.tooBig }
        let reader = Reader()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = false
        p.shouldResolveExternalEntities = false
        p.delegate = reader
        let ok = p.parse()
        if let f = reader.failure { throw f }
        guard ok, let root = reader.root else {
            throw Failure.notXML(p.parserError?.localizedDescription ?? "unreadable")
        }
        return root
    }

    /// "tt:Preset" → "Preset".
    static func local(_ name: String) -> String {
        guard let i = name.lastIndex(of: ":") else { return name }
        return String(name[name.index(after: i)...])
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var stack: [ONVIFElement] = []
        var root: ONVIFElement?
        var count = 0
        var failure: Failure?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            count += 1
            if count > ONVIFXML.maxElements { fail(.tooMany, parser); return }
            if stack.count >= ONVIFXML.maxDepth { fail(.tooDeep, parser); return }
            var attrs: [String: String] = [:]
            for (k, v) in attributes where !k.hasPrefix("xmlns") { attrs[ONVIFXML.local(k)] = v }
            stack.append(ONVIFElement(name: ONVIFXML.local(name), attributes: attrs))
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty, stack[stack.count - 1].text.count < 4096 else { return }
            stack[stack.count - 1].text += string
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let done = stack.popLast() else { return }
            if stack.isEmpty { root = done } else { stack[stack.count - 1].children.append(done) }
        }

        // No DTDs: an entity could expand a short reply into a huge one.
        func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) { fail(.notXML("DTD"), parser) }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { fail(.notXML("entity"), parser) }

        private func fail(_ f: Failure, _ p: XMLParser) {
            if failure == nil { failure = f }
            p.abortParsing()
        }
    }
}
