import Foundation
import os

/// How long a cleaned dictation waits for Claude before pasting `LocalCleaner` output instead.
enum CleanupFallback {
    static let baseDeadline: Duration = .seconds(3)
    static let wordsPerExtraSecond = 75
    static let maxDeadline: Duration = .seconds(8)
    /// Budget for the "Auto Apply After Dictation" transform; past it the cleanup is pasted without the transform.
    static let transformDeadline: Duration = .seconds(8)

    /// 3 s, plus 1 s for every 75 words (output takes longer to generate), never more than 8 s.
    static func deadline(words: Int) -> Duration {
        min(maxDeadline, baseDeadline + .seconds(words / wordsPerExtraSecond))
    }

    enum Outcome<T: Sendable>: Sendable {
        case value(T)
        case failed(Error)
        case timedOut
    }

    /// Runs `work` against `limit`. Returns exactly once: the first of result, error or timeout. On timeout `work` is
    /// cancelled and anything it produces later is dropped, so a late Claude reply can never paste a second time.
    static func race<T: Sendable>(_ limit: Duration,
                                  _ work: @escaping @Sendable () async throws -> T) async -> Outcome<T> {
        let settled = OSAllocatedUnfairLock(initialState: false)
        let claim = { settled.withLock { done -> Bool in defer { done = true }; return !done } }
        let timer = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<T>, Never>) in
            let worker = Task {
                let outcome: Outcome<T>
                do { outcome = .value(try await work()) } catch { outcome = .failed(error) }
                if claim() {
                    timer.withLock { $0?.cancel() }
                    continuation.resume(returning: outcome)
                }
            }
            let sleeper = Task {
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                if claim() {
                    worker.cancel()
                    continuation.resume(returning: .timedOut)
                }
            }
            timer.withLock { $0 = sleeper }
            // The worker may have finished before the timer was stored.
            if settled.withLock({ $0 }) { sleeper.cancel() }
        }
    }
}
