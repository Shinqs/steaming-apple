import Foundation

final class DisplayTransportExit: @unchecked Sendable {
    private let lock = NSLock()
    private var expectedClosure = false
    private var message: String?

    var failure: String? { lock.withLock { message } }

    func expectClosure() {
        lock.withLock { expectedClosure = true }
    }

    func record(_ failure: String, ownerIsStopping: () -> Bool) -> Bool {
        lock.withLock {
            guard !expectedClosure, message == nil, !ownerIsStopping() else { return false }
            message = failure
            return true
        }
    }
}
