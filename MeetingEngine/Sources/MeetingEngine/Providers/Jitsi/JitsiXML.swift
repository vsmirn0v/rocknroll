import Foundation

/// Lightweight immutable XML element tree for XMPP, BOSH, and Jingle stanzas.
public struct JitsiXMLNode: Equatable, Sendable {
    public var name: String
    public var attributes: [String: String]
    public var children: [JitsiXMLNode]
    public var text: String

    public init(
        name: String,
        attributes: [String: String] = [:],
        children: [JitsiXMLNode] = [],
        text: String = ""
    ) {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.text = text
    }

    public var xmlns: String? { attributes["xmlns"] }

    public func firstChild(named localName: String, xmlns: String? = nil) -> JitsiXMLNode? {
        children.first { child in
            child.localName == localName && (xmlns == nil || child.xmlns == xmlns)
        }
    }

    public func children(named localName: String, xmlns: String? = nil) -> [JitsiXMLNode] {
        children.filter { child in
            child.localName == localName && (xmlns == nil || child.xmlns == xmlns)
        }
    }

    public var localName: String {
        if let idx = name.lastIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }

    public var xmlString: String {
        var out = "<\(name)"
        for key in attributes.keys.sorted() {
            if let value = attributes[key] {
                out += " \(key)='\(Self.escapeAttribute(value))'"
            }
        }
        if children.isEmpty && text.isEmpty {
            out += "/>"
            return out
        }
        out += ">"
        if !text.isEmpty {
            out += Self.escapeText(text)
        }
        for child in children {
            out += child.xmlString
        }
        out += "</\(name)>"
        return out
    }

    private static func escapeAttribute(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    public static func parse(_ string: String) -> JitsiXMLNode? {
        guard let data = string.data(using: .utf8) else { return nil }
        return parse(data)
    }

    public static func parse(_ data: Data) -> JitsiXMLNode? {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.root
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var stack: [JitsiXMLNode] = []
        var root: JitsiXMLNode?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let node = JitsiXMLNode(name: elementName, attributes: attributeDict)
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard let finished = stack.popLast() else { return }
            if stack.isEmpty {
                root = finished
            } else {
                stack[stack.count - 1].children.append(finished)
            }
        }
    }
}
