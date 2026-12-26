import Cocoa

/// Small Markdown renderer for the chat bubbles: headings, bullet/numbered lists,
/// quotes, code blocks, **bold**, *italic*, `code`, ~~strike~~, [links](url) and bare URLs.
enum Markdown {
    static func render(_ markdown: String, fontSize: CGFloat = 13, color: NSColor = .labelColor,
                       linkColor: NSColor = .linkColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: fontSize)
        let mono = NSFont.monospacedSystemFont(ofSize: fontSize - 1, weight: .regular)

        var inCode = false
        var codeLines: [String] = []
        var firstBlock = true

        func newline() {
            if !firstBlock { out.append(NSAttributedString(string: "\n")) }
            firstBlock = false
        }

        func paragraphStyle(indent: CGFloat = 0, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = spacingBefore
            p.paragraphSpacing = 3
            if indent > 0 {
                p.headIndent = indent
                p.firstLineHeadIndent = indent - 14
                p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            }
            return p
        }

        func flushCode() {
            guard !codeLines.isEmpty else { return }
            newline()
            out.append(NSAttributedString(string: codeLines.joined(separator: "\n"), attributes: [
                .font: mono, .foregroundColor: color,
                .backgroundColor: color.withAlphaComponent(0.08),
                .paragraphStyle: paragraphStyle(spacingBefore: 4),
            ]))
            codeLines.removeAll()
        }

        for rawLine in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            if line.hasPrefix("```") {
                if inCode { flushCode() }
                inCode.toggle()
                continue
            }
            if inCode {
                codeLines.append(rawLine)
                continue
            }
            if line.isEmpty { continue }

            let leading = rawLine.prefix { $0 == " " }.count
            let level = CGFloat(min(leading / 2, 3))

            if let m = line.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) {
                newline()
                let size = m.1.count <= 2 ? fontSize + 3 : fontSize + 1
                out.append(inline(String(m.2), font: .boldSystemFont(ofSize: size), color: color, linkColor: linkColor,
                                  paragraph: paragraphStyle(spacingBefore: firstBlockSpacing(out))))
            } else if let m = line.firstMatch(of: #/^[-*•+]\s+(.*)$/#) {
                newline()
                let indent = 18 + level * 16
                let item = NSMutableAttributedString(string: "•\t", attributes: [
                    .font: body, .foregroundColor: color.withAlphaComponent(0.7),
                    .paragraphStyle: paragraphStyle(indent: indent),
                ])
                item.append(inline(String(m.1), font: body, color: color, linkColor: linkColor,
                                   paragraph: paragraphStyle(indent: indent)))
                out.append(item)
            } else if let m = line.firstMatch(of: #/^(\d+)[.)]\s+(.*)$/#) {
                newline()
                let indent = 22 + level * 16
                let item = NSMutableAttributedString(string: "\(m.1).\t", attributes: [
                    .font: body, .foregroundColor: color.withAlphaComponent(0.7),
                    .paragraphStyle: paragraphStyle(indent: indent),
                ])
                item.append(inline(String(m.2), font: body, color: color, linkColor: linkColor,
                                   paragraph: paragraphStyle(indent: indent)))
                out.append(item)
            } else if let m = line.firstMatch(of: #/^>\s?(.*)$/#) {
                newline()
                let italic = NSFontManager.shared.convert(body, toHaveTrait: .italicFontMask)
                out.append(inline(String(m.1), font: italic, color: color.withAlphaComponent(0.75), linkColor: linkColor,
                                  paragraph: paragraphStyle(indent: 14)))
            } else {
                newline()
                out.append(inline(line, font: body, color: color, linkColor: linkColor,
                                  paragraph: paragraphStyle(spacingBefore: 2)))
            }
        }
        if inCode { flushCode() }
        return out
    }

    private static func firstBlockSpacing(_ out: NSAttributedString) -> CGFloat {
        out.length > 0 ? 6 : 0
    }

    /// Inline Markdown (bold, italic, code, strike, links) plus bare URLs.
    static func inline(_ text: String, font: NSFont, color: NSColor, linkColor: NSColor,
                       paragraph: NSParagraphStyle) -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        guard let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                             failurePolicy: .returnPartiallyParsedIfPossible)
        ) else {
            return linkify(NSMutableAttributedString(string: text, attributes: base), linkColor: linkColor)
        }

        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attrs = base
            var f = font
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) {
                    f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask)
                }
                if intent.contains(.emphasized) {
                    f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
                }
                if intent.contains(.code) {
                    f = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                    attrs[.backgroundColor] = color.withAlphaComponent(0.1)
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            attrs[.font] = f
            if let url = run.link {
                attrs[.link] = url
                attrs[.foregroundColor] = linkColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        return linkify(out, linkColor: linkColor)
    }

    /// Makes plain URLs clickable.
    private static func linkify(_ s: NSMutableAttributedString, linkColor: NSColor) -> NSAttributedString {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return s }
        let text = s.string
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url,
                  s.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            s.addAttributes([.link: url, .foregroundColor: linkColor,
                             .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
        }
        return s
    }
}
