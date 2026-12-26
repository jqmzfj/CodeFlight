import SwiftUI
import AppKit

@MainActor
enum RunLogHighlighter {
    private static func dynamic(_ name: String, light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: NSColor.Name("CodeFlight.log." + name)) { appearance in
            let v = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: v.0, green: v.1, blue: v.2, alpha: 1)
        }
    }

    private static let infoColor = dynamic("info", light: (0.06, 0.38, 0.78), dark: (0.35, 0.68, 1.00))
    private static let cyanColor = dynamic("cyan", light: (0.00, 0.48, 0.62), dark: (0.34, 0.80, 0.88))
    private static let warnColor = dynamic("warn", light: (0.68, 0.42, 0.00), dark: (0.95, 0.72, 0.20))
    private static let errorColor = dynamic("error", light: (0.78, 0.14, 0.16), dark: (0.96, 0.38, 0.38))
    private static let successColor = dynamic("success", light: (0.08, 0.50, 0.24), dark: (0.32, 0.84, 0.52))
    private static let dimColor = NSColor.secondaryLabelColor
    private static let regularFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s\)\]\}\"'<>]+"#)

    static func highlight(_ text: String) -> NSAttributedString {
        guard !text.isEmpty else { return NSAttributedString() }
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: regularFont,
                .foregroundColor: NSColor.textColor
            ]
        )
        let nsString = text as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)

        nsString.enumerateSubstrings(in: fullRange, options: .byLines) { lineOpt, range, _, _ in
            guard let line = lineOpt else { return }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()

            // 1. npm / pnpm / yarn script echo lines (`> pkg@1.0.0 dev`, `> vite`)
            if trimmed.hasPrefix("> ") {
                attributed.addAttribute(.foregroundColor, value: dimColor, range: range)
                return
            }

            // 2. Spring Boot ASCII Banner
            if line.contains(":: Spring Boot ::") || line.contains("/\\\\ / ___'_ __ _ _(_)_ __") || line.contains("( ( )\\___ | '_ | '_|") || line.contains("=========|_|==============") {
                attributed.addAttribute(.foregroundColor, value: successColor, range: range)
                attributed.addAttribute(.font, value: boldFont, range: range)
                return
            }

            // 3. Vite / Next / Webpack / Build Success banners
            if line.contains("BUILD SUCCESS") || (line.contains("SUCCESS") && line.contains("[INFO]"))
                || lower.contains("compiled successfully") || lower.contains("ready in ")
                || trimmed.hasPrefix("VITE ") || trimmed.hasPrefix("PASS ") {
                if let viteRange = line.range(of: "VITE ") {
                    let nsVite = NSRange(viteRange, in: line)
                    let versionEnd = line.range(of: "ready in")?.lowerBound ?? line.endIndex
                    let bannerLen = line.distance(from: viteRange.lowerBound, to: versionEnd)
                    let bannerNS = NSRange(location: range.location + nsVite.location, length: min(bannerLen, range.length - nsVite.location))
                    attributed.addAttribute(.foregroundColor, value: successColor, range: bannerNS)
                    attributed.addAttribute(.font, value: boldFont, range: bannerNS)
                    if let readyRange = line.range(of: "ready in") {
                        let nsReady = NSRange(readyRange, in: line)
                        let tail = NSRange(location: range.location + nsReady.location, length: range.length - nsReady.location)
                        attributed.addAttribute(.foregroundColor, value: dimColor, range: tail)
                    }
                } else {
                    attributed.addAttribute(.foregroundColor, value: successColor, range: range)
                    attributed.addAttribute(.font, value: boldFont, range: range)
                }
            }

            // 4. Dev server arrow rows (`➜  Local: http://...`, `➜  Network: http://...`)
            if trimmed.hasPrefix("➜") || trimmed.hasPrefix("->") {
                if let arrowRange = line.range(of: "➜") ?? line.range(of: "->") {
                    let nsArrow = NSRange(arrowRange, in: line)
                    attributed.addAttribute(.foregroundColor, value: successColor, range: NSRange(location: range.location + nsArrow.location, length: nsArrow.length))
                }
                for label in ["Local:", "Network:", "press "] {
                    if let lr = line.range(of: label) {
                        let nsLabel = NSRange(lr, in: line)
                        attributed.addAttribute(.font, value: boldFont, range: NSRange(location: range.location + nsLabel.location, length: nsLabel.length))
                    }
                }
            }

            // 5. Build Failure & Errors
            if line.contains("BUILD FAILURE") || (line.contains("FAILURE") && line.contains("[INFO]"))
                || trimmed.hasPrefix("[ERROR]") || trimmed.hasPrefix("ERROR") || trimmed.hasPrefix("FAIL ")
                || line.contains(" ERROR ") || line.contains(" FATAL ") || line.contains(" ERR!")
                || lower.hasPrefix("error:") || lower.contains("not exists") || lower.contains("not found")
                || lower.contains("syntaxerror") || lower.contains("typeerror") || lower.contains("referenceerror") {
                attributed.addAttribute(.foregroundColor, value: errorColor, range: range)
                if line.contains("BUILD FAILURE") || trimmed.hasPrefix("FAIL ") {
                    attributed.addAttribute(.font, value: boldFont, range: range)
                }
            } else if trimmed.hasPrefix("[WARNING]") || trimmed.hasPrefix("WARNING") || line.contains(" WARN ")
                || lower.hasPrefix("warn:") || lower.hasPrefix("warning:") || lower.contains("deprecated") {
                // 6. Warning lines
                attributed.addAttribute(.foregroundColor, value: warnColor, range: range)
            } else if trimmed.hasPrefix("[INFO]") {
                // 7. Info tag highlight
                if let tagRange = line.range(of: "[INFO]") {
                    let nsTagRange = NSRange(tagRange, in: line)
                    attributed.addAttribute(.foregroundColor, value: infoColor, range: NSRange(location: range.location + nsTagRange.location, length: nsTagRange.length))
                    attributed.addAttribute(.font, value: boldFont, range: NSRange(location: range.location + nsTagRange.location, length: nsTagRange.length))
                }
            } else if line.contains(" INFO ") {
                if let tagRange = line.range(of: " INFO ") {
                    let nsTagRange = NSRange(tagRange, in: line)
                    attributed.addAttribute(.foregroundColor, value: infoColor, range: NSRange(location: range.location + nsTagRange.location, length: nsTagRange.length))
                    attributed.addAttribute(.font, value: boldFont, range: NSRange(location: range.location + nsTagRange.location, length: nsTagRange.length))
                }
            }

            // 8. Stack trace Exception or Caused by
            if line.contains("Exception") || line.contains("Caused by:") {
                attributed.addAttribute(.foregroundColor, value: errorColor, range: range)
            } else if trimmed.hasPrefix("at ") && line.contains("(") && line.contains(")") {
                attributed.addAttribute(.foregroundColor, value: dimColor, range: range)
            }

            // 9. Clickable cyan/blue URLs (e.g. http://localhost:8001/admin/)
            if let regex = urlRegex {
                let matches = regex.matches(in: text, range: range)
                for match in matches {
                    let urlStr = nsString.substring(with: match.range)
                    attributed.addAttribute(.foregroundColor, value: cyanColor, range: match.range)
                    if let url = URL(string: urlStr) {
                        attributed.addAttribute(.link, value: url, range: match.range)
                    }
                }
            }
        }

        return attributed
    }
}

