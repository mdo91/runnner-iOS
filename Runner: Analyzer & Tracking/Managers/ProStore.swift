import Combine
import CryptoKit
import Foundation
import StoreKit

/// One store for the entire app. An entitlement, its signed proof and its local
/// history owner change together. Only the backend can authorize an AI request.
@MainActor final class ProStore: ObservableObject {
  enum PlanKind: String, CaseIterable, Identifiable {
    case monthly, annual

    var id: String { "com.run.mdo.analyze.track.pro.\(rawValue)" }
    static let groupID = "22752586"
    static let productIDs = Set(allCases.map(\.id))

    func matches(_ product: Product) -> Bool {
      guard product.id == id, product.type == .autoRenewable,
        let period = product.subscription?.subscriptionPeriod else { return false }
      switch self {
      case .monthly: return period.unit == .month && period.value == 1
      case .annual:
        return (period.unit == .year && period.value == 1)
          || (period.unit == .month && period.value == 12)
      }
    }
  }

  enum Notice: Equatable {
    case pending, purchaseFailed, restoreFailed, nothingToRestore, unavailable
    case verificationFailed, checkingPurchase
  }

  private struct Session {
    var ownerID: String?
    var proof: String?
    var expires: Date?
    var transactionID: UInt64?
    var environment: AppStore.Environment?
  }

  @Published private var session = Session()
  @Published private(set) var isChecking = true
  @Published private(set) var isLoading = false
  @Published private(set) var isBusy = false
  @Published private(set) var plans: [PlanKind: Product] = [:]
  @Published private(set) var trialEligible = false
  @Published private(set) var notice: Notice?

  var ownerID: String? { session.ownerID }
  var isPro: Bool { proofJWS != nil }
  var isSandboxPurchase: Bool? {
    guard isPro else { return nil }
    if session.environment == .sandbox { return true }
    if session.environment == .production { return false }
    return nil
  }

  var proofJWS: String? {
    guard let expires = session.expires, expires > Date() else { return nil }
    return session.proof
  }

  private var transactions: Task<Void, Never>?
  private var statuses: Task<Void, Never>?
  private var reconciliation: Task<Void, Never>?
  private var expiry: Task<Void, Never>?
  private var catalog: Task<Void, Never>?
  private var catalogRevision = 0
  private var accessRevision = 0
  private var deniedTransaction: (id: UInt64, owner: String)?

  private let usingFixtures: Bool

  init(useAppFixtures: Bool = true) {
    usingFixtures = useAppFixtures && AppRuntime.isFixture
    #if DEBUG
      if usingFixtures {
        let fixture = ProcessInfo.processInfo.environment["RUNNER_PRO_FIXTURE"]
        isChecking = false
        if fixture == "free" || fixture == "expired" {
          session = Session(ownerID: "pro.fixture-account")
          trialEligible = fixture == "free"
        } else {
          activateFixture()
        }
      }
    #endif
  }

  #if DEBUG
    private func activateFixture() {
      session = Session(ownerID: "pro.fixture-account", proof: "pro.fixture.proof", expires: .distantFuture)
      trialEligible = false
    }
  #endif

  deinit {
    transactions?.cancel()
    statuses?.cancel()
    reconciliation?.cancel()
    expiry?.cancel()
    catalog?.cancel()
  }

  func start() async {
    guard !usingFixtures, transactions == nil else { return }
    transactions = Task { [weak self] in
      for await result in StoreKit.Transaction.updates {
        guard let self, !Task.isCancelled else { return }
        guard case .verified(let transaction) = result else {
          await self.refresh()
          continue
        }
        guard PlanKind.productIDs.contains(transaction.productID) else { continue }
        // An update can belong to an earlier owner or be an unfinished purchase.
        // Re-read the full current set before handing out any access.
        await self.refresh()
        if self.session.transactionID == transaction.id || transaction.revocationDate != nil
          || transaction.isUpgraded || (transaction.expirationDate ?? .distantPast) <= Date()
        {
          await transaction.finish()
        }
        self.reloadCatalog()
      }
    }
    statuses = Task { [weak self] in
      for await _ in Product.SubscriptionInfo.Status.updates {
        guard let self, !Task.isCancelled else { return }
        await self.refresh()
        self.reloadCatalog()
      }
    }
    await refresh()
    // Prices and offer eligibility may require a network call. Neither gates a
    // returning subscriber's verified local entitlement.
    reloadCatalog()
  }

