import Foundation
import XCTest
@testable import BuzzPushKit

final class BackgroundRefreshCoordinatorTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func makeCoordinator() -> BackgroundRefreshCoordinator {
        BackgroundRefreshCoordinator(now: { self.clock })
    }

    func testRunStartedBeforeDartAttachesWaitsAndReportsTimeSpentWaiting() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        coordinator.begin { completions.append($0) }
        XCTAssertTrue(coordinator.isWaitingForDart)

        clock.addTimeInterval(4)
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }

        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 4)])
        XCTAssertFalse(coordinator.isWaitingForDart)
        XCTAssertTrue(completions.isEmpty)

        XCTAssertTrue(coordinator.finish(run: 1, success: true))
        XCTAssertEqual(completions, [true])
        XCTAssertFalse(coordinator.isRunning)
    }

    func testRunStartedAfterDartAttachesIsDeliveredAtOnce() {
        let coordinator = makeCoordinator()
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        coordinator.begin { _ in }
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0)])
    }

    func testEachRunCompletesExactlyOnce() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        coordinator.begin { completions.append($0) }

        // Dart's answer arrives, then iOS's expiry, then a second answer.
        XCTAssertTrue(coordinator.finish(run: 1, success: true))
        XCTAssertEqual(coordinator.expire(run: 1), .idle)
        XCTAssertFalse(coordinator.finish(run: 1, success: false))
        XCTAssertEqual(completions, [true])
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0)])
    }

    func testExpiryTellsDartToStopAndCompletesFailedWithoutWaitingForDart() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        coordinator.begin { completions.append($0) }

        XCTAssertEqual(coordinator.expire(run: 1), .stoppedDart)
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0), .expire])
        XCTAssertEqual(completions, [false])

        // Dart answers after the expiry: nothing completes twice.
        XCTAssertFalse(coordinator.finish(run: 1, success: true))
        XCTAssertEqual(completions, [false])
    }

    func testExpiryBeforeDartAttachesFailsTheRunAndNeverDeliversIt() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        coordinator.begin { completions.append($0) }

        XCTAssertEqual(coordinator.expire(run: 1), .neverDelivered)
        XCTAssertEqual(completions, [false])

        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        XCTAssertTrue(delivered.isEmpty)
    }

    func testSecondRunWhileOneIsInProgressFailsWithoutDisturbingTheFirst() {
        let coordinator = makeCoordinator()
        var first: [Bool] = []
        var second: [Bool] = []
        XCTAssertNotNil(coordinator.begin { first.append($0) })
        XCTAssertNil(coordinator.begin { second.append($0) })
        XCTAssertEqual(second, [false])
        XCTAssertTrue(first.isEmpty)
        XCTAssertTrue(coordinator.isRunning)
    }

    func testNextRunStartsAfterTheLastEnded() {
        let coordinator = makeCoordinator()
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        coordinator.begin { _ in }
        coordinator.finish(run: 1, success: false)
        XCTAssertNotNil(coordinator.begin { _ in })
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0), .run(id: 2, elapsed: 0)])
    }

    func testALateAnswerForAnEndedRunLeavesTheNextRunGoing() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        coordinator.begin { completions.append($0) }
        XCTAssertEqual(coordinator.expire(run: 1), .stoppedDart)
        coordinator.begin { completions.append($0) }
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0), .expire, .run(id: 2, elapsed: 0)])

        // The expired run's answer arrives during the next run.
        XCTAssertFalse(coordinator.finish(run: 1, success: false))
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertTrue(coordinator.finish(run: 2, success: true))
        XCTAssertEqual(completions, [false, true])
    }

    func testALateExpiryForAnEndedRunLeavesTheNextRunGoing() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        let first = coordinator.begin { completions.append($0) }
        coordinator.finish(run: 1, success: true)
        let second = coordinator.begin { completions.append($0) }
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 2)

        // The first task's expiration handler runs during the second run.
        XCTAssertEqual(coordinator.expire(run: 1), .idle)
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0), .run(id: 2, elapsed: 0)])
        XCTAssertEqual(coordinator.expire(run: 2), .stoppedDart)
        XCTAssertEqual(completions, [true, false])
    }

    func testDetachFailsADeliveredRunAndTheNextEngineGetsTheNextRun() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        var firstEngine: [BackgroundRefreshDelivery] = []
        coordinator.attach { firstEngine.append($0) }
        coordinator.begin { completions.append($0) }
        XCTAssertEqual(firstEngine, [.run(id: 1, elapsed: 0)])

        coordinator.detach()
        XCTAssertEqual(completions, [false])
        XCTAssertFalse(coordinator.isRunning)
        // The stopped engine's late answer changes nothing.
        XCTAssertFalse(coordinator.finish(run: 1, success: true))

        // A run that begins before the next engine attaches waits for it, and
        // nothing reaches the stopped one.
        coordinator.begin { completions.append($0) }
        XCTAssertTrue(coordinator.isWaitingForDart)
        var nextEngine: [BackgroundRefreshDelivery] = []
        coordinator.attach { nextEngine.append($0) }
        XCTAssertEqual(nextEngine, [.run(id: 2, elapsed: 0)])
        XCTAssertEqual(firstEngine, [.run(id: 1, elapsed: 0)])
        XCTAssertEqual(completions, [false])
    }

    func testDetachLeavesARunDartNeverSawWaiting() {
        let coordinator = makeCoordinator()
        var completions: [Bool] = []
        coordinator.begin { completions.append($0) }
        coordinator.detach()
        XCTAssertTrue(coordinator.isWaitingForDart)
        XCTAssertTrue(completions.isEmpty)
    }

    func testAClockSetBackWhileWaitingCountsAsNoTimeSpent() {
        let coordinator = makeCoordinator()
        coordinator.begin { _ in }
        clock.addTimeInterval(-60)
        var delivered: [BackgroundRefreshDelivery] = []
        coordinator.attach { delivered.append($0) }
        XCTAssertEqual(delivered, [.run(id: 1, elapsed: 0)])
    }
}
