import Foundation
import Dispatch
import XCTest
import CallbackRaceKit

private enum RegistrationFailure: Error {
    case failed
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    func set() {
        lock.lock()
        stored = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class CallbackHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Result<String, any Error>) -> Void)?

    func store(_ callback: @escaping @Sendable (Result<String, any Error>) -> Void) {
        lock.lock()
        self.callback = callback
        lock.unlock()
    }

    func deliver(_ result: Result<String, any Error>) {
        lock.lock()
        let callback = self.callback
        lock.unlock()
        callback?(result)
    }
}

final class CallbackBridgeTests: XCTestCase {
    func testSynchronousCompletionAndDuplicateCallbackUseFirstResult() async throws {
        let value = try await CallbackBridge.run { finish in
            finish(.success("first"))
            finish(.success("second"))
            return nil
        }
        XCTAssertEqual(value, "first")
    }

    func testSynchronousRegistrationFailureIsPropagated() async {
        do {
            let _: String = try await CallbackBridge.run { _ in
                throw RegistrationFailure.failed
            }
            XCTFail("Expected the registration error to be thrown")
        } catch {
            XCTAssertTrue(error is RegistrationFailure)
        }
    }

    func testAlreadyCancelledTaskSkipsRegistration() async {
        let started = LockedFlag()
        let task = Task<String, any Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CallbackBridge.run { _ in
                started.set()
                return nil
            }
        }
        let result = await task.result
        guard case .failure(let error) = result else {
            return XCTFail("Expected cancellation")
        }
        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(started.value)
    }

    func testCancellationIsForwardedToLegacyToken() async {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledContinuation) = AsyncStream<Void>.makeStream()
        let task = Task<String, any Error> {
            try await CallbackBridge.run { _ in
                startedContinuation.yield(())
                return CancellationToken {
                    cancelledContinuation.yield(())
                }
            }
        }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        task.cancel()

        let result = await task.result
        guard case .failure(let error) = result else {
            return XCTFail("Expected cancellation")
        }
        XCTAssertTrue(error is CancellationError)

        var cancelledIterator = cancelled.makeAsyncIterator()
        let cancellationSignal = await cancelledIterator.next()
        XCTAssertNotNil(cancellationSignal)
    }

    func testCancellationResumesBeforeLegacyCancelReturns() {
        let started = DispatchSemaphore(value: 0)
        let cancelling = DispatchSemaphore(value: 0)
        let releaseCancellation = DispatchSemaphore(value: 0)
        let bridgeFinished = DispatchSemaphore(value: 0)
        let gotCancellation = LockedFlag()

        let task = Task<Void, Never> {
            defer { bridgeFinished.signal() }
            do {
                let _: String = try await CallbackBridge.run { _ in
                    started.signal()
                    return CancellationToken {
                        cancelling.signal()
                        releaseCancellation.wait()
                    }
                }
            } catch is CancellationError {
                gotCancellation.set()
            } catch {}
        }

        XCTAssertEqual(started.wait(timeout: .now() + .seconds(3)), .success)
        DispatchQueue.global().async { task.cancel() }
        XCTAssertEqual(cancelling.wait(timeout: .now() + .seconds(3)), .success)

        let finishedPromptly = bridgeFinished.wait(timeout: .now() + .seconds(3)) == .success
        releaseCancellation.signal()
        if !finishedPromptly {
            XCTAssertEqual(bridgeFinished.wait(timeout: .now() + .seconds(3)), .success)
        }
        XCTAssertTrue(finishedPromptly, "Cancellation waited for the legacy token")
        XCTAssertTrue(gotCancellation.value)
    }

    func testCancellationDuringRegistrationCancelsReturnedToken() {
        let started = DispatchSemaphore(value: 0)
        let finishRegistration = DispatchSemaphore(value: 0)
        let tokenCancelled = DispatchSemaphore(value: 0)
        let bridgeFinished = DispatchSemaphore(value: 0)
        let gotCancellation = LockedFlag()

        let task = Task<Void, Never> {
            defer { bridgeFinished.signal() }
            do {
                let _: String = try await CallbackBridge.run { _ in
                    started.signal()
                    finishRegistration.wait()
                    return CancellationToken { tokenCancelled.signal() }
                }
            } catch is CancellationError {
                gotCancellation.set()
            } catch {}
        }

        XCTAssertEqual(started.wait(timeout: .now() + .seconds(3)), .success)
        task.cancel()
        finishRegistration.signal()
        XCTAssertEqual(tokenCancelled.wait(timeout: .now() + .seconds(3)), .success)
        XCTAssertEqual(bridgeFinished.wait(timeout: .now() + .seconds(3)), .success)
        XCTAssertTrue(gotCancellation.value)
    }

    func testRegistrationErrorAfterCancellationStillReportsCancellation() {
        let started = DispatchSemaphore(value: 0)
        let finishRegistration = DispatchSemaphore(value: 0)
        let bridgeFinished = DispatchSemaphore(value: 0)
        let gotCancellation = LockedFlag()

        let task = Task<Void, Never> {
            defer { bridgeFinished.signal() }
            do {
                let _: String = try await CallbackBridge.run { _ in
                    started.signal()
                    finishRegistration.wait()
                    throw RegistrationFailure.failed
                }
            } catch is CancellationError {
                gotCancellation.set()
            } catch {}
        }

        XCTAssertEqual(started.wait(timeout: .now() + .seconds(3)), .success)
        task.cancel()
        finishRegistration.signal()
        XCTAssertEqual(bridgeFinished.wait(timeout: .now() + .seconds(3)), .success)
        // The registration error arrives after cancellation already resolved the
        // bridge, so it must be ignored rather than replace CancellationError.
        XCTAssertTrue(gotCancellation.value)
    }

    func testLateCallbackAfterCancellationIsIgnored() async {
        let holder = CallbackHolder()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let task = Task<String, any Error> {
            try await CallbackBridge.run { finish in
                holder.store(finish)
                startedContinuation.yield(())
                return nil
            }
        }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        task.cancel()

        let result = await task.result
        // Late and duplicate deliveries must not resume the continuation again
        // or replace the CancellationError the awaiting caller already received.
        holder.deliver(.success("late"))
        holder.deliver(.failure(RegistrationFailure.failed))

        guard case .failure(let error) = result else {
            return XCTFail("Expected cancellation")
        }
        XCTAssertTrue(error is CancellationError)
    }
}