/// A bounded log uses AppKit's text layout and selection rather than rebuilding
/// SwiftUI text geometry for every arriving chunk.
struct RunLogView: NSViewRepresentable {
    let output: String
    let followsOutput: Bool
    let sessionID: UUID
    var accessibilityLabel = "运行日志 / Run log"
    @Environment(\.colorScheme) private var colorScheme

    final class Coordinator {
        var sessionID: UUID?
        var followed = true
        var colorScheme: ColorScheme?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = WorkbenchChrome.editorColor
        let view = NSTextView(frame: scroll.contentView.bounds)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = NSSize(width: 0, height: 0)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 10, height: 8)
        view.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = WorkbenchChrome.editorColor
        view.linkTextAttributes = [
            .foregroundColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(srgbRed: 0.34, green: 0.80, blue: 0.88, alpha: 1)
                    : NSColor(srgbRed: 0.00, green: 0.48, blue: 0.62, alpha: 1)
            },
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        view.setAccessibilityLabel(accessibilityLabel)
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        scroll.backgroundColor = WorkbenchChrome.editorColor
        view.backgroundColor = WorkbenchChrome.editorColor
        let changedSession = context.coordinator.sessionID != sessionID
        let changedScheme = context.coordinator.colorScheme != colorScheme
        let changedText = view.string != output
        let shouldFollow = followsOutput && (changedText || changedSession || !context.coordinator.followed)
        let selection = view.selectedRange()
        let origin = scroll.contentView.bounds.origin
        if changedText || changedScheme {
            let attr = RunLogHighlighter.highlight(output)
            view.textStorage?.setAttributedString(attr)
            let count = attr.length
            if !changedSession {
                view.setSelectedRange(NSRange(location: min(selection.location, count), length: min(selection.length, max(0, count - selection.location))))
            }
        }
        if shouldFollow && (selection.length == 0 || changedSession) {
            view.scrollToEndOfDocument(nil)
        } else if changedText && !changedSession {
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        context.coordinator.sessionID = sessionID
        context.coordinator.followed = followsOutput
        context.coordinator.colorScheme = colorScheme
    }
}
