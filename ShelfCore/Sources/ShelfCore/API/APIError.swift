import Foundation

public enum APIError: Error, LocalizedError {
    case missingBaseURL
    case invalidURL
    case http(status: Int, message: String?)
    case decoding(underlying: Error)
    case transport(underlying: Error)

    /// True when the server understood the request and said no, so that
    /// sending it again cannot succeed: any 4xx except "sign in again"
    /// (401), "too slow" (408) and "too many" (429). The one statement of
    /// the rule, for everything that decides whether to keep a change.
    public var isRejection: Bool {
        guard case .http(let status, _) = self else { return false }
        return (400..<500).contains(status) && ![401, 408, 429].contains(status)
    }

    public var errorDescription: String? {
        switch self {
        case .missingBaseURL:
            return "Server URL is not configured"
        case .invalidURL:
            return "The request URL could not be built"
        case .http(let status, let message):
            return message ?? "Server returned HTTP \(status)"
        case .decoding(let underlying):
            return "Could not read server response: \(underlying.localizedDescription)"
        case .transport(let underlying):
            return underlying.localizedDescription
        }
    }
}
