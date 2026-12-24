import StoreKit
import XCTest

@MainActor final class ProStoreIdentityTests: XCTestCase {
  func testHistoryIdentityIsStableAndIsolatedBetweenOwnersAndStores() throws {
    XCTAssertNil(ProStore.owner(for: "", environment: .production))
    let owner = try XCTUnwrap(ProStore.owner(for: "app-transaction-a", environment: .production))
    XCTAssertTrue(owner.hasPrefix("pro."))
    XCTAssertFalse(owner.contains("app-transaction-a"))
    XCTAssertEqual(owner, ProStore.owner(for: "app-transaction-a", environment: .production))
    XCTAssertNotEqual(owner, ProStore.owner(for: "app-transaction-b", environment: .production))
    XCTAssertNotEqual(owner, ProStore.owner(for: "app-transaction-a", environment: .sandbox))
  }

  func testSavingsAcrossStorefrontsRoundDownWithoutOverflow() {
    for (month, year) in [(599, 4499), (39999, 299999)] {
      XCTAssertEqual(ProStore.savingsPercent(monthly: Decimal(month) / 100, annual: Decimal(year) / 100), 37)
    }
    XCTAssertNil(ProStore.savingsPercent(monthly: 0, annual: 1))
    XCTAssertNil(ProStore.savingsPercent(monthly: 1, annual: 0))
    XCTAssertNil(ProStore.savingsPercent(monthly: 1, annual: 12))
    XCTAssertNil(ProStore.savingsPercent(monthly: 1, annual: 13))
  }

  func testBeforeFirstVerificationNothingAuthorizesChat() {
    let store = ProStore(useAppFixtures: false)
    XCTAssertTrue(store.isChecking)
    XCTAssertTrue(store.plans.isEmpty)
    XCTAssertNil(store.ownerID)
    XCTAssertNil(store.proofJWS)
    XCTAssertNil(store.isSandboxPurchase)
    XCTAssertFalse(store.isPro)
    XCTAssertFalse(store.trialEligible)
  }
}
