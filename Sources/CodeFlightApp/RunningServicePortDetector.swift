import Foundation

/// Lightweight, zero-subprocess detector for local HTTP/dev-server ports announced in process logs
/// (e.g. Vite `http://localhost:5173`, Next.js `:3000`, Spring Boot `port 8080`, Go/FastAPI `:8000`).
enum RunningServicePortDetector {
    private static let urlRegex = try? NSRegularExpression(
        pattern: #"(?:https?://)?(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d{2,5})\b"#,
        options: [.caseInsensitive]
    )
    private static let listeningRegex = try? NSRegularExpression(
        pattern: #"(?:listening\s+on|started\s+on|running\s+on|port)\s*(?:port\s*)?(?::)?(\d{4,5})\b"#,
        options: [.caseInsensitive]
    )

    /// Extracts deduplicated valid user-space ports (80, 443, or 1024...65535) from the trailing 12 KB of output.
    static func detectPorts(in output: String) -> [Int] {
        guard !output.isEmpty else { return [] }
        let sample = output.count > 12_000 ? String(output.suffix(12_000)) : output
        let ns = sample as NSString
        let range = NSRange(location: 0, length: ns.length)
        var ports: [Int] = []
        var seen = Set<Int>()

        func collect(from regex: NSRegularExpression?) {
            guard let regex else { return }
            for match in regex.matches(in: sample, options: [], range: range) {
                guard match.numberOfRanges >= 2 else { continue }
                let str = ns.substring(with: match.range(at: 1))
                if let port = Int(str), isValidServicePort(port), seen.insert(port).inserted {
                    ports.append(port)
                }
            }
        }

        collect(from: urlRegex)
        if ports.isEmpty {
            collect(from: listeningRegex)
        }
        return ports
    }

    static func primaryURL(in output: String) -> URL? {
        guard let port = detectPorts(in: output).first else { return nil }
        let scheme = port == 443 ? "https" : "http"
        return URL(string: "\(scheme)://127.0.0.1:\(port)")
    }

    private static func isValidServicePort(_ port: Int) -> Bool {
        port == 80 || port == 443 || (1024...65535).contains(port)
    }
}