  /// Called when the user chooses to retry a purchase check.
  func clearNotice() {
    deniedTransaction = nil
    notice = nil
  }

  private func reloadCatalog() {
    trialEligible = false
    catalog?.cancel()
    catalog = Task { [weak self] in await self?.loadProducts() }
  }

  func loadProducts() async {
    guard !usingFixtures else { return }
    catalogRevision += 1
    let revision = catalogRevision
    isLoading = true
    defer { if revision == catalogRevision { isLoading = false } }
    do {
      let products = try await Product.products(for: PlanKind.productIDs)
      guard let monthly = products.first(where: PlanKind.monthly.matches),
        let annual = products.first(where: PlanKind.annual.matches),
        let subscription = annual.subscription,
        subscription.subscriptionGroupID == PlanKind.groupID,
        monthly.subscription?.subscriptionGroupID == PlanKind.groupID
      else { throw StoreKitError.notAvailableInStorefront }

      var eligible = false
      if let offer = subscription.introductoryOffer, offer.paymentMode == .freeTrial,
        Self.isOneWeek(offer.period, count: offer.periodCount)
      {
        eligible = await subscription.isEligibleForIntroOffer
      }
      guard revision == catalogRevision, !Task.isCancelled else { return }
      plans = [.monthly: monthly, .annual: annual]
      trialEligible = eligible && session.transactionID == nil
      if notice == .unavailable { notice = nil }
      #if RUNNER_SANDBOX_CHECK
        if ProcessInfo.processInfo.environment["RUNNER_SANDBOX_CHECK"] == "1" {
          let intro = subscription.introductoryOffer
          let free = intro?.paymentMode == .freeTrial
          let week = intro.map { Self.isOneWeek($0.period, count: $0.periodCount) } ?? false
          let sameCurrency = annual.priceFormatStyle.currencyCode == monthly.priceFormatStyle.currencyCode
          let qualifies = await subscription.isEligibleForIntroOffer
          print("RUNNER_CHECK catalog intro=\(intro != nil) free=\(free) week=\(week) eligible=\(qualifies) trial=\(trialEligible) sameCurrency=\(sameCurrency)")
        }
      #endif
    } catch {
      guard revision == catalogRevision, !Task.isCancelled else { return }
      plans = [:]
      trialEligible = false
      if notice == nil && !isPro { notice = .unavailable }
    }
  }

  static func savingsPercent(monthly: Decimal, annual: Decimal) -> Int? {
    guard monthly > 0, annual > 0 else { return nil }
    // Round down before bridging to an integer. Some local prices produce
    // a repeating decimal with more significant digits than an Int can hold.
    let full = monthly * 12
    guard full > annual else { return nil }
    var raw = (full - annual) * 100 / full
    var rounded = Decimal()
    NSDecimalRound(&rounded, &raw, 0, .down)
    let percent = NSDecimalNumber(decimal: rounded).intValue
    return percent > 0 ? percent : nil
  }

  private static func isOneWeek(_ period: Product.SubscriptionPeriod, count: Int) -> Bool {
    let duration = period.value * count
    return (period.unit == .week && duration == 1) || (period.unit == .day && duration == 7)
  }

  /// Receipt-backed identity for on-device history only. Never send this digest
  /// as proof or mix it with the optional cloud account or an AI prompt.
  static func owner(for identifier: String, environment: AppStore.Environment) -> String? {
    guard !identifier.isEmpty else { return nil }
    let material = Data("runner.chat.v1|\(environment.rawValue)|\(identifier)".utf8)
    return "pro." + SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
  }

  private static func localOwner() async -> String? {
    guard let result = try? await AppTransaction.shared, case .verified(let app) = result,
      app.revocationDate == nil else { return nil }
    return owner(for: app.appTransactionID, environment: app.environment)
  }

  private static func access(_ result: VerificationResult<StoreKit.Transaction>) async -> Session? {
    guard case .verified(let transaction) = result, PlanKind.productIDs.contains(transaction.productID),
      transaction.subscriptionGroupID == PlanKind.groupID,
      transaction.productType == .autoRenewable, transaction.ownershipType == .purchased,
      transaction.revocationDate == nil,
      !transaction.isUpgraded, let paidUntil = transaction.expirationDate,
      let owner = owner(for: transaction.appTransactionID, environment: transaction.environment)
    else { return nil }
    let expires: Date
    if paidUntil > Date() {
      expires = paidUntil
    } else {
      // A transient status lookup failure cannot invalidate a paid period.
      guard let status = await transaction.subscriptionStatus, status.state == .inGracePeriod,
        case .verified(let current) = status.transaction, current.id == transaction.id,
        current.revocationDate == nil, !current.isUpgraded,
        case .verified(let renewal) = status.renewalInfo,
        let grace = renewal.gracePeriodExpirationDate, grace > Date()
      else { return nil }
      expires = grace
    }
    return Session(ownerID: owner, proof: result.jwsRepresentation, expires: expires,
      transactionID: transaction.id, environment: transaction.environment)
  }

