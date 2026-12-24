import {
  AppStoreServerAPIClient, Environment, InAppOwnershipType, SignedDataVerifier, Status, Type,
  VerificationException, VerificationStatus, type JWSTransactionDecodedPayload,
} from '@apple/app-store-server-library';
import {readFileSync} from 'node:fs';
import {createPrivateKey} from 'node:crypto';
import {APIError} from './contracts.js';

const BUNDLE = 'com.run.mdo.analyze.track';
const APP_ID = 6818808161;
const PRODUCTS = new Set([`${BUNDLE}.pro.monthly`, `${BUNDLE}.pro.annual`]);

type StoreEnvironment = Environment.SANDBOX | Environment.PRODUCTION;
type Verifier = Pick<SignedDataVerifier, 'verifyAndDecodeTransaction' | 'verifyAndDecodeRenewalInfo'>;
type StatusClient = Pick<AppStoreServerAPIClient, 'getAllSubscriptionStatuses'>;
export type VerifyPro = (transaction: string) => Promise<string>;

export function proRequired() {
  return new APIError('PRO_REQUIRED', 403, 'An active Runner Pro subscription is required.');
}

function unavailable() {
  return new APIError('VERIFICATION_UNAVAILABLE', 503, 'Subscription verification is temporarily unavailable.');
}

function runnerSubscription(tx: JWSTransactionDecodedPayload, environment: StoreEnvironment) {
  return tx.environment === environment && tx.bundleId === BUNDLE && PRODUCTS.has(tx.productId ?? '')
    && tx.type === Type.AUTO_RENEWABLE_SUBSCRIPTION && tx.inAppOwnershipType === InAppOwnershipType.PURCHASED
    && tx.revocationDate == null && !tx.isUpgraded && !!tx.subscriptionGroupIdentifier
    && !!tx.originalTransactionId && !!tx.transactionId;
}

// Treat a purchase JWS as a credential: never log it, accept an unsigned ID, or put
// billing data in the prompt. Check Apple before every admission, including replays.
export function subscriptionVerifier(
  environment: StoreEnvironment, verifier: Verifier, client: StatusClient, clock = Date.now,
): VerifyPro {
  return async proof => {
    let purchase: JWSTransactionDecodedPayload;
    try {
      purchase = await verifier.verifyAndDecodeTransaction(proof);
    } catch (error) {
      if (error instanceof VerificationException && error.status !== VerificationStatus.RETRYABLE_VERIFICATION_FAILURE) {
        throw proRequired();
      }
      throw unavailable();
    }
    if (!runnerSubscription(purchase, environment)) throw proRequired();
    if (!purchase.appTransactionId) throw unavailable();

    try {
      const result = await client.getAllSubscriptionStatuses(purchase.originalTransactionId!);
      if (result.bundleId !== BUNDLE || result.environment !== environment
        || (environment === Environment.PRODUCTION && result.appAppleId !== APP_ID)) throw unavailable();

      const group = result.data?.find(group => group.subscriptionGroupIdentifier === purchase.subscriptionGroupIdentifier);
      const status = group?.lastTransactions?.find(item => item.originalTransactionId === purchase.originalTransactionId);
      // Status can lag a new purchase. Fail closed, but don't sell the runner Pro a second time.
      if (!status?.signedTransactionInfo || !status.status) throw unavailable();
      if (status.status !== Status.ACTIVE && status.status !== Status.BILLING_GRACE_PERIOD) throw proRequired();

      const current = await verifier.verifyAndDecodeTransaction(status.signedTransactionInfo);
      if (!runnerSubscription(current, environment)
        || current.originalTransactionId !== purchase.originalTransactionId
        || current.subscriptionGroupIdentifier !== purchase.subscriptionGroupIdentifier
        || current.appTransactionId !== purchase.appTransactionId) throw proRequired();

      if (status.status === Status.ACTIVE) {
        if (!current.expiresDate || current.expiresDate <= clock()) throw proRequired();
      } else {
        if (!status.signedRenewalInfo) throw unavailable();
        const renewal = await verifier.verifyAndDecodeRenewalInfo(status.signedRenewalInfo);
        if (renewal.environment !== environment || renewal.originalTransactionId !== current.originalTransactionId
          || renewal.productId !== current.productId || !renewal.gracePeriodExpiresDate
          || renewal.gracePeriodExpiresDate <= clock()) throw proRequired();
      }
      // QuotaStore hashes this namespace before using it in any Firestore path or value.
      return ['runner-pro', environment, BUNDLE, current.appTransactionId].join('\0');
    } catch (error) {
      if (error instanceof APIError) throw error;
      // Do not expose Apple API errors, keys, signed payloads or account details.
      throw unavailable();
    }
  };
}

export function appleEnvironment(name: string): StoreEnvironment {
  if (name === Environment.SANDBOX || name === Environment.PRODUCTION) return name;
  throw new Error('APPLE_ENVIRONMENT must be Production or Sandbox.');
}

export function appleVerifier(
  environment: StoreEnvironment, issuerID: string, keyID: string, privateKey: string,
): VerifyPro {
  const key = createPrivateKey(privateKey);
  if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') {
    throw new Error('An Apple In-App Purchase signing key is required.');
  }
  const root = readFileSync(new URL('../certs/AppleRootCA-G3.cer', import.meta.url));
  const verifier = new SignedDataVerifier([root], true, environment, BUNDLE,
    environment === Environment.PRODUCTION ? APP_ID : undefined);
  const client = new AppStoreServerAPIClient(privateKey, keyID, issuerID, BUNDLE, environment);
  return subscriptionVerifier(environment, verifier, client);
}
