import RunCore
import StoreKit
import SwiftUI

/// Used after onboarding and on every free entry to Chat. Only an explicit
/// Chat entry supplies a continuation. Closing the offer abandons that intent.
struct ProPaywall: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var textSize
  @EnvironmentObject private var store: ProStore
  @EnvironmentObject private var chat: ChatModel
  @State private var choice: ProStore.PlanKind = .annual
  @State private var showHistory = false
  @State private var manage = false
  @State private var closed = false
  let onUnlock: () -> Void

  init(onUnlock: @escaping () -> Void = {}) { self.onUnlock = onUnlock }

  private var trial: Bool { choice == .annual && store.trialEligible }

  private func price(_ kind: ProStore.PlanKind) -> String? {
    #if DEBUG
      if AppRuntime.isFixture { return kind == .annual ? "$44.99" : "$5.99" }
    #endif
    return store.plans[kind]?.displayPrice
  }

  private var discount: Int? {
    #if DEBUG
      if AppRuntime.isFixture {
        return ProStore.savingsPercent(monthly: Decimal(599) / 100, annual: Decimal(4499) / 100)
      }
    #endif
    guard let month = store.plans[.monthly], let year = store.plans[.annual],
      month.priceFormatStyle.currencyCode == year.priceFormatStyle.currencyCode else { return nil }
    return ProStore.savingsPercent(monthly: month.price, annual: year.price)
  }

  private func close(unlocked: Bool) {
    guard !closed else { return }
    closed = true
    dismiss()
    if unlocked { onUnlock() }
  }

  var body: some View {
    GeometryReader { proxy in
      let compact = proxy.size.height < 740 && !textSize.isAccessibilitySize
      paywall(compact: compact)
    }
  }

  private func paywall(compact: Bool) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 7) {
        // Leave room for the iPad window controls in compatibility mode.
        if compact { Spacer(minLength: 48) }
        Text("RUNNER").font(.headline.bold().italic()).tracking(1.4)
        Text("PRO").font(.caption.bold().italic()).padding(.horizontal, 7).padding(.vertical, 3)
          .foregroundStyle(.black).background(RunnerStyle.accent, in: Capsule())
        Spacer()
        Button { close(unlocked: false) } label: {
          Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 36, height: 36)
            .background(RunnerStyle.elevated, in: Circle()).frame(width: 44, height: 44)
        }.buttonStyle(.plain).accessibilityLabel("Pro.close".localized)
          .accessibilityIdentifier("pro.close")
      }.padding(.horizontal, 22).padding(.top, 6)
      GeometryReader { proxy in
        let scrollAll = textSize.isAccessibilitySize || proxy.size.height < 590
        VStack(spacing: 0) {
          ScrollView {
            VStack(alignment: .leading, spacing: compact ? 8 : 18) {
              introduction(compact: compact)
              if chat.hasSavedChats {
                Button { showHistory = true } label: {
                  Label("Pro.saved".localized, systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.bold()).frame(minHeight: 44)
                }.accessibilityIdentifier("pro.saved")
              }
              if store.isChecking || store.isLoading && price(choice) == nil {
                ProgressView("Pro.loading".localized).frame(maxWidth: .infinity).padding(.vertical, 20)
              } else if price(.annual) != nil && price(.monthly) != nil {
                VStack(spacing: compact ? 8 : 10) {
                  option(.annual, compact: compact)
                  option(.monthly, compact: compact)
                }.disabled(store.isBusy)
              }
              if let notice = store.notice {
                Text(notice.message).font(.subheadline).foregroundStyle(RunnerStyle.accent)
                  .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("pro.notice")
              }
              if scrollAll { checkout }
            }.padding(.horizontal, 22).padding(.vertical, compact ? 4 : 10)
              .frame(maxWidth: 540, minHeight: proxy.size.height - (scrollAll ? 0 : 260), alignment: .top)
              .frame(maxWidth: .infinity)
          }.scrollBounceBehavior(.basedOnSize)
          if !scrollAll { checkout.padding(.horizontal, 22).padding(.top, 8).frame(maxWidth: 540) }
        }
      }
    }
    .background(RunnerStyle.background.ignoresSafeArea())
    .foregroundStyle(.white).tint(RunnerStyle.accent).preferredColorScheme(.dark)
    .sheet(isPresented: $showHistory) { SavedChatsView() }
    .manageSubscriptionsSheet(isPresented: $manage)
    .onChange(of: store.isPro, initial: true) { _, active in
      if active { close(unlocked: true) }
    }
    .task {
      guard !store.isPro, !store.isLoading, !store.isChecking else { return }
      await store.loadProducts()
    }
  }

  private func introduction(compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: compact ? 8 : 14) {
      ZStack(alignment: .leading) {
        ProTrack().frame(height: 106).scaleEffect(compact ? 0.64 : 1, anchor: .trailing)
          .frame(height: compact ? 68 : 106).accessibilityHidden(true)
        Text("Pro.headline".localized)
          .font(.system(compact ? .title2 : .largeTitle, weight: .black).width(.condensed).italic())
          .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("pro.title")
      }
      benefit("chart.xyaxis.line", "Pro.analysis")
      benefit("figure.run", "Pro.training")
      benefit("bubble.left.and.bubble.right", "Pro.limit")
      Text("Pro.disclosure".localized).font(.footnote).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func benefit(_ symbol: String, _ key: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).font(.body.weight(.medium))
        .foregroundStyle(RunnerStyle.accent).frame(width: 24).accessibilityHidden(true)
      Text(key.localized).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func option(_ kind: ProStore.PlanKind, compact: Bool) -> some View {
    let selected = kind == choice
    let annual = kind == .annual
    let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
      : AnyLayout(HStackLayout(spacing: 10))
    return Button { choice = kind } label: {
      HStack(spacing: 12) {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.title3).foregroundStyle(selected ? RunnerStyle.accent : RunnerStyle.muted)
        layout {
          VStack(alignment: .leading, spacing: 3) {
            Text((annual ? "Pro.annual" : "Pro.monthly").localized).font(.headline)
            if annual, let discount {
              Text("Pro.save".localized(discount)).font(.caption.weight(.semibold))
                .foregroundStyle(RunnerStyle.accent)
            }
          }
          if !textSize.isAccessibilitySize { Spacer(minLength: 0) }
          Text(price(kind) ?? "").font(RunnerStyle.metricFont(.title2)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.horizontal, 16).padding(.vertical, compact ? 7 : 12).frame(minHeight: compact ? 54 : 66)
      .background(selected ? RunnerStyle.accent.opacity(0.075) : RunnerStyle.surface, in: RoundedRectangle(cornerRadius: 16))
      .overlay { RoundedRectangle(cornerRadius: 16).stroke(selected ? RunnerStyle.accent : RunnerStyle.border, lineWidth: selected ? 2 : 1) }
    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier(annual ? "pro.annual" : "pro.monthly")
  }

  private var requiresCheck: Bool {
    store.notice == .checkingPurchase || store.notice == .verificationFailed
  }

  private var checkout: some View {
    VStack(spacing: 9) {
      if let price = price(choice), !requiresCheck {
        Text((trial ? "Pro.trialTerms" : choice == .annual ? "Pro.annualTerms" : "Pro.monthlyTerms").localized(price))
          .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
          .font(.footnote).foregroundStyle(RunnerStyle.muted)
          .accessibilityIdentifier("pro.terms")
        Button {
          let selected = choice
          Task { await store.purchase(selected) }
        } label: {
          HStack {
            if store.isBusy { ProgressView().tint(.black) }
            Text((trial ? "Pro.try" : "Pro.subscribe").localized)
          }.frame(maxWidth: .infinity, minHeight: 28)
        }.buttonStyle(RunnerPrimaryButtonStyle())
          .disabled(store.isBusy || store.isChecking || store.isLoading || store.notice == .pending)
          .accessibilityIdentifier("pro.subscribe")
      } else if !store.isChecking && !store.isLoading {
        Button {
          store.clearNotice()
          Task { await store.refresh(); await store.loadProducts() }
        } label: {
          Text("Pro.retry".localized).frame(maxWidth: .infinity)
        }.buttonStyle(RunnerSecondaryButtonStyle()).disabled(store.isBusy)
      }
      let links = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0))
        : AnyLayout(HStackLayout(spacing: 20))
      VStack(spacing: 0) {
        links {
          Button("Pro.restore".localized) { Task { await store.restore() } }
            .disabled(store.isBusy).frame(minHeight: 44).accessibilityIdentifier("pro.restore")
          Button("Pro.manage".localized) { manage = true }.frame(minHeight: 44)
        }
        links {
          Link("Common.Link.privacy.text".localized, destination: ReleaseLinks.privacy).frame(minHeight: 44)
          Link("Common.Link.terms.text".localized, destination: ReleaseLinks.terms).frame(minHeight: 44)
        }
      }.font(.footnote.weight(.medium)).foregroundStyle(RunnerStyle.muted)
    }.frame(maxWidth: .infinity)
  }
}

