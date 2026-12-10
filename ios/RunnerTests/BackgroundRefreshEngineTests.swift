import XCTest
@testable import Buzz

final class BackgroundRefreshEngineTests: XCTestCase {
  @MainActor
  func testARunStartsTheEngineBeforeItBegins() {
    let refresh = BuzzBackgroundRefresh()
    var runningWhenEngineStarted: [Bool] = []
    refresh.startEngine = { runningWhenEngineStarted.append(refresh.isRunning) }
    var completions: [Bool] = []

    XCTAssertEqual(refresh.beginRun { completions.append($0) }, 1)
    XCTAssertEqual(runningWhenEngineStarted, [false])
    XCTAssertTrue(refresh.isRunning)

    // The engine stops before its Dart attached: the run waits for the next.
    refresh.detach()
    XCTAssertTrue(refresh.isRunning)
    XCTAssertTrue(completions.isEmpty)
  }
}
