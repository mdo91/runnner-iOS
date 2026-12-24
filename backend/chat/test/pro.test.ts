import assert from 'node:assert/strict';
import {generateKeyPairSync, randomUUID} from 'node:crypto';
import test from 'node:test';
import {
  Environment, InAppOwnershipType, Status, Type, VerificationException, VerificationStatus,
  type JWSRenewalInfoDecodedPayload, type JWSTransactionDecodedPayload, type StatusResponse,
} from '@apple/app-store-server-library';
import {appleEnvironment, appleVerifier, proRequired, subscriptionVerifier} from '../src/apple.js';
import {createApp} from '../src/app.js';
import {chatAuth} from '../src/auth.js';
import {CONSENT_VERSION, type ChatProvider} from '../src/contracts.js';
import {actorKey, MemoryDocuments, QuotaStore} from '../src/store.js';

const now = Date.UTC(2026, 11, 24, 18);
const bundleId = 'com.run.mdo.analyze.track';
const monthly = bundleId + '.pro.monthly', annual = bundleId + '.pro.annual';
const appAppleId = 6818808161;
const environment = Environment.SANDBOX;
const proof = 'synthetic-transaction-proof';

function appleFixture() {
  const purchase: JWSTransactionDecodedPayload = {
    environment, bundleId, transactionId: '11', originalTransactionId: '10', appTransactionId: 'account-123',
    subscriptionGroupIdentifier: 'runner-group', productId: monthly, expiresDate: now + 1000,
    type: Type.AUTO_RENEWABLE_SUBSCRIPTION, inAppOwnershipType: InAppOwnershipType.PURCHASED,
  };
  const current = {...purchase, transactionId: '12'};
  const renewal: JWSRenewalInfoDecodedPayload = {
    environment, originalTransactionId: '10', productId: monthly, gracePeriodExpiresDate: now + 1000,
  };
  const item = {
    status: Status.ACTIVE, originalTransactionId: '10', signedTransactionInfo: 'latest', signedRenewalInfo: 'renewal',
  };
  const response: StatusResponse = {
    bundleId, appAppleId, environment,
    data: [{subscriptionGroupIdentifier: 'runner-group', lastTransactions: [item]}],
  };
  let statusCalls = 0;
  const verifier = {
    verifyAndDecodeTransaction: async (jws: string) => {
      if (jws === 'offline') throw new VerificationException(VerificationStatus.RETRYABLE_VERIFICATION_FAILURE);
      if (jws === proof) return purchase;
      if (jws === 'latest') return current;
      throw new VerificationException(VerificationStatus.VERIFICATION_FAILURE);
    },
    verifyAndDecodeRenewalInfo: async (jws: string) => {
      if (jws !== 'renewal') throw new VerificationException(VerificationStatus.VERIFICATION_FAILURE);
      return renewal;
    },
  };
  const client = {
    getAllSubscriptionStatuses: async (id: string) => {
      statusCalls++;
      assert.equal(id, '10');
      return response;
    },
  };
  const check = subscriptionVerifier(environment, verifier, client, () => now);
  return {check, purchase, current, renewal, item, response, verifier, client, statusCalls: () => statusCalls};
}

test('official verifier rejects an unsigned ID and prevents use of the Xcode verifier on the service', async () => {
  assert.throws(() => appleEnvironment('Xcode'));
  assert.throws(() => appleEnvironment('LocalTesting'));
  const key = generateKeyPairSync('ec', {namedCurve: 'prime256v1'}).privateKey.export({format:'pem',type:'pkcs8'});
  const check = appleVerifier(appleEnvironment('Sandbox'), 'test-issuer', 'test-key', key.toString());
  await assert.rejects(check('10'), {code:'PRO_REQUIRED'});
});

