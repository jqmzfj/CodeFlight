import AppKit
import Foundation

/// Immutable UTF-16 token intervals, prepared off the UI thread. Visible-line
/// queries use binary search; scrolling never rescans the preceding document.
struct CodeSyntaxIndex: Sendable {
    enum Kind: Sendable { case string, comment }
    struct Token: Sendable {
        let range: NSRange
        let kind: Kind
    }
    struct Section: Sendable {
        let range: NSRange
        let language: String
    }

    let language: String
    let tokens: [Token]
    let sections: [Section]
    var storageCost: Int { tokens.count * MemoryLayout<Token>.stride + sections.count * MemoryLayout<Section>.stride }

    init(language: String, tokens: [Token], sections: [Section] = []) {
        self.language = language
        self.tokens = tokens
        self.sections = sections
    }

    func sectionLanguage(at location: Int) -> String? {
        for section in sections {
            if location >= section.range.location && location < NSMaxRange(section.range) {
                return section.language
            }
        }
        return nil
    }

    func tokens(in range: NSRange) -> [Token] {
        var lower = 0, upper = tokens.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(tokens[middle].range) <= range.location { lower = middle + 1 }
            else { upper = middle }
        }
        var result: [Token] = []
        while lower < tokens.count, tokens[lower].range.location < NSMaxRange(range) {
            let token = tokens[lower]
            let overlap = NSIntersectionRange(token.range, range)
            if overlap.length > 0 {
                result.append(Token(range: NSRange(location: overlap.location - range.location, length: overlap.length), kind: token.kind))
            }
            lower += 1
        }
        return result
    }

    static func prepare(_ text: String, language: String) -> CodeSyntaxIndex {
        let lang = language.lowercased()

        // Vue / Svelte single-file components: split <template>, <script>, <style> blocks
        // so each section uses its own exact grammar without bleeding across tags.
        if lang == "vue" || lang == "svelte" {
            let sections = parseSFCSections(in: text)
            return CodeSyntaxIndex(language: lang, tokens: [], sections: sections)
        }

        let c: Set<String> = ["swift", "js", "mjs", "cjs", "ts", "tsx", "jsx", "java", "go", "rs", "php", "c", "h", "cpp", "hpp", "cs", "json", "jsonc", "sql", "kt", "kts", "scala", "dart", "css", "scss", "less", "groovy", "gradle"]
        let xml: Set<String> = ["xml", "html", "xhtml", "svg", "plist"]
        let hash: Set<String> = ["py", "sh", "bash", "zsh", "yaml", "yml", "toml", "rb", "r", "env", "conf", "ini", "properties", "dockerfile", "makefile", "gitignore"]
        guard c.contains(lang) || xml.contains(lang) || hash.contains(lang), !Task.isCancelled else {
            return CodeSyntaxIndex(language: lang, tokens: [])
        }
        let units = Array(text.utf16)
        let count = units.count
        var tokens: [Token] = []
        var i = 0
        var nextCancellationCheck = 0
        func matches(_ delimiter: [UInt16], at position: Int) -> Bool {
            guard position + delimiter.count <= count else { return false }
            for offset in delimiter.indices where units[position + offset] != delimiter[offset] { return false }
            return true
        }
        let slashComments = c.contains(lang) && lang != "sql" && lang != "json"
        let blockComments = slashComments || lang == "sql"
        let nested = ["swift", "rs", "kt", "kts", "scala"].contains(lang)
        while i < count {
            if i >= nextCancellationCheck {
                nextCancellationCheck = i + 4096
                if Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
            }
            let start = i
            let ch = units[i]
            if xml.contains(lang), matches([60, 33, 45, 45], at: i) {
                i += 4
                while i < count, !matches([45, 45, 62], at: i) {
                    if i >= nextCancellationCheck {
                        nextCancellationCheck = i + 4096
                        if Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
                    }
                    i += 1
                }
                if i < count { i += 3 }
                tokens.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
                continue
            }
            if (slashComments && matches([47, 47], at: i)) || (lang == "sql" && matches([45, 45], at: i)) || ((hash.contains(lang) || lang == "php") && ch == 35) {
                // Keep PHP 8 `#[Attribute]` out of line-comment tokens
                if lang == "php" && ch == 35 && i + 1 < count && units[i + 1] == 91 {
                    i += 1
                    continue
                }
                while i < count, units[i] != 10 {
                    if i >= nextCancellationCheck {
                        nextCancellationCheck = i + 4096
                        if Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
                    }
                    i += 1
                }
                tokens.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
                continue
            }
            if blockComments && matches([47, 42], at: i) {
                i += 2
                var depth = 1
                while i < count, depth > 0 {
                    if i >= nextCancellationCheck {
                        nextCancellationCheck = i + 4096
                        if Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
                    }
                    if nested && matches([47, 42], at: i) { depth += 1; i += 2 }
                    else if matches([42, 47], at: i) { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                tokens.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
                continue
            }
            var hashes = 0
            if lang == "swift" {
                while i + hashes < count, units[i + hashes] == 35 {
                    hashes += 1
                    if hashes & 4095 == 0, Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
                }
            }
            let quotePosition = i + hashes
            let quote = quotePosition < count ? units[quotePosition] : 0
            if hashes > 0, quote != 34 { i += hashes; continue }
            let backtick = quote == 96 && ["go", "js", "mjs", "cjs", "ts", "tsx", "jsx", "php"].contains(lang)
            let single = quote == 39 && lang != "swift" && lang != "json" && lang != "jsonc"
            if quote == 34 || single || backtick {
                let triple = ["py", "swift", "toml", "java", "kt", "kts", "scala"].contains(lang) && matches([quote, quote, quote], at: quotePosition)
                let delimiter = Array(repeating: quote, count: triple ? 3 : 1) + Array(repeating: UInt16(35), count: hashes)
                let multiline = triple || backtick || ["sql", "php", "sh", "bash", "zsh", "rb"].contains(lang)
                let escape = [UInt16(92)] + Array(repeating: UInt16(35), count: hashes)
                i = quotePosition + (triple ? 3 : 1)
                while i < count {
                    if i >= nextCancellationCheck {
                        nextCancellationCheck = i + 4096
                        if Task.isCancelled { return CodeSyntaxIndex(language: lang, tokens: []) }
                    }
                    if matches(delimiter, at: i) {
                        if lang == "sql", i + 1 < count, units[i + 1] == quote { i += 2; continue }
                        i += delimiter.count; break
                    }
                    if !multiline && units[i] == 10 { break }
                    if !(lang == "go" && backtick), lang != "sql", matches(escape, at: i) {
                        i = min(count, i + escape.count + 1)
                    } else { i += 1 }
                }
                tokens.append(Token(range: NSRange(location: start, length: i - start), kind: .string))
                continue
            }
            i += 1
        }
        return CodeSyntaxIndex(language: lang, tokens: tokens)
    }

    /// Lightweight single-pass scanner for Vue / Svelte `<template>`, `<script>`, and `<style>` blocks.
    private static func parseSFCSections(in text: String) -> [Section] {
        let ns = text as NSString
        let totalLen = ns.length
        var sections: [Section] = []
        var activeBlock: (tag: String, lang: String, start: Int)?
        var cursor = 0

        while cursor < totalLen {
            let lineRange = ns.lineRange(for: NSRange(location: cursor, length: 0))
            let trimmed = ns.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if let block = activeBlock {
                if trimmed.hasPrefix("</\(block.tag)") {
                    if lineRange.location > block.start {
                        sections.append(Section(
                            range: NSRange(location: block.start, length: lineRange.location - block.start),
                            language: block.lang
                        ))
                    }
                    activeBlock = nil
                }
            } else {
                if trimmed.hasPrefix("<script") && !trimmed.contains("</script>") {
                    activeBlock = ("script", "ts", NSMaxRange(lineRange))
                } else if trimmed.hasPrefix("<style") && !trimmed.contains("</style>") {
                    activeBlock = ("style", "css", NSMaxRange(lineRange))
                } else if trimmed.hasPrefix("<template") && !trimmed.contains("</template>") {
                    activeBlock = ("template", "html", NSMaxRange(lineRange))
                }
            }
            cursor = NSMaxRange(lineRange)
        }

        if let block = activeBlock, totalLen > block.start {
            sections.append(Section(range: NSRange(location: block.start, length: totalLen - block.start), language: block.lang))
        }
        return sections
    }
}

/// JetBrains IDEA family semantic syntax highlighter (IntelliJ Light & JetBrains New Dark).
/// Tuned specifically for React/JSX/TSX/Node, Vue SFC, Go, PHP, Java, and common config/data files.
@MainActor
enum SyntaxHighlighter {
    // React / JSX / TSX / JS / TS / Node
    private static let jsStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|/\*.*?\*/)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|(?<annotation>@[A-Za-z_][A-Za-z0-9_]*)|(?<tag></?[A-Za-z][A-Za-z0-9_.:-]*|/?>)|(?<keyword>\b(?:import|export|from|default|as|const|let|var|function|return|if|else|for|while|do|switch|case|break|continue|try|catch|finally|throw|new|delete|typeof|instanceof|in|of|void|async|await|yield|class|extends|implements|interface|type|enum|namespace|declare|abstract|public|private|protected|readonly|static|override|get|set|super|this|true|false|null|undefined|keyof|infer|satisfies)\b)|(?<function>\b[A-Za-z_$][A-Za-z0-9_$]*(?=\s*\())|(?<property>\b[A-Za-z_$][A-Za-z0-9_$-]*(?=\s*:(?!:)))|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.[\d_]+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // Java / Kotlin / Scala / Groovy
    private static let javaStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|/\*.*?\*/)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<annotation>@[A-Za-z_][A-Za-z0-9_.]*)|(?<keyword>\b(?:package|import|public|private|protected|class|interface|enum|record|extends|implements|abstract|final|static|synchronized|volatile|transient|native|strictfp|sealed|non-sealed|permits|void|boolean|byte|short|int|long|float|double|char|var|val|fun|if|else|for|while|do|switch|case|default|break|continue|return|try|catch|finally|throw|throws|new|instanceof|this|super|true|false|null|assert)\b)|(?<function>\b[A-Za-z_][A-Za-z0-9_]*(?=\s*\())|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.[\d_]+)?[LlFfDd]?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // PHP
    private static let phpStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|#(?![\[]).*$|/\*.*?\*/)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<annotation>#\[[^\]]+\])|(?<tag><\?(?:php|=)?|\?>)|(?<property>\$[A-Za-z_][A-Za-z0-9_]*)|(?<keyword>\b(?:namespace|use|as|class|interface|trait|enum|extends|implements|abstract|final|readonly|public|private|protected|static|function|fn|const|var|return|echo|print|if|else|elseif|endif|for|foreach|endfor|endforeach|while|endwhile|do|switch|case|default|endswitch|match|break|continue|try|catch|finally|throw|new|clone|instanceof|array|callable|iterable|mixed|void|int|float|string|bool|object|self|parent|true|false|null|require|require_once|include|include_once|yield|global|isset|empty|unset|list)\b)|(?<function>\b[A-Za-z_][A-Za-z0-9_]*(?=\s*\())|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.[\d_]+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // Go (GoLang)
    private static let goStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|/\*.*?\*/)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`[^`]*`)|(?<keyword>\b(?:package|import|func|type|struct|interface|map|chan|go|defer|select|range|return|if|else|for|switch|case|default|fallthrough|goto|break|continue|var|const|true|false|nil|iota|error|bool|byte|rune|string|int|int8|int16|int32|int64|uint|uint8|uint16|uint32|uint64|uintptr|float32|float64|complex64|complex128|any|comparable|make|new|len|cap|append|copy|delete|close|panic|recover)\b)|(?<function>\b[A-Za-z_][A-Za-z0-9_]*(?=\s*\())|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.[\d_]+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // Swift / C / C++ / Rust / C# / Dart
    private static let cStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|/\*.*?\*/)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<annotation>@[A-Za-z_][A-Za-z0-9_]*)|(?<keyword>\b(?:import|as|actor|some|any|associatedtype|mutating|nonmutating|nonisolated|weak|unowned|lazy|where|init|deinit|subscript|get|set|willSet|didSet|is|rethrows|convenience|required|struct|class|enum|protocol|extension|func|return|if|else|for|while|in|switch|case|default|guard|let|var|async|await|try|catch|throw|throws|public|private|fileprivate|internal|open|static|final|override|void|int|bool|break|continue|defer|do|true|false|nil|self|Self|super|pub|fn|impl|trait|mod|use|match|mut|ref|unsafe|extern|const|using|namespace|virtual|template|typename|nullptr|auto)\b)|(?<function>\b[A-Za-z_][A-Za-z0-9_]*(?=\s*\())|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.[\d_]+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // SQL (case-insensitive)
    private static let sqlStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<string>'(?:''|[^'])*')|(?<comment>--.*$|/\*.*?\*/)|(?<keyword>\b(?:SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|ALTER|DROP|TABLE|VIEW|INDEX|JOIN|INNER|LEFT|RIGHT|OUTER|FULL|CROSS|ON|AS|AND|OR|NOT|IN|IS|NULL|LIKE|BETWEEN|EXISTS|GROUP|BY|ORDER|ASC|DESC|HAVING|LIMIT|OFFSET|UNION|ALL|DISTINCT|CASE|WHEN|THEN|ELSE|END|PRIMARY|KEY|FOREIGN|REFERENCES|DEFAULT|COMMENT|ENGINE|CHARSET|IF|WITH|RECURSIVE|OVER|PARTITION)\b)|(?<function>\b(?:COUNT|SUM|AVG|MIN|MAX|COALESCE|CAST|CONCAT|SUBSTR|NOW|IFNULL|ROW_NUMBER|RANK)\b)|(?<number>\b\d+(?:\.\d+)?\b)"#, options: [.caseInsensitive])

    // JSON / JSONC
    private static let jsonStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>//.*$|/\*.*?\*/)|(?<property>"(?:\\.|[^"\\])*"(?=\s*:))|(?<string>"(?:\\.|[^"\\])*")|(?<keyword>\b(?:true|false|null)\b)|(?<number>-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b)"#)

    // CSS / SCSS / Less
    private static let cssStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>/\*.*?\*/|//.*$)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<keyword>@[A-Za-z-]+|!important)|(?<property>\b[a-zA-Z-]+(?=\s*:))|(?<number>#[0-9A-Fa-f]{3,8}\b|-?\b\d+(?:\.\d+)?(?:px|rem|em|vh|vw|%|s|ms|deg|fr)?\b)"#)

    // Python / Shell / Ruby / Dockerfile / Makefile
    private static let hashStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>[#].*$)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|(?<annotation>@[A-Za-z_][A-Za-z0-9_.]*)|(?<keyword>\b(?:import|from|as|class|def|return|if|else|elif|for|while|in|with|pass|raise|except|finally|try|async|await|lambda|yield|global|nonlocal|and|or|not|is|then|fi|do|done|export|function|case|esac|FROM|RUN|CMD|COPY|ADD|ENV|ARG|WORKDIR|EXPOSE|ENTRYPOINT|VOLUME|USER|LABEL|true|false|null|nil|None|True|False|self)\b)|(?<function>\b[A-Za-z_][A-Za-z0-9_]*(?=\s*\())|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f]+|\d+(?:\.\d+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // YAML / TOML / .env / .properties / INI / conf
    private static let configStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>[#].*$)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<property>^[ \t]*[A-Za-z0-9_.-]+(?=\s*[:=]))|(?<keyword>\b(?:true|false|null|yes|no|on|off)\b)|(?<number>(?<![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$])(?:0x[0-9A-Fa-f]+|\d+(?:\.\d+)?)(?![\p{L}\p{M}\p{N}\p{Pc}\p{So}\p{Sk}$]))"#)

    // HTML / XML / SVG / Vue <template>
    private static let xmlStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment><!--[\s\S]*?-->)|(?<string>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<tag></?[A-Za-z_:][A-Za-z0-9_.:-]*|/?>)|(?<property>(?:[:@#v][A-Za-z0-9_.:-]*|\b[A-Za-z_:][A-Za-z0-9_.:-]*)(?=\s*=))|(?<keyword>\b(?:true|false|null)\b)|(?<number>\b\d+(?:\.\d+)?\b)"#)

    // Markdown source
    private static let markdownStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?<comment>^```.*$|^>.*$)|(?<string>`[^`]+`)|(?<keyword>\*\*[^*]+\*\*|__[^_]+__)|(?<function>\[[^\]]+\]\([^)]+\))"#)

    private static let jsLanguages: Set<String> = ["js", "mjs", "cjs", "ts", "tsx", "jsx"]
    private static let javaLanguages: Set<String> = ["java", "kt", "kts", "scala", "groovy", "gradle"]
    private static let phpLanguages: Set<String> = ["php"]
    private static let goLanguages: Set<String> = ["go"]
    private static let cLanguages: Set<String> = ["swift", "rs", "c", "h", "cpp", "hpp", "cs", "dart"]
    private static let jsonLanguages: Set<String> = ["json", "jsonc"]
    private static let cssLanguages: Set<String> = ["css", "scss", "less"]
    private static let sqlLanguages: Set<String> = ["sql"]
    private static let hashLanguages: Set<String> = ["py", "sh", "bash", "zsh", "rb", "r", "dockerfile", "makefile", "gitignore"]
    private static let configLanguages: Set<String> = ["yaml", "yml", "toml", "env", "conf", "ini", "properties"]
    private static let xmlLanguages: Set<String> = ["xml", "html", "xhtml", "svg", "plist", "vue", "svelte"]
    private static let markdownLanguages: Set<String> = ["md", "markdown", "mdown", "mkd"]

    private static let declarationStyle: NSRegularExpression? = try? NSRegularExpression(pattern: #"\b(?:class|struct|enum|protocol|interface|typealias|record|trait)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#)

    static func attributed(_ text: String, language: String, search: String = "", protectedTokens: [CodeSyntaxIndex.Token]? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])
        guard text.utf8.count <= 8192 else { return result }
        let range = NSRange(location: 0, length: (text as NSString).length)
        let lang = language.lowercased()

        if markdownLanguages.contains(lang) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                result.addAttribute(.foregroundColor, value: SyntaxPalette.keyword, range: range)
            } else {
                markdownStyle?.enumerateMatches(in: text, range: range) { match, _, _ in
                    guard let match else { return }
                    let colors: [(String, NSColor)] = [
                        ("comment", SyntaxPalette.comment),
                        ("string", SyntaxPalette.string),
                        ("keyword", SyntaxPalette.keyword),
                        ("function", SyntaxPalette.function)
                    ]
                    for (name, color) in colors {
                        let token = match.range(withName: name)
                        if token.location != NSNotFound { result.addAttribute(.foregroundColor, value: color, range: token); break }
                    }
                }
            }
            applySearchHighlight(to: result, text: text, range: range, search: search)
            return result
        }

        let lexer: NSRegularExpression?
        if jsLanguages.contains(lang) { lexer = jsStyle }
        else if javaLanguages.contains(lang) { lexer = javaStyle }
        else if phpLanguages.contains(lang) { lexer = phpStyle }
        else if goLanguages.contains(lang) { lexer = goStyle }
        else if cLanguages.contains(lang) { lexer = cStyle }
        else if xmlLanguages.contains(lang) { lexer = xmlStyle }
        else if jsonLanguages.contains(lang) { lexer = jsonStyle }
        else if cssLanguages.contains(lang) { lexer = cssStyle }
        else if sqlLanguages.contains(lang) { lexer = sqlStyle }
        else if configLanguages.contains(lang) { lexer = configStyle }
        else if hashLanguages.contains(lang) { lexer = hashStyle }
        else { lexer = nil }

        let skipProtected = jsonLanguages.contains(lang) || cssLanguages.contains(lang) || xmlLanguages.contains(lang)
        let protected = skipProtected ? [] : (protectedTokens ?? CodeSyntaxIndex.prepare(text, language: lang).tokens)
        var gaps: [NSRange] = []
        var cursor = 0
        for token in protected {
            if token.range.location > cursor { gaps.append(NSRange(location: cursor, length: token.range.location - cursor)) }
            cursor = NSMaxRange(token.range)
        }
        if cursor < range.length { gaps.append(NSRange(location: cursor, length: range.length - cursor)) }

        for gap in gaps {
            lexer?.enumerateMatches(in: text, range: gap) { match, _, _ in
                guard let match else { return }
                let colors: [(String, NSColor)] = [
                    ("comment", SyntaxPalette.comment),
                    ("string", SyntaxPalette.string),
                    ("annotation", SyntaxPalette.annotation),
                    ("tag", SyntaxPalette.tag),
                    ("keyword", SyntaxPalette.keyword),
                    ("function", SyntaxPalette.function),
                    ("property", SyntaxPalette.property),
                    ("number", SyntaxPalette.number)
                ]
                for (name, color) in colors {
                    let token = match.range(withName: name)
                    if token.location != NSNotFound { result.addAttribute(.foregroundColor, value: color, range: token); break }
                }
            }
            if jsLanguages.contains(lang) || javaLanguages.contains(lang) || phpLanguages.contains(lang) || goLanguages.contains(lang) || cLanguages.contains(lang) {
                declarationStyle?.enumerateMatches(in: text, range: gap) { match, _, _ in
                    guard let match else { return }
                    let name = match.range(at: 1)
                    guard name.location != NSNotFound else { return }
                    result.addAttribute(.foregroundColor, value: SyntaxPalette.type, range: name)
                }
            }
        }
        for token in protected {
            result.addAttribute(.foregroundColor, value: token.kind == .comment ? SyntaxPalette.comment : SyntaxPalette.string, range: token.range)
        }
        applySearchHighlight(to: result, text: text, range: range, search: search)
        return result
    }

    private static func applySearchHighlight(to result: NSMutableAttributedString, text: String, range: NSRange, search: String) {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var remaining = range
            let source = text as NSString
            while remaining.length > 0 {
                let found = source.range(of: search, options: [.caseInsensitive], range: remaining)
                guard found.location != NSNotFound, found.length > 0 else { break }
                result.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.28), range: found)
                let end = NSMaxRange(found); remaining = NSRange(location: end, length: source.length - end)
            }
        }
    }
}

/// Official JetBrains IDEA family 8-slot semantic palette:
/// - Light: IntelliJ Light (#0033B3 navy keywords, #067D17 green strings, #871094 purple properties, #00627A teal functions, #9E880D gold annotations)
/// - Dark:  JetBrains New UI Dark (#CF8E6D orange keywords, #6AAB73 sage strings, #C77DBB lavender properties, #56A8F5 sky functions, #B3AE60 warm gold annotations)
@MainActor
enum SyntaxPalette {
    static let keyword    = color("keyword",    light: (0.000, 0.200, 0.702), dark: (0.812, 0.557, 0.427))
    static let string     = color("string",     light: (0.024, 0.490, 0.090), dark: (0.420, 0.671, 0.451))
    static let number     = color("number",     light: (0.090, 0.314, 0.922), dark: (0.165, 0.675, 0.722))
    static let comment    = color("comment",    light: (0.549, 0.549, 0.549), dark: (0.478, 0.494, 0.522))
    static let function   = color("function",   light: (0.000, 0.384, 0.478), dark: (0.337, 0.659, 0.961))
    static let property   = color("property",   light: (0.529, 0.063, 0.580), dark: (0.780, 0.490, 0.733))
    static let annotation = color("annotation", light: (0.620, 0.533, 0.051), dark: (0.702, 0.682, 0.376))
    static let tag        = color("tag",        light: (0.000, 0.200, 0.702), dark: (0.835, 0.718, 0.471))
    static let type       = function

    private static func color(_ name: String, light: (Double, Double, Double), dark: (Double, Double, Double)) -> NSColor {
        NSColor(name: NSColor.Name("Workbench.syntax." + name)) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        }
    }
}
