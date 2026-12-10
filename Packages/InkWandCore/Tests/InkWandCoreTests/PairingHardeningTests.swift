import Dispatch
import Foundation
import XCTest
@testable import InkWandCore

final class PairingHardeningTests: XCTestCase {
    func testRotatingClientIDStillHitsGlobalAttemptLimit() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store, maxAttempts: 5, maxTotalAttempts: 3)
        let now = Date(timeIntervalSince1970: 100)
        let active = manager.beginPairing(now: now, lifetime: 60)
        let wrongCode = Self.otherCode(than: active.code)

        // A fresh clientID each time cannot be used to reset the attempt budget.
        for index in 0..<2 {
            XCTAssertThrowsError(try manager.accept(request(clientID: "rotating-\(index)", code: wrongCode, store: store), now: now)) { error in
                XCTAssertEqual(error as? PairingManagerError, .invalidCode)
            }
        }

        XCTAssertThrowsError(try manager.accept(request(clientID: "rotating-2", code: wrongCode, store: store), now: now)) { error in
            XCTAssertEqual(error as? PairingManagerError, .tooManyAttempts)
        }

        // The active code is invalidated, so even the real code no longer works.
        XCTAssertFalse(manager.isPairingAvailable(now: now))
        XCTAssertThrowsError(try manager.accept(request(clientID: "rotating-3", code: active.code, store: store), now: now)) { error in
            XCTAssertEqual(error as? PairingManagerError, .noActiveCode)
        }

        // A new code starts with a fresh budget.
        let refreshed = manager.beginPairing(now: now, lifetime: 60)
        let accepted = try manager.accept(request(clientID: "rotating-4", code: refreshed.code, store: store), now: now)
        XCTAssertTrue(accepted.accepted)
    }

    func testPendingRequestCapRejectsBeyondLimit() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store)
        let now = Date(timeIntervalSince1970: 300)

        var pending: [PendingPairingRequest] = []
        for index in 0..<8 {
            pending.append(try manager.requestApproval(request(clientID: "cap-\(index)", store: store), now: now))
        }
        XCTAssertEqual(manager.pendingApprovals(now: now).count, 8)

        XCTAssertThrowsError(try manager.requestApproval(request(clientID: "cap-8", store: store), now: now)) { error in
            XCTAssertEqual(error as? PairingManagerError, .tooManyPendingRequests)
        }
        XCTAssertEqual(manager.pendingApprovals(now: now).count, 8)

        // Re-requesting from an already pending client reuses its slot instead of growing.
        let repeated = try manager.requestApproval(request(clientID: "cap-0", store: store), now: now)
        XCTAssertEqual(repeated.requestID, pending[0].requestID)
        XCTAssertEqual(manager.pendingApprovals(now: now).count, 8)

        // Resolving one request frees the slot again.
        try manager.approvePending(requestID: pending[0].requestID, now: now)
        let admitted = try manager.requestApproval(request(clientID: "cap-8", store: store), now: now)
        XCTAssertEqual(manager.pendingApprovals(now: now).count, 8)
        XCTAssertEqual(Set(manager.pendingApprovals(now: now).map(\.requestID)).count, 8)
        XCTAssertTrue(manager.pendingApprovals(now: now).contains(admitted))
    }

    func testWaitForPendingDecisionReturnsPromptlyAfterApproval() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store)
        let pending = try manager.requestApproval(request(clientID: "approve-waiter", store: store))

        let box = ResponseBox()
        let finished = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global().async {
            box.store(manager.waitForPendingDecision(requestID: pending.requestID))
            finished.signal()
        }

        Thread.sleep(forTimeInterval: 0.15)
        let approved = try manager.approvePending(requestID: pending.requestID)

        XCTAssertEqual(finished.wait(timeout: .now() + 1.0), .success, "waitForPendingDecision was not woken by approvePending")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        let response = try XCTUnwrap(box.load())
        XCTAssertTrue(response.accepted)
        XCTAssertEqual(response.clientID, approved.clientID)
        XCTAssertEqual(response.trustToken, approved.trustToken)
    }

    func testWaitForPendingDecisionReturnsPromptlyAfterRejection() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store)
        let pending = try manager.requestApproval(request(clientID: "reject-waiter", store: store))

        let box = ResponseBox()
        let finished = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global().async {
            box.store(manager.waitForPendingDecision(requestID: pending.requestID))
            finished.signal()
        }

        Thread.sleep(forTimeInterval: 0.15)
        try manager.rejectPending(requestID: pending.requestID, reason: "Not this one", now: Date())

        XCTAssertEqual(finished.wait(timeout: .now() + 1.0), .success, "waitForPendingDecision was not woken by rejectPending")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        let response = try XCTUnwrap(box.load())
        XCTAssertFalse(response.accepted)
        XCTAssertNil(response.trustToken)
        XCTAssertEqual(response.error, "Not this one")
    }

    func testWaitForPendingDecisionReturnsPromptlyAfterCancel() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store)
        let pending = try manager.requestApproval(request(clientID: "cancel-waiter", store: store))

        let box = ResponseBox()
        let finished = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global().async {
            box.store(manager.waitForPendingDecision(requestID: pending.requestID))
            finished.signal()
        }

        Thread.sleep(forTimeInterval: 0.15)
        manager.cancelPairing()

        XCTAssertEqual(finished.wait(timeout: .now() + 1.0), .success, "waitForPendingDecision was not woken by cancelPairing")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        let response = try XCTUnwrap(box.load())
        XCTAssertFalse(response.accepted)
        XCTAssertEqual(response.error, "Pairing request is no longer available")
    }

    func testExpiryCleansPendingStateAndCanBeRequeued() throws {
        let store = try makeStore()
        let manager = PairingManager(store: store)
        let now = Date(timeIntervalSince1970: 500)
        let pending = try manager.requestApproval(request(clientID: "expiring", store: store), now: now, lifetime: 5)
        let later = now.addingTimeInterval(10)

        let expired = manager.waitForPendingDecision(requestID: pending.requestID, now: { later })
        XCTAssertFalse(expired.accepted)
        XCTAssertNil(expired.trustToken)
        XCTAssertEqual(expired.error, "Pairing request expired")
        XCTAssertEqual(expired.clientID, "expiring")

        XCTAssertThrowsError(try manager.approvePending(requestID: pending.requestID, now: later)) { error in
            XCTAssertEqual(error as? PairingManagerError, .pendingRequestNotFound)
        }
        XCTAssertThrowsError(try manager.rejectPending(requestID: pending.requestID, now: later)) { error in
            XCTAssertEqual(error as? PairingManagerError, .pendingRequestNotFound)
        }
        XCTAssertTrue(manager.pendingApprovals(now: later).isEmpty)

        // Expiry freed the dictionaries: the same client can queue a fresh request.
        let replacement = try manager.requestApproval(request(clientID: "expiring", store: store), now: later, lifetime: 5)
        XCTAssertNotEqual(replacement.requestID, pending.requestID)
        XCTAssertEqual(manager.pendingApprovals(now: later), [replacement])
    }

    // MARK: - Helpers

    private func makeStore() throws -> TrustStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try TrustStore(url: directory.appendingPathComponent("trust.json"), defaultLocalName: "Server")
    }

    private func request(clientID: String, code: String = "", store: TrustStore) -> PairingRequest {
        PairingRequest(serverID: store.localID, clientID: clientID, clientName: clientID, code: code)
    }

    private static func otherCode(than code: String) -> String {
        let value = (Int(code) ?? 0) + 1
        return String(format: "%06d", value % 1_000_000)
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: PairingResponse?

    func store(_ response: PairingResponse) {
        lock.lock()
        defer { lock.unlock() }
        self.response = response
    }

    func load() -> PairingResponse? {
        lock.lock()
        defer { lock.unlock() }
        return response
    }
}
