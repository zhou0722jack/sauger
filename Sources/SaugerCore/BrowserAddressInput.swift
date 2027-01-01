import Foundation

enum BrowserAddressInput {
    private static let blockedSchemePrefixes = [
        "http:", "file:", "javascript:", "data:", "blob:", "vbscript:",
        "about:", "mailto:", "tel:", "sms:", "ftp:", "ws:", "wss:",
        "itms:", "itms-apps:", "shortcuts:", "x-safari-https:"
    ]

    static func isValidPublicHTTPS(_ url: URL) -> Bool {
        (try? PublicWebRequest(url.absoluteString)) != nil
    }

    static func displayHost(for url: URL?) -> String {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else { return "" }
        return host
    }

    static func resolve(_ raw: String) throws -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("地址或搜索词包含无效控制字符")
        }

        let isPhrase = trimmed.contains(where: \.isWhitespace)
        if !isPhrase, let address = try addressURL(trimmed) {
            return address
        }

        // Encode the entire query value, including literal +, & and #.
        guard trimmed.utf8.count <= 512,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw Failure("请输入 1 至 512 字节的有效搜索词") }
        if isPhrase {
            // Validate links individually without changing the words sent to Google.
            let punctuation = CharacterSet(charactersIn: ".,!?;()<>\"'`。，！？；（）《》“”‘’")
            for word in trimmed.split(whereSeparator: \.isWhitespace) {
                let candidate = String(word).trimmingCharacters(in: punctuation)
                // An annotation or array type in a question is not a credential or IPv6 literal.
                if candidate.hasPrefix("@"), candidate.dropFirst().allSatisfy(\.isLetter) { continue }
                if candidate.hasPrefix("["), candidate.hasSuffix("]"),
                   candidate.dropFirst().dropLast().allSatisfy(\.isLetter) { continue }
                // A second scheme hidden in the path or query would escape host validation.
                if let scheme = candidate.range(of: "://"), candidate[scheme.upperBound...].contains("://") {
                    throw Failure("搜索词包含无法单独校验的网址")
                }
                _ = try addressURL(candidate)
            }
        }
        return try PublicWebRequest("https://www.google.com/search?q=\(encoded)").url
    }

    private static func addressURL(_ candidate: String) throws -> URL? {
        let lowered = candidate.lowercased()
        if lowered.hasPrefix("https://") {
            return try PublicWebRequest("https://" + candidate.dropFirst(8)).url
        }
        if candidate.contains("://") || blockedSchemePrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return try PublicWebRequest(candidate).url
        }
        if looksLikeHostOrURL(candidate) {
            return try PublicWebRequest("https://" + candidate).url
        }
        return nil
    }

    private static func looksLikeHostOrURL(_ candidate: String) -> Bool {
        if candidate.contains("@") || candidate.hasPrefix("[") || candidate.hasPrefix("//") {
            return true
        }
        let authority = candidate.prefix { !"/?#".contains($0) }
        let hostPart = authority.prefix { $0 != ":" }.lowercased()
        if hostPart == "localhost" { return true }
        let labels = hostPart.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        if labels.count == 4 && labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return true
        }
        if authority.contains(":"), labels.allSatisfy({ !$0.isEmpty }) {
            return true
        }
        guard let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
    }
}
