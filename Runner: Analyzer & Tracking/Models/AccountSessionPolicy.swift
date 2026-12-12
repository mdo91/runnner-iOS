import Foundation

/// Restoration is distinct from logout so a slow Firebase callback never flashes Apple sign-in.
enum AccountSessionState: Equatable, Sendable {
  case restoring
  case signedOut
  case signedIn(String)
  case reauthenticationRequired(String, String)

  var authenticatedUID: String? {
    guard case let .signedIn(uid) = self else { return nil }
    return uid
  }
  var knownUID: String? {
    switch self {
    case let .signedIn(uid), let .reauthenticationRequired(uid, _): return uid
    case .restoring, .signedOut: return nil
    }
  }
  var isRestoring: Bool {
    if case .restoring = self { return true }
    return false
  }
}

/// Firebase owns credential storage and refresh. This policy only controls presentation and access.
struct PersistentAccountSession: Equatable, Sendable {
  private(set) var state: AccountSessionState = .restoring
  private var explicitlySignedOut = false

  mutating func restore(uid: String?, isApple: Bool) {
    // An auth callback queued before logout must not make a signed-out user appear signed in.
    guard !explicitlySignedOut else { return }
    let uid = uid.flatMap { $0.isEmpty ? nil : $0 }
    if case let .reauthenticationRequired(invalidUID, _) = state,
      uid == nil || uid == invalidUID
    {
      return
    }
    guard let uid, isApple else {
      state = .signedOut
      return
    }
    state = .signedIn(uid)
  }

  /// Call only after a completed interactive Apple authentication, not a token refresh.
  mutating func authenticated(uid: String) {
    guard !uid.isEmpty else { return }
    explicitlySignedOut = false
    state = .signedIn(uid)
  }

  mutating func invalidate(uid: String, reason: String) {
    guard state.knownUID == uid else { return }
    state = .reauthenticationRequired(uid, reason)
  }

  mutating func signOut() {
    explicitlySignedOut = true
    state = .signedOut
  }
}
