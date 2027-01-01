import Foundation

/// Shared RFC 3986 link-destination scheme syntax helpers used by both `LeafCore` parsing
/// and app-layer link navigation classification.
public enum LinkDestinationSyntax {
    /// Extracts an explicit RFC 3986 URL scheme (`scheme:remainder`) from `input` after
    /// skipping leading whitespace. Returns the lowercased scheme and the substring immediately
    /// following the first `:`, or `nil` when `input` has no valid explicit scheme.
    public static func extractExplicitScheme(
        from input: String
    ) -> (scheme: String, remainder: Substring)? {
        let trimmed = input.drop(while: \.isWhitespace)
        for index in trimmed.indices {
            let ch = trimmed[index]
            if ch == ":" {
                guard index > trimmed.startIndex else { return nil }
                let candidate = trimmed[..<index]
                guard isValidScheme(candidate) else { return nil }
                return (String(candidate).lowercased(), trimmed[trimmed.index(after: index)...])
            }
            if ch == "/" || ch == "?" || ch == "#" || ch == "\\" {
                return nil
            }
        }
        return nil
    }

    private static func isValidScheme(_ candidate: Substring) -> Bool {
        guard let first = candidate.unicodeScalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") else {
            return false
        }
        return candidate.unicodeScalars.dropFirst().allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "+"
                || scalar == "-"
                || scalar == "."
        }
    }
}