test('renewing, changing plan or restoring with a different transaction preserves the Apple quota identity', async () => {
  const f = appleFixture();
  const first = await f.check(proof);
  f.purchase.productId = f.current.productId = annual;
  f.purchase.transactionId = '13';
  f.current.transactionId = '14';
  assert.equal(await f.check(proof), first);
  f.purchase.appTransactionId = f.current.appTransactionId = 'another-account';
  assert.notEqual(await f.check(proof), first);
  f.purchase.appTransactionId = f.current.appTransactionId = 'account-123';
  f.purchase.environment = f.current.environment = f.response.environment = Environment.PRODUCTION;
  const production = subscriptionVerifier(Environment.PRODUCTION, f.verifier, f.client, () => now);
  assert.notEqual(await production(proof), first);
  f.response.appAppleId = 1;
  await assert.rejects(production(proof), {code:'VERIFICATION_UNAVAILABLE'});
});

test('invalid device proof never reaches the status API; an Apple outage is distinct from a lapsed plan', async () => {
  for (const values of [
    {productId:'other.product'}, {type:Type.CONSUMABLE}, {bundleId:'different.app'},
    {environment:Environment.PRODUCTION}, {isUpgraded:true}, {revocationDate:now},
    {inAppOwnershipType:InAppOwnershipType.FAMILY_SHARED}, {originalTransactionId:undefined},
  ]) {
    const f = appleFixture();
    Object.assign(f.purchase, values);
    await assert.rejects(f.check(proof), {code:'PRO_REQUIRED'});
    assert.equal(f.statusCalls(), 0);
  }
  const f = appleFixture();
  await assert.rejects(f.check('invalid'), {code:'PRO_REQUIRED'});
  await assert.rejects(f.check('offline'), {code:'VERIFICATION_UNAVAILABLE'});
  f.client.getAllSubscriptionStatuses = async () => { throw new Error('Store unavailable'); };
  await assert.rejects(f.check(proof), {code:'VERIFICATION_UNAVAILABLE', status:503});
});

test('the latest signed transaction must belong to this user, subscription, group and product', async () => {
  for (const values of [
    {appTransactionId:'other-account'}, {originalTransactionId:'987'}, {subscriptionGroupIdentifier:'other-group'},
    {productId:'other.product'}, {expiresDate:now}, {revocationDate:now}, {isUpgraded:true},
  ]) {
    const f = appleFixture();
    Object.assign(f.current, values);
    await assert.rejects(f.check(proof), {code:'PRO_REQUIRED'});
  }
  for (const status of [Status.REVOKED,Status.EXPIRED,Status.BILLING_RETRY]) {
    const f = appleFixture();
    f.item.status = status;
    await assert.rejects(f.check(proof), {code:'PRO_REQUIRED'});
  }
  const f = appleFixture();
  f.item.signedTransactionInfo = 'unsigned';
  await assert.rejects(f.check(proof), {code:'VERIFICATION_UNAVAILABLE'});
});

test('past expiration requires matching, verified, unexpired billing grace', async () => {
  const f = appleFixture();
  f.current.expiresDate = f.purchase.expiresDate = now - 1;
  f.item.status = Status.BILLING_GRACE_PERIOD;
  await f.check(proof);
  f.renewal.gracePeriodExpiresDate = now;
  await assert.rejects(f.check(proof), {code:'PRO_REQUIRED'});
  f.renewal.gracePeriodExpiresDate = now + 1000;
  f.renewal.originalTransactionId = 'different';
  await assert.rejects(f.check(proof), {code:'PRO_REQUIRED'});
  f.item.signedRenewalInfo = 'unsigned';
  await assert.rejects(f.check(proof), {code:'VERIFICATION_UNAVAILABLE'});
});

const attestation = {'x-firebase-appcheck':'runner-app'};
const headers = {...attestation, 'x-runner-transaction':proof, 'x-runner-deletion-key':randomUUID()};
function message() {
  return {
    conversationId:randomUUID(), requestId:randomUUID(), prompt:'Help me run 5km', history:[],
    profile:{ageYears:27,heightCm:165,weightKg:60,heightUnit:'cm',weightUnit:'kg'},
    language:'en', consentVersion:CONSENT_VERSION,
  };
}

