import Foundation

/// A tiny XML tree, enough to read EPUB package files, contents pages and container files.
final class XNode {
    let name: String          // local name, lower-cased (no namespace prefix)
    let qualifiedName: String
    var attributes: [String: String]
    var children: [XNode] = []
    var text = ""
    weak var parent: XNode?

    init(name: String, qualifiedName: String, attributes: [String: String]) {
        self.name = name
        self.qualifiedName = qualifiedName
        self.attributes = attributes
    }

    /// Attribute by local name, ignoring any namespace prefix (so "opf:role" matches "role").
    func attr(_ key: String) -> String? {
        if let v = attributes[key] { return v }
        let k = key.lowercased()
        for (name, value) in attributes {
            let local = name.split(separator: ":").last.map(String.init)?.lowercased() ?? name.lowercased()
            if local == k { return value }
        }
        return nil
    }

    func first(_ name: String) -> XNode? {
        for c in children {
            if c.name == name { return c }
            if let f = c.first(name) { return f }
        }
        return nil
    }

    func all(_ name: String) -> [XNode] {
        var out: [XNode] = []
        for c in children {
            if c.name == name { out.append(c) }
            out.append(contentsOf: c.all(name))
        }
        return out
    }

    func childElements(_ name: String) -> [XNode] { children.filter { $0.name == name } }

    /// All text inside this node, whitespace collapsed.
    var allText: String {
        var s = text
        for c in children { s += " " + c.allText }
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func parse(_ data: Data) -> XNode? {
        let builder = Builder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        _ = parser.parse()
        if builder.root == nil, let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            // Some books have stray HTML entities in their XML. Replace the common ones and retry.
            let fixed = HTMLText.replaceNamedEntitiesForXML(s)
            let b2 = Builder()
            let p2 = XMLParser(data: Data(fixed.utf8))
            p2.delegate = b2
            _ = p2.parse()
            return b2.root
        }
        return builder.root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XNode?
        var stack: [XNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
            let node = XNode(name: local.lowercased(), qualifiedName: elementName, attributes: attributeDict)
            if let top = stack.last {
                node.parent = top
                top.children.append(node)
            } else if root == nil {
                root = node
            }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let s = String(data: CDATABlock, encoding: .utf8) { stack.last?.text += s }
        }
    }
}
