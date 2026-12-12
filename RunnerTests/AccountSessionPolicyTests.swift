import XCTest

final class AccountSessionPolicyTests: XCTestCase {
  func testInitialRestorationIsNotTreatedAsLogout() {
    var session = PersistentAccountSession()
    XCTAssertTrue(session.state.isRestoring)
    XCTAssertNil(session.state.authenticatedUID)
    XCTAssertNil(session.state.knownUID)
    session.restore(uid: "runner-a", isApple: true)
    XCTAssertEqual(session.state, .signedIn("runner-a"))
    XCTAssertFalse(session.state.isRestoring)
  }

  func testRoutineRefreshPreservesTheSameAuthenticatedIdentity() {
    var session = PersistentAccountSession()
    session.restore(uid: "runner-a", isApple: true)
    let original = session.state
    for _ in 0..<100 { session.restore(uid: "runner-a", isApple: true) }
    XCTAssertEqual(session.state, original)
    XCTAssertEqual(session.state.authenticatedUID, "runner-a")
  }

  func testRevokedIdentityCannotBeRestoredByBackgroundCallbacks() {
    var session = PersistentAccountSession()
    session.restore(uid: "runner-a", isApple: true)
    session.invalidate(uid: "runner-a", reason: "Revoked")
    XCTAssertEqual(session.state.knownUID, "runner-a")
    XCTAssertNil(session.state.authenticatedUID)
    session.restore(uid: nil, isApple: false)
    XCTAssertEqual(session.state, .reauthenticationRequired("runner-a", "Revoked"))
    session.restore(uid: "runner-a", isApple: true)
    XCTAssertEqual(session.state, .reauthenticationRequired("runner-a", "Revoked"))
    session.authenticated(uid: "runner-a")
    XCTAssertEqual(session.state, .signedIn("runner-a"))
  }

  func testStaleInvalidationNeverLocksADifferentAccount() {
    var session = PersistentAccountSession()
    session.restore(uid: "runner-a", isApple: true)
    session.restore(uid: "runner-b", isApple: true)
    session.invalidate(uid: "runner-a", reason: "Late failure")
    XCTAssertEqual(session.state, .signedIn("runner-b"))
  }

  func testExplicitLogoutBlocksLateCallbacksUntilInteractiveSignIn() {
    var session = PersistentAccountSession()
    session.restore(uid: "runner-a", isApple: true)
    session.signOut()
    XCTAssertEqual(session.state, .signedOut)
    session.restore(uid: "runner-a", isApple: true)
    session.restore(uid: nil, isApple: false)
    XCTAssertEqual(session.state, .signedOut)
    XCTAssertNil(session.state.knownUID)
    session.authenticated(uid: "runner-b")
    XCTAssertEqual(session.state.authenticatedUID, "runner-b")
  }

  func testMissingAndNonAppleCredentialsRequireUserInitiatedSignIn() {
    var session = PersistentAccountSession()
    session.restore(uid: nil, isApple: false)
    XCTAssertEqual(session.state, .signedOut)
    session.restore(uid: "other-provider", isApple: false)
    XCTAssertEqual(session.state, .signedOut)
    session.restore(uid: "", isApple: true)
    XCTAssertEqual(session.state, .signedOut)
  }
}