function service() {
  const documents = new MemoryDocuments();
  const store = new QuotaStore(documents, () => now, 1, true);
  let active = true, verifications = 0;
  const auth = chatAuth('runner-app', environment, {
    appCheck:async token => token,
    legacyToken:async token => ({uid:token, provider: token === 'old-user' ? 'apple.com' : 'anonymous'}),
  }, async jws => {
    verifications++;
    if (!active || jws !== proof) throw proRequired();
    return 'runner-apple-id';
  });
  const calls: unknown[] = [];
  const usage = {inputTokens:1,outputTokens:1,costUsd:0.001};
  const provider: ChatProvider = {
    classify:async request => { calls.push(request);return {allowed:true,usage}; },
    answer:async request => { calls.push(request);return {reply:'Private advice',usage}; },
  };
  const app = createApp({auth,provider,store});
  const post = (tokens:Record<string,string>,payload=message()) =>
    app.inject({method:'POST',url:'/v1/chat/messages',headers:tokens,payload});
  const remove = (tokens:Record<string,string>) =>
    app.inject({method:'DELETE',url:'/v1/chat/data',headers:tokens});
  return {app,post,remove,store,documents,calls,expire:()=>{active=false;},verifications:()=>verifications};
}

test('App Check plus Pro replaces sign-in; legacy bearer, deletion key and wrong app cannot send', async t => {
  const f = service();
  t.after(() => f.app.close());
  assert.equal((await f.post({...headers,'x-firebase-appcheck':'wrong-app'})).json().error.code,'APP_CHECK_INVALID');
  assert.equal((await f.post({...attestation,authorization:'Bearer old-user'})).json().error.code,'PRO_REQUIRED');
  assert.equal((await f.post({...headers,'x-runner-transaction':''})).json().error.code,'PRO_REQUIRED');
  assert.equal((await f.post({...headers,'x-runner-deletion-key':'invalid'})).statusCode,400);
  assert.equal(f.verifications(),0);
  assert.equal(f.documents.data.size,0);
  const request = message();
  assert.equal((await f.post(headers,request)).statusCode,200);
  assert.deepEqual(f.calls,[request,request]);
  assert.match((await f.post(headers,request)).body,/"replayed":true/);
  f.expire();
  assert.equal((await f.post(headers,request)).statusCode,403);
  assert.equal(f.verifications(),3);
  assert.equal(f.calls.length,2);
  const stored = JSON.stringify([...f.documents.data]);
  for (const secret of [proof,'runner-apple-id',headers['x-runner-deletion-key']]) assert.ok(!stored.includes(secret));
  assert.ok(f.documents.data.has('chatBudgets/sandbox-2026-12-01'));
  assert.ok(!f.documents.data.has('chatBudgets/2026-12-01'));
});

test('a device can clear only its own cached replies without Pro, without changing another device or quota', async t => {
  const f = service();
  t.after(() => f.app.close());
  const second = {...headers,'x-runner-deletion-key':randomUUID()};
  const firstMessage = message(), secondMessage = message();
  await f.post(headers,firstMessage);
  assert.equal((await f.post(second,firstMessage)).statusCode,409);
  await f.post(second,secondMessage);
  const erase = {...attestation,'x-runner-deletion-key':headers['x-runner-deletion-key'].toUpperCase()};
  assert.equal((await f.remove({...erase,'x-firebase-appcheck':'wrong-app'})).statusCode,401);
  assert.equal((await f.remove(erase)).statusCode,204);
  assert.equal((await f.post(headers,firstMessage)).json().error.code,'DATA_CLEARED');
  assert.match((await f.post(second,secondMessage)).body,/"replayed":true/);
  assert.equal((await f.post({...headers,'x-runner-deletion-key':randomUUID()})).json().error.code,'RATE_LIMIT');
  f.expire();
  assert.equal((await f.remove(erase)).statusCode,204);
  const before = f.verifications();
  assert.equal((await f.remove({...attestation,'x-runner-deletion-key':second['x-runner-deletion-key']})).statusCode,204);
  assert.equal(f.verifications(),before);
  assert.ok(!JSON.stringify([...f.documents.data]).includes('Private advice'));
  assert.equal(f.documents.data.get('chatUsers/'+actorKey('runner-apple-id'))?.dayCount,2);
});