  func refresh() async {
    guard !usingFixtures else { return }
    // Concurrent status, foreground and checkout requests must each wait for a
    // complete snapshot. An older read cannot authorize a second checkout.
    let previous = reconciliation
    let operation = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !Task.isCancelled else { return }
      await self.readEntitlements()
    }
    reconciliation = operation
    await operation.value
  }

  private func readEntitlements() async {
    let revision = accessRevision
    var next = Session()
    var unverified = false
    for await result in StoreKit.Transaction.currentEntitlements {
      if case .unverified = result { unverified = true }
      if let verified = await Self.access(result),
        (verified.expires ?? .distantPast) > (next.expires ?? .distantPast)
      {
        next = verified
      }
    }
    if next.ownerID == nil { next.ownerID = await Self.localOwner() }
    guard revision == accessRevision else { return }
    publish(next)
    if next.transactionID == nil && unverified { notice = .verificationFailed }
  }

  private func publish(_ snapshot: Session) {
    var next = snapshot
    let changedOwner = next.ownerID != ownerID
    // Foreground and status refreshes can return the same locally verified
    // transaction after the server has ruled it inactive. Keep only history
    // access in that case, even if StoreKit has re-signed the same transaction.
    if let denied = deniedTransaction, denied.id == next.transactionID, denied.owner == next.ownerID {
      next.proof = nil
      notice = .checkingPurchase
      trialEligible = false
    } else if next.transactionID != nil || changedOwner || notice == .checkingPurchase {
      if next.transactionID != nil { deniedTransaction = nil }
      notice = nil
      trialEligible = false
    }
    session = next
    isChecking = false
    expiry?.cancel()
    guard let expires = next.expires else { return }
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow))) }
      catch { return }
      await self?.refresh()
    }
  }

  /// A definitive server denial affects the proof used for that request only.
  /// A stale response must never lock out a subsequent renewal or another owner.
  func rejectProof(_ jws: String) async {
    guard proofJWS == jws, let id = session.transactionID, let owner = ownerID else { return }
    deniedTransaction = (id, owner)
    accessRevision += 1
    session.proof = nil
    notice = .checkingPurchase
    await refresh()
  }

  func purchase(_ kind: PlanKind) async {
    guard !isBusy, !isPro, notice != .pending, notice != .checkingPurchase else { return }
    #if DEBUG
      if usingFixtures {
        activateFixture()
        return
      }
    #endif
    isBusy = true
    notice = nil
    defer { isBusy = false }
    await refresh()
    guard !isPro, notice != .verificationFailed, notice != .checkingPurchase,
      !Task.isCancelled else { return }
    guard let product = plans[kind] else {
      notice = .unavailable
      return
    }
    do {
      switch try await product.purchase() {
      case .success(let result):
        guard case .verified(let transaction) = result, transaction.productID == kind.id,
          let access = await Self.access(result)
        else {
          await refresh()
          if !isPro { notice = .verificationFailed }
          return
        }
        accessRevision += 1
        publish(access)
        await transaction.finish()
      case .pending:
        if !isPro { notice = .pending }
      case .userCancelled:
        await refresh()
      @unknown default:
        notice = .purchaseFailed
      }
    } catch {
      await refresh()
      if !isPro { notice = .purchaseFailed }
    }
  }

  /// Only an explicit restore button may prompt for App Store authentication.
  func restore() async {
    guard !isBusy else { return }
    if usingFixtures {
      notice = isPro ? nil : .nothingToRestore
      return
    }
    isBusy = true
    clearNotice()
    defer { isBusy = false }
    do {
      try await AppStore.sync()
      await refresh()
      if !isPro && notice == nil { notice = .nothingToRestore }
    } catch {
      await refresh()
      if !isPro { notice = .restoreFailed }
    }
    reloadCatalog()
  }
}
