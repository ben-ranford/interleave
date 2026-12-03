import SwiftUI

struct FileDiff: View {
    let text: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { entry in
                    let line = entry.element
                    Text(line.isEmpty ? " " : line)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(tint(line))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                }
            }
            .padding(4)
        }
        .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: 6))
        .accessibilityLabel("Unified diff")
    }

    private func tint(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color(nsColor: .systemGreen) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color(nsColor: .systemRed) }
        if line.hasPrefix("@@") { return .secondary }
        return .primary
    }
}

struct PassiveDocument: View {
    let blocks: [FilePreviewBlock]

    init(text: String, isHTML: Bool) {
        blocks = isHTML ? FilePreviewBlock.html(text) : FilePreviewBlock.markdown(text)
    }

    var body: some View {
        ScrollView {
            if blocks.isEmpty {
                ContentUnavailableView("No text available to preview", systemImage: "doc.text")
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { entry in
                        let block = entry.element
                        Text(block.text)
                            .font(block.font)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, block.kind == .code ? 4 : 0)
                            .padding(.horizontal, block.kind == .code ? 8 : 0)
                            .background {
                                if block.kind == .code {
                                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                                }
                            }
                    }
                }
                .padding(10)
            }
        }
    }
}

struct FilePreviewBlock: Equatable {
    enum Kind: Equatable { case heading, paragraph, code }
    let kind: Kind
    let text: String

    var font: Font {
        switch kind {
        case .heading: .title3.weight(.semibold)
        case .paragraph: .body
        case .code: .system(.callout, design: .monospaced)
        }
    }

    static func markdown(_ source: String) -> [Self] {
        var blocks: [Self] = []
        var lines: [String] = []
        var inCode = false
        func flush() {
            if !lines.isEmpty {
                blocks.append(Self(kind: inCode ? .code : .paragraph, text: lines.joined(separator: "\n")))
                lines.removeAll(keepingCapacity: true)
            }
        }
        for line in source.components(separatedBy: "\n") {
            if line.hasPrefix("\u{0060}\u{0060}\u{0060}") {
                flush()
                inCode.toggle()
            } else if inCode {
                lines.append(line)
            } else if let header = markdownHeading(line) {
                flush()
                blocks.append(Self(kind: .heading, text: header))
            } else if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                flush()
            } else {
                lines.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func markdownHeading(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return String(line.dropFirst(hashes + 1))
    }

    private static let htmlTokens = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?(?:-->|$)|<(?:[^>"']|"[^"]*"|'[^']*')*>|[^<]+|<"#
    )
    private static let htmlName = try! NSRegularExpression(pattern: #"^<\s*(/?)\s*([A-Za-z0-9]+)(?=[\s/>])"#)
    private static let htmlEntities = try! NSRegularExpression(pattern: #"&(#(?:x[0-9a-fA-F]+|[0-9]+)|amp|lt|gt|quot|apos|nbsp);"#)
    private static let blockTags: Set<String> = ["p", "div", "li", "blockquote", "hr", "ul", "ol", "br", "pre"]
    private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    private static let suppressedTags: Set<String> = [
        "script", "style", "head", "template", "svg", "math", "iframe", "object", "noscript"
    ]

    // Build native text blocks. No browser or HTML document is created.
    static func html(_ source: String) -> [Self] {
        let source = source as NSString
        var blocks: [Self] = []
        var kind: Kind = .paragraph
        var text = ""
        var suppressedTag: String?
        func flush() {
            let value = kind == .code ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { blocks.append(Self(kind: kind, text: value)) }
            text = ""
        }
        htmlTokens.enumerateMatches(in: source as String, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            guard let match else { return }
            let token = source.substring(with: match.range)
            if !token.hasPrefix("<") || token == "<" {
                if suppressedTag == nil { text += decodedEntities(token) }
                return
            }
            let raw = token as NSString
            guard let tag = htmlName.firstMatch(in: token, range: NSRange(location: 0, length: raw.length)) else { return }
            let closing = raw.substring(with: tag.range(at: 1)) == "/"
            let name = raw.substring(with: tag.range(at: 2)).lowercased()
            if let suppressed = suppressedTag {
                if closing && suppressed == name { suppressedTag = nil }
                return
            }
            if suppressedTags.contains(name), !closing {
                suppressedTag = name
            } else if headingTags.contains(name) || blockTags.contains(name) {
                flush()
                if closing { kind = .paragraph }
                else if headingTags.contains(name) { kind = .heading }
                else if name == "pre" { kind = .code }
                else if name == "li" { text = "• " }
            }
        }
        flush()
        return blocks
    }

    private static func decodedEntities(_ value: String) -> String {
        let plain = NSMutableString(string: value)
        let matches = htmlEntities.matches(in: value, range: NSRange(location: 0, length: plain.length))
        for match in matches.reversed() {
            let code = plain.substring(with: match.range(at: 1))
            let decoded: String?
            if code.hasPrefix("#x"), let integer = UInt32(code.dropFirst(2), radix: 16) {
                decoded = UnicodeScalar(integer).map(String.init)
            } else if code.hasPrefix("#"), let integer = UInt32(code.dropFirst()) {
                decoded = UnicodeScalar(integer).map(String.init)
            } else {
                decoded = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "][code]
            }
            if let decoded { plain.replaceCharacters(in: match.range, with: decoded) }
        }
        return plain as String
    }
}