test('a rotated installation can retry a cleared receipt only with a new request ID', async t => {
  const f = service();
  t.after(() => f.app.close());
  const rotated = {...headers,'x-runner-deletion-key':randomUUID()};
  const original = message();
  assert.equal((await f.post(headers,original)).statusCode,200);
  assert.equal((await f.post(rotated,original)).json().error.code,'REQUEST_CONFLICT');
  assert.equal((await f.remove(headers)).statusCode,204);
  const stale = await f.post(rotated,original);
  assert.equal(stale.statusCode,409);
  assert.equal(stale.json().error.code,'DATA_CLEARED');
  assert.doesNotMatch(stale.body,/Private advice/);
  assert.equal(f.calls.length,2);
  assert.equal(f.documents.data.get('chatUsers/'+actorKey('runner-apple-id'))?.dayCount,1);
  const replacement = {...original,requestId:randomUUID()};
  assert.match((await f.post(rotated,replacement)).body,/"replayed":false/);
  assert.match((await f.post(rotated,replacement)).body,/"replayed":true/);
  assert.equal(f.calls.length,4);
  assert.equal(f.documents.data.get('chatUsers/'+actorKey('runner-apple-id'))?.dayCount,2);
});

test('retiring a deletion key blocks late requests and suppresses in-flight output', async () => {
  const f = service();
  const request = await f.store.begin('user',randomUUID(),'body','device');
  await f.store.startAnswer(request);
  await f.store.clearInstallation('device');
  assert.equal(await f.store.current(request),false);
  assert.equal(await f.store.finish(request,{reply:'Late reply',usageKnown:true}),false);
  assert.equal(f.documents.data.get(request.requestPath)?.reply,undefined);
  await f.store.clearInstallation('unused');
  await assert.rejects(f.store.begin('user',randomUUID(),'body','unused'),{code:'DATA_CLEARED'});
  const rotated = await f.store.begin('user',randomUUID(),'body','rotated');
  await f.store.startAnswer(rotated);
  await f.store.finish(rotated,{reply:'Fresh',usageKnown:true});
  await f.store.clearInstallation('device');
  assert.equal(f.documents.data.get(rotated.requestPath)?.reply,'Fresh');
  assert.equal(f.documents.data.get('chatUsers/'+actorKey('user'))?.dayCount,2);
  await f.app.close();
});

test('authenticated legacy cleanup remains available, while Pro-only usage survives data deletion', async t => {
  const f = service();
  t.after(() => f.app.close());
  const old = await f.store.begin('old-user',randomUUID(),'body');
  await f.store.finish(old,{reply:'Older history',usageKnown:true});
  assert.equal((await f.remove({...attestation,authorization:'Bearer guest'})).statusCode,401);
  assert.equal(f.documents.data.get(old.requestPath)?.reply,'Older history');
  assert.equal((await f.remove({...attestation,authorization:'Bearer old-user'})).statusCode,204);
  assert.equal(f.documents.data.get(old.requestPath)?.reply,undefined);
  f.documents.data.set('chatUsers/'+actorKey('runner-apple-id'),{epoch:0,day:'2026-12-24',dayCount:40});
  const response = await f.post(headers);
  assert.equal(response.statusCode,429);
  assert.deepEqual(response.json().error, {
    code:'DAILY_LIMIT', message:'The 40-message daily limit has been reached.',resetAt:'2026-12-25T00:00:00.000Z',
  });
  assert.deepEqual(f.calls,[]);
});
