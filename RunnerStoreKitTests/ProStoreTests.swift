import StoreKit
import StoreKitTest
import XCTest
@testable import Runner__Analyzer___Tracking

@MainActor final class ProStoreTests: XCTestCase {
  // A single test owns the local StoreKit environment and its transaction history.
  func testLocalPurchasesRestorationExpiryRefundAndPendingApproval() async throws {
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RunnerPro", withExtension: "storekit"))
    let session = try SKTestSession(contentsOf: url)
    session.resetToDefaultState()
    session.clearTransactions()
    session.disableDialogs = true
    // Let the signed expiration elapse. Forcing expiration after checkout can
    // leave StoreKit exposing the previously cached, still-current transaction.
    session.timeRate = .oneRenewalEveryTenSeconds
    session.billingGracePeriodIsEnabled = false
    defer { session.clearTransactions(); session.resetToDefaultState() }

    let catalog = try await Product.products(for: ProStore.PlanKind.productIDs)
    guard Set(catalog.map(\.id)) == ProStore.PlanKind.productIDs else {
      XCTFail("Expected both Runner products in the local StoreKit catalog. Loaded \(catalog.map(\.id))")
      return
    }
    XCTAssertTrue(catalog.allSatisfy { $0.subscription?.subscriptionGroupID == ProStore.PlanKind.groupID })
    for kind in ProStore.PlanKind.allCases {
      XCTAssertTrue(catalog.contains(where: kind.matches), "Unexpected billing period for \(kind.id)")
    }
    let store = ProStore(useAppFixtures: false)
    await store.start()
    try await waitUntil { store.plans.count == 2 && !store.isLoading }
    let monthly = try XCTUnwrap(store.plans[.monthly])
    let annual = try XCTUnwrap(store.plans[.annual])
    XCTAssertEqual(monthly.price, Decimal(string: "5.99"))
    XCTAssertEqual(annual.price, Decimal(string: "44.99"))
    XCTAssertNil(monthly.subscription?.introductoryOffer)
    XCTAssertEqual(annual.subscription?.introductoryOffer?.paymentMode, .freeTrial)
    XCTAssertTrue(store.trialEligible)
    XCTAssertFalse(store.isPro)
    XCTAssertNil(store.proofJWS)

    await store.purchase(.monthly)
    try await waitUntil { store.isPro && !store.isBusy }
    let first = try XCTUnwrap(session.allTransactions().last)
    try session.disableAutoRenewForTransaction(identifier: first.identifier)
    let owner = try XCTUnwrap(store.ownerID)
    let proof = try XCTUnwrap(store.proofJWS)
    XCTAssertEqual(proof.split(separator: ".").count, 3)
    XCTAssertNil(store.isSandboxPurchase, "Xcode-signed proof must stay out of both backend environments.")
    XCTAssertFalse(store.trialEligible)
    await store.purchase(.annual)
    XCTAssertEqual(session.allTransactions().count, 1)
    let returned = ProStore(useAppFixtures: false)
    await returned.refresh()
    XCTAssertTrue(returned.isPro)
    XCTAssertEqual(returned.ownerID, owner)
    XCTAssertTrue(returned.plans.isEmpty, "Entitlements must load independently of prices.")

    await store.refresh()
    XCTAssertTrue(store.isPro, "Turning off renewal preserves the current paid period.")
    try await waitUntil { !store.isPro }
    await store.refresh()
    XCTAssertNil(store.proofJWS)
    XCTAssertEqual(store.ownerID, owner, "Expired subscribers retain read access to their local history.")

    session.clearTransactions()
    session.timeRate = .realTime
    await store.refresh()
    await store.loadProducts()
    await store.purchase(.annual)
    try await waitUntil { store.isPro }
    await store.rejectProof(proof)
    XCTAssertTrue(store.isPro, "A delayed rejection of an earlier subscription cannot clear a new one.")
    let annualProof = try XCTUnwrap(store.proofJWS)
    let annualOwner = try XCTUnwrap(store.ownerID)
    await store.rejectProof(annualProof)
    await store.refresh()
    XCTAssertNil(store.proofJWS, "Foregrounding must not silently restore a rejected transaction.")
    XCTAssertEqual(store.ownerID, annualOwner)
    XCTAssertEqual(store.notice, .checkingPurchase)
    await store.purchase(.monthly)
    XCTAssertEqual(session.allTransactions().count, 1)
    store.clearNotice()
    await store.refresh()
    XCTAssertTrue(store.isPro, "An explicit retry can recheck the purchase.")
    await store.rejectProof(try XCTUnwrap(store.proofJWS))
    await store.restore()
    XCTAssertTrue(store.isPro, "An explicit restore can recheck the purchase.")
    XCTAssertNil(store.notice)
    let annualPurchase = try XCTUnwrap(session.allTransactions().last)
    try session.refundTransaction(identifier: annualPurchase.identifier)
    try await waitUntil { !store.isPro }

    session.clearTransactions()
    await store.refresh()
    session.askToBuyEnabled = true
    await store.loadProducts()
    await store.purchase(.monthly)
    XCTAssertEqual(store.notice, .pending)
    XCTAssertFalse(store.isPro)
    await store.purchase(.monthly)
    XCTAssertEqual(session.allTransactions().count, 1, "Ask to Buy must not start a second request.")
    let pending = try XCTUnwrap(session.allTransactions().last)
    try session.approveAskToBuyTransaction(identifier: pending.identifier)
    try await waitUntil { store.isPro && store.notice == nil }
  }

  private func waitUntil(
    file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool
  ) async throws {
    for _ in 0..<300 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTFail("Timed out waiting for a StoreKit transition.", file: file, line: line)
    throw CancellationError()
  }
}
