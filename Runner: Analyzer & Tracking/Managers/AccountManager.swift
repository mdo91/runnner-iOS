import RunCore
import AuthenticationServices
import CryptoKit
import FirebaseAppCheck
import FirebaseAuth
import FirebaseCore
import SwiftUI

final class AttestationFactory: NSObject, AppCheckProviderFactory {
  func createProvider(with app: FirebaseApp) -> AppCheckProvider? { AppAttestProvider(app: app) }
}
@MainActor final class AccountManager: ObservableObject {
  @Published var signedIn = false
  @Published var userID: String?
  @Published var message: String?
  @Published var isWorking = false
  @Published private(set) var sessionState: AccountSessionState = .restoring
  @Published private(set) var deletedUserID: String?
  private var session = PersistentAccountSession()
  private var invalidationObserver: NSObjectProtocol?
  private var revocationObserver: NSObjectProtocol?
  private var checkingCredential = false
  var isRestoring: Bool { sessionState.isRestoring }
  var requiresReauthentication: Bool {
    if case .reauthenticationRequired = sessionState { return true }
    return false
  }
  @Published var adultConfirmed = AppRuntime.defaults.bool(forKey: "adultConfirmed")
  private var nonce: String?
  private var deleting = false
  private var listener: AuthStateDidChangeListenerHandle?
  static var configured: Bool { FirebaseApp.app() != nil }
  init() {
    guard !AppRuntime.isFixture, Self.configured else {
      session.signOut(); publishSession(); return
    }
    listener = Auth.auth().addStateDidChangeListener { [weak self] _, user in
      let uid = user?.uid
      let isApple = user?.providerData.contains(where: { $0.providerID == "apple.com" }) == true
      Task { @MainActor [weak self] in
        guard let self, Auth.auth().currentUser?.uid == uid else { return }
        self.session.restore(uid: uid, isApple: isApple)
        self.publishSession()
        if self.signedIn { await self.checkAppleCredentialState() }
      }
    }
    invalidationObserver = NotificationCenter.default.addObserver(
      forName: .runnerAuthenticationInvalidated, object: nil, queue: .main
    ) { [weak self] event in
      guard let uid = event.userInfo?["uid"] as? String,
        let reason = event.userInfo?["reason"] as? String else { return }
      Task { @MainActor [weak self] in self?.invalidateSession(uid: uid, reason: reason) }
    }
    revocationObserver = NotificationCenter.default.addObserver(
      forName: ASAuthorizationAppleIDProvider.credentialRevokedNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in await self?.checkAppleCredentialState() }
    }
  }
  private func publishSession() {
    guard sessionState != session.state else { return }
    sessionState = session.state
    let uid = session.state.authenticatedUID
    if userID != uid { userID = uid }
    if signedIn != (uid != nil) { signedIn = uid != nil }
  }
  private func invalidateSession(uid: String, reason: String) {
    session.invalidate(uid: uid, reason: reason)
    publishSession()
    if requiresReauthentication {
      message = AppLanguage.current == .german
        ? "Deine Sitzung ist nicht mehr gültig. Melde dich erneut mit Apple an."
        : "Your session is no longer valid. Reconnect with Apple to continue."
    }
  }
  /// Checks status silently; never starts an Apple authorization sheet.
  func checkAppleCredentialState() async {
    guard !AppRuntime.isFixture, Self.configured, signedIn, !checkingCredential,
      let uid = userID, let user = Auth.auth().currentUser, user.uid == uid,
      let appleID = user.providerData.first(where: { $0.providerID == "apple.com" })?.uid,
      !appleID.isEmpty else { return }
    checkingCredential = true
    defer { checkingCredential = false }
    let state: ASAuthorizationAppleIDProvider.CredentialState? = await withCheckedContinuation { continuation in
      ASAuthorizationAppleIDProvider().getCredentialState(forUserID: appleID) { state, error in
        continuation.resume(returning: error == nil ? state : nil)
      }
    }
    guard Auth.auth().currentUser?.uid == uid, self.userID == uid,
      Auth.auth().currentUser?.providerData.first(where: { $0.providerID == "apple.com" })?.uid == appleID,
      let state else { return }
    switch state {
    case .revoked, .notFound: invalidateSession(uid: uid, reason: "APPLE_REVOKED")
    case .transferred: invalidateSession(uid: uid, reason: "APPLE_ACCOUNT_TRANSFERRED")
    case .authorized: break
    @unknown default: break
    }
  }
  func prepare(_ request: ASAuthorizationAppleIDRequest, deleting: Bool = false) {
    guard !isWorking else { return }
    self.deleting = deleting
    if deleting { deletedUserID = nil }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      message = "AccountManager.Copy.couldNotPrepareSecureSignIn.text".localized
      return
    }
    let nonce = bytes.map { String(format: "%02x", $0) }.joined()
    self.nonce = nonce
    request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
    request.requestedScopes = []
    isWorking = true
    message = nil
  }
  func finish(_ result: Result<ASAuthorization, Error>) async {
    guard Self.configured else {
      isWorking = false
      message = "AccountManager.Copy.accountServicesAreNotConfiguredYet.text".localized
      return
    }
    let deleting = self.deleting
    isWorking = true
    defer {
      isWorking = false
      nonce = nil
      self.deleting = false
    }
    do {
      let response = try result.get()
      guard let apple = response.credential as? ASAuthorizationAppleIDCredential,
        let data = apple.identityToken,
        let token = String(data: data, encoding: .utf8), let nonce
      else { throw AccountError.signIn }
      let credential = OAuthProvider.appleCredential(
        withIDToken: token, rawNonce: nonce, fullName: nil)
      if deleting {
        guard let user = Auth.auth().currentUser, let codeData = apple.authorizationCode,
          let code = String(data: codeData, encoding: .utf8)
        else { throw AccountError.signIn }
        let uid = user.uid
        try await user.reauthenticate(with: credential)
        try requireCurrentUser(uid)
        NotificationCenter.default.post(name: .runnerAccountDeletionWillBegin, object: nil, userInfo: ["uid": uid])
        try await APIClient.deleteChatData(expectedUID: uid)
        try requireCurrentUser(uid)
        try await Auth.auth().revokeToken(withAuthorizationCode: code)
        try requireCurrentUser(uid)
        try await APIClient.deleteAccount(expectedUID: uid)
        if Auth.auth().currentUser?.uid == uid { try? Auth.auth().signOut() }
        if Auth.auth().currentUser == nil {
          AppleSessionIdentifier.clear()
          session.signOut()
          publishSession()
        }
        deletedUserID = uid
        message =
          "AccountManager.Copy.yourCloudAccountSyncedHistoryRoutesAndAnalysisData.text".localized
      } else {
        let result = try await Auth.auth().signIn(with: credential)
        AppleSessionIdentifier.save(apple.user)
        session.authenticated(uid: result.user.uid)
        publishSession()
        message = nil
      }
    } catch {
      if (error as? ASAuthorizationError)?.code == .canceled { message = nil; return }
      message =
        deleting
        ? "AccountManager.Copy.accountDeletionCouldNotFinishSignInAgainTo.text".localized
        : "AccountManager.Copy.signInWasNotCompletedYouCanKeepUsing.text".localized
    }
  }
  private func requireCurrentUser(_ uid: String) throws {
    guard signedIn, userID == uid, Auth.auth().currentUser?.uid == uid else {
      throw AccountError.signIn
    }
  }
  func signOut() {
    guard !isWorking else { return }
    if Self.configured {
      do { try Auth.auth().signOut() }
      catch {
        message = AppLanguage.current == .german
          ? "Die Abmeldung konnte nicht abgeschlossen werden. Bitte versuche es erneut."
          : "Sign-out could not finish. Please try again."
        return
      }
    }
    session.signOut()
    publishSession()
    message = nil
    signedIn = false
    userID = nil
  }
  enum AccountError: Error { case signIn }
}
