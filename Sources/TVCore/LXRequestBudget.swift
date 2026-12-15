import Foundation

/// Only narrow a slow request after the script has demonstrated a working fallback.
/// The script still tries the original host first and chooses what to do on failure.
final class LXRequestBudget: @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant
    static let probeSeconds: TimeInterval = 1.5
    private static let slow: Duration = .seconds(4)
    private static let window: Duration = .seconds(30)
    private struct Key: Hashable { let catalog, quality: String }
    private struct Miss {
        let host: String
        let until: Instant
        let fallback: Bool
        let limited: Bool
    }
    private let lock = NSLock()
    private var recent: [Key: Miss] = [:]

    func lookup(catalog: String, quality: String) -> Lookup {
        Lookup(self, catalog: catalog, quality: quality)
    }

    /// One vote per lookup. A parallel response or a successful HTTP request alone
    /// does not establish that the script can get an address without the slow host.
    final class Lookup: @unchecked Sendable {
        private let owner: LXRequestBudget
        private let key: Key
        private var miss: (host: String, at: Instant)?
        private var fallback = false
        private var probe: String?
        private var finished = false

        fileprivate init(_ owner: LXRequestBudget, catalog: String, quality: String) {
            self.owner = owner
            key = Key(catalog: catalog, quality: quality)
        }

        func shorten(_ url: URL?, now: Instant = .now) -> Bool {
            owner.lock.withLock {
                guard !finished, let last = owner.recent[key], last.limited, now < last.until,
                      last.host == url?.host?.lowercased() else { return false }
                probe = last.host
                return true
            }
        }

        func observe(_ url: URL?, started: Instant, response: URLResponse?, error: Error?,
                     expired: Bool, now: Instant = .now) {
            guard let host = url?.host?.lowercased() else { return }
            let code = error.flatMap(TransientRetry.urlCode)
            let destination = response?.url ?? (error as? URLError)?.failingURL
            owner.lock.withLock {
                guard !finished else { return }
                if (code == .cancelled && !expired) || error is CancellationError { return }
                let sameHost = destination == nil || destination?.host?.lowercased() == host
                if let miss, host != miss.host, started >= miss.at, sameHost, error == nil,
                   let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    fallback = true
                }
                let stalled = code == .timedOut || code == .networkConnectionLost || code == .secureConnectionFailed
                    || (code == .cancelled && expired)
                if sameHost, response == nil, stalled, now - started >= slow, probe != host {
                    if miss == nil { miss = (host, now) }
                } else if probe != host || response != nil {
                    if owner.recent[key]?.host == host { owner.recent[key] = nil }
                    if miss?.host == host { miss = nil; fallback = false }
                }
            }
        }

        func finish(resolved: Bool, now: Instant = .now) {
            owner.lock.withLock {
                guard !finished else { return }
                finished = true
                // A short probe cannot renew its own limit. Restore full time if the fallback failed.
                if let probe {
                    if !resolved, owner.recent[key]?.host == probe { owner.recent[key] = nil }
                    return
                }
                guard let miss else { return }
                owner.recent = owner.recent.filter { now < $0.value.until }
                let previous = owner.recent[key]
                let repeated = previous?.host == miss.host
                let alternative = (resolved && fallback) || (repeated && previous?.fallback == true)
                owner.recent[key] = Miss(host: miss.host, until: now + window, fallback: alternative,
                                         limited: repeated && alternative)
            }
        }
    }
}