private extension ProStore.Notice {
  var message: String {
    switch self {
    case .pending: "Pro.pending".localized
    case .purchaseFailed: "Pro.purchaseError".localized
    case .restoreFailed: "Pro.restoreError".localized
    case .nothingToRestore: "Pro.none".localized
    case .unavailable: "Pro.offline".localized
    case .verificationFailed, .checkingPurchase: "Pro.check".localized
    }
  }
}

/// Track lanes curve behind the title and fade before reaching its text.
private struct ProTrack: View {
  var body: some View {
    Canvas { context, size in
      let w = size.width, h = size.height
      for lane in 0..<7 {
        let inset = CGFloat(lane) * 6
        var path = Path()
        path.move(to: CGPoint(x: w * 0.38, y: h + 42 - inset))
        path.addLine(to: CGPoint(x: w - 41, y: h - 6 - inset))
        path.addCurve(to: CGPoint(x: w - 65, y: 8 + inset),
                      control1: CGPoint(x: w + 16 - inset, y: h - 20 - inset),
                      control2: CGPoint(x: w + 7 - inset, y: -8 + inset))
        path.addLine(to: CGPoint(x: w * 0.36, y: 42 + inset))
        context.stroke(path, with: .color(RunnerStyle.accent.opacity(lane == 2 ? 1 : 0.47)),
                       lineWidth: lane == 2 ? 4 : 1.2)
      }
    }.mask(LinearGradient(colors: [.clear, .white], startPoint: UnitPoint(x: 0.50, y: 0.5), endPoint: .trailing))
      .clipped()
  }
}
