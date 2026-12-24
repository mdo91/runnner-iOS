import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import test from 'node:test';
import type {FastifyRequest} from 'fastify';
import type OpenAI from 'openai';
import {createApp} from '../src/app.js';
import {coachGuestAuth, type CoachGuestAuth} from '../src/coach-auth.js';
import {
  COACH_CONSENT_VERSION, coachResponseSchema, type CoachProvider, type CoachRequest, type CoachResponse,
} from '../src/coach-contracts.js';
import {OpenAICoachProvider} from '../src/coach-provider.js';
import {APIError, type ChatProvider} from '../src/contracts.js';
import {ProviderFailure} from '../src/provider.js';
import {budgetCycle, MemoryDocuments, QuotaStore} from '../src/store.js';

const day = 86_400_000;
const usage = {inputTokens: 30, outputTokens: 25, costUsd: 0.001};
const receiptKey = 'runner-test-only-key-for-hmac-receipts';
const deletionKey = 'runner-test-only-key-for-hmac-deletions';
const createDraft: CoachResponse = {
  intent: {
    type: 'create_plan', goal: 'half_marathon', raceDate: null,
    availableWeekdays: [2, 4, 7], longRunWeekday: 7, minutesPerRun: 45,
  },
};
const clarification: CoachResponse = {intent: {type: 'clarify', question: 'Which workout would you like to edit?'}};
const request = (overrides: Partial<CoachRequest> = {}) => ({
  requestId: randomUUID(),
  message: 'Please create a half marathon plan for Tuesday, Thursday, and Sunday.',
  language: 'en',
  consentVersion: COACH_CONSENT_VERSION,
  ...overrides,
});

function fixture(opts: {auth?: CoachGuestAuth; provider?: CoachProvider; enabled?: boolean} = {}) {
  let now = Date.UTC(2026, 11, 12, 12);
  const documents = new MemoryDocuments();
  const store = new QuotaStore(documents, () => now);
  const deleted: string[] = [];
  const calls: unknown[] = [];
  const purposes: string[] = [];
  const auth: CoachGuestAuth = opts.auth ?? {
    authenticate: async (_request, purpose) => { purposes.push(purpose); return {uid: 'test-guest'}; },
    issueDeletionToken: () => 'fixture-deletion-token',
    deleteUser: async uid => { deleted.push(uid); },
  };
  const provider: CoachProvider = opts.provider ?? {
    draft: async input => { calls.push(input); return {response: createDraft, usage}; },
  };
  const legacyProvider: ChatProvider = {
    classify: async () => ({allowed: true, usage}),
    answer: async () => ({reply: 'A legacy reply.', usage}),
  };
  const app = createApp({
    auth: {
      message: async () => ({uid: 'test-guest', scope: 'test-installation'}),
      cleanup: async () => ({scope: 'test-installation'}),
    },
    provider: legacyProvider,
    store,
    coach: {auth, drafting: opts.enabled === false ? undefined : {receiptKey, provider}},
  });
  const enroll = (headers?: Record<string, string>) => app.inject({method: 'POST', url: '/v1/coach/session', headers});
  const post = (payload: object, headers?: Record<string, string>) => app.inject({method: 'POST', url: '/v1/coach/drafts', payload, headers});
  const remove = (headers?: Record<string, string>) => app.inject({method: 'DELETE', url: '/v1/coach/data', headers});
  return {app, enroll, post, remove, documents, store, deleted, calls, purposes, advance: (ms: number) => { now += ms; }, now: () => now};
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>(completion => { resolve = completion; });
  return {promise, resolve};
}

test('Coach uses only typed text and language, and retains no message, reply, or draft in receipts', async () => {
  const f = fixture();
  try {
    const body = request();
    assert.equal((await f.app.inject('/health')).json().coachReady, true);
    const answer = await f.post(body);
    assert.equal(answer.statusCode, 200);
    assert.equal(answer.headers['cache-control'], 'no-store');
    assert.deepEqual(answer.json(), createDraft);
    assert.deepEqual(f.calls, [{message: body.message, language: 'en'}]);
    assert.deepEqual(f.purposes, ['draft']);
    const receipt = [...f.documents.data.entries()].find(([key]) => key.startsWith('chatRequests/'))?.[1];
    assert.ok(receipt);
    assert.equal(receipt.state, 'completed');
    assert.match(receipt.hash, /^[0-9a-f]{64}$/);
    assert.equal(receipt.reply, undefined);
    const storage = JSON.stringify([...f.documents.data.entries()]);
    for (const text of ['test-guest', body.message, 'half_marathon', 'availableWeekdays', 'intent']) {
      assert.ok(!storage.includes(text));
    }
    const duplicate = await f.post(body);
    assert.equal(duplicate.statusCode, 409);
    assert.equal(duplicate.json().error.code, 'COACH_COMPLETED');
    const conflict = await f.post({...body, message: 'Please create a 5K plan.'});
    assert.equal(conflict.json().error.code, 'REQUEST_CONFLICT');
    assert.equal(f.calls.length, 1);
  } finally { await f.app.close(); }
});

test('Coach rejects missing consent, legacy consent, payload fields carrying health data, and invalid inputs', async () => {
  const f = fixture();
  try {
    for (const consentVersion of [undefined, 'openai-chat-2026-11-26']) {
      const r = await f.post({...request(), consentVersion});
      assert.equal(r.statusCode, 403);
      assert.equal(r.json().error.code, 'CONSENT_REQUIRED');
    }
    for (const overrides of [
      {workout: {distance: 5000}}, {history: []}, {profile: {ageYears: 20}},
      {planId: randomUUID()}, {message: ' '}, {message: 'x'.repeat(2001)}, {language: 'fr'},
    ]) {
      const r = await f.post({...request(), ...overrides});
      assert.equal(r.statusCode, 400);
      assert.equal(r.json().error.code, 'INVALID_REQUEST');
    }
    assert.equal(f.calls.length, 0);
    assert.equal(f.documents.data.size, 0);
  } finally { await f.app.close(); }
});

test('disabling Coach generation leaves legacy Chat and guest deletion available', async () => {
  const f = fixture({enabled: false});
  try {
    const health = (await f.app.inject('/health')).json();
    assert.equal(health.chatReady, true);
    assert.equal(health.coachReady, false);
    assert.equal((await f.post(request())).statusCode, 503);
    const session = await f.enroll();
    assert.equal(session.statusCode, 200);
    assert.equal(session.headers['cache-control'], 'no-store');
    assert.deepEqual(session.json(), {deletionToken: 'fixture-deletion-token'});
    assert.equal((await f.remove()).statusCode, 204);
    assert.deepEqual(f.purposes, ['session', 'delete']);
    assert.deepEqual(f.deleted, ['test-guest']);
    assert.equal(f.calls.length, 0);
  } finally { await f.app.close(); }
});

test('guests and legacy users with the same UID have separate request state and a shared service budget', async () => {
  const f = fixture();
  try {
    const body = request();
    const signedIn = await f.store.begin('test-guest', body.requestId, 'legacy-hash');
    await f.store.startAnswer(signedIn);
    assert.equal((await f.post(body)).statusCode, 200);
    assert.equal((await f.remove()).statusCode, 204);
    assert.equal(await f.store.finish(signedIn, {reply: 'Legacy response', usageKnown: true}), true);
    assert.equal((await f.store.begin('test-guest', body.requestId, 'legacy-hash')).replay, 'Legacy response');
    f.documents.data.set(`chatBudgets/${budgetCycle(f.now(), 26)}`, {spentUsd: 179.85, reservedUsd: 0});
    await f.store.begin('another-legacy-user', randomUUID(), 'legacy-reservation');
    await assert.rejects(
      f.store.beginCoachGuest('another-guest', randomUUID(), 'guest-fingerprint'),
      (error: unknown) => error instanceof APIError && error.code === 'BUDGET',
    );
  } finally { await f.app.close(); }
});

test('guest monthly and daily limits are independent from the legacy account', async () => {
  const f = fixture();
  try {
    for (let index = 0; index < 30; index++) {
      if (index > 0 && index % 5 === 0) {
        const limited = await f.post(request());
        assert.equal(limited.json().error.code, 'QUOTA');
        f.advance(day);
      }
      assert.equal((await f.post(request())).statusCode, 200);
      f.advance(60_000);
    }
    f.advance(day);
    const limited = await f.post(request());
    assert.equal(limited.statusCode, 429);
    assert.equal(limited.json().error.code, 'QUOTA');
    const legacy = await f.store.begin('test-guest', randomUUID(), 'legacy-hash');
    assert.ok(legacy);
  } finally { await f.app.close(); }
});

test('one guest draft runs at a time and deletion suppresses late output permanently', async () => {
  const started = deferred();
  const finish = deferred();
  const f = fixture({provider: {
    draft: async () => {
      started.resolve();
      await finish.promise;
      return {response: clarification, usage};
    },
  }});
  try {
    const body = request();
    const active = f.post(body);
    await started.promise;
    assert.equal((await f.post(body)).json().error.code, 'IN_PROGRESS');
    assert.equal((await f.post(request())).json().error.code, 'IN_PROGRESS');
    assert.equal((await f.remove()).statusCode, 204);
    finish.resolve();
    const response = await active;
    assert.equal(response.statusCode, 409);
    assert.equal(response.json().error.code, 'DATA_CLEARED');
    assert.equal((await f.post(request())).json().error.code, 'DATA_CLEARED');
    const receipt = [...f.documents.data.entries()].find(([key]) => key.startsWith('chatRequests/'))?.[1];
    assert.ok(receipt);
    assert.equal(receipt.hash, undefined);
    assert.equal(receipt.reply, undefined);
    assert.equal(receipt.settled, true);
  } finally { finish.resolve(); await f.app.close(); }
});

test('provider failures settle usage once and replay no private error information', async () => {
  let attempts = 0;
  const f = fixture({provider: {
    draft: async () => {
      attempts++;
      throw new ProviderFailure(usage);
    },
  }});
  try {
    const body = request();
    const failure = await f.post(body);
    assert.equal(failure.statusCode, 503);
    assert.equal(failure.json().error.code, 'PROVIDER_UNAVAILABLE');
    const terminal = await f.post(body);
    assert.equal(terminal.statusCode, 409);
    assert.equal(terminal.json().error.code, 'COACH_REQUEST_ENDED');
    assert.equal(attempts, 1);
    const totals = f.documents.data.get(`chatBudgets/${budgetCycle(f.now(), 26)}`);
    assert.equal(totals?.reservedUsd, 0);
    assert.equal(totals?.spentUsd, usage.costUsd);
  } finally { await f.app.close(); }
});

test('guest verifier checks App Check and anonymous identity, and only deletion may skip revocation lookup', async () => {
  const revocationChecks: boolean[] = [];
  const auth = coachGuestAuth('guest-project', 'guest-app', deletionKey, {
    appCheck: async token => token === 'attested' ? 'guest-app' : 'legacy-app',
    idToken: async (token, checkRevoked) => {
      revocationChecks.push(checkRevoked);
      if (token === 'other-project') {
        throw Object.assign(new Error('Wrong project audience'), {code: 'auth/argument-error'});
      }
      if (token === 'revoked-guest' && checkRevoked) {
        throw Object.assign(new Error('Revoked'), {code: 'auth/id-token-revoked'});
      }
      return {uid: 'guest', provider: token === 'guest-token' ? 'anonymous' : 'apple.com'};
    },
    deleteUser: async () => { throw Object.assign(new Error('Gone'), {code: 'auth/user-not-found'}); },
  });
  assert.equal((await auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer guest-token'},
  } as FastifyRequest, 'draft')).uid, 'guest');
  assert.equal((await auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer guest-token'},
  } as FastifyRequest, 'delete')).uid, 'guest');
  await assert.rejects(auth.authenticate({
    headers: {'x-firebase-appcheck': 'wrong', authorization: 'Bearer guest-token'},
  } as FastifyRequest, 'draft'), {code: 'APP_CHECK_INVALID'});
  await assert.rejects(auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer legacy-token'},
  } as FastifyRequest, 'draft'), {code: 'AUTH_INVALID'});
  await assert.rejects(auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer other-project'},
  } as FastifyRequest, 'draft'), {code: 'AUTH_INVALID'});
  await assert.rejects(auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer legacy-token'},
  } as FastifyRequest, 'session'), {code: 'AUTH_INVALID'});
  await assert.rejects(auth.authenticate({
    headers: {'x-firebase-appcheck': 'attested', authorization: 'Bearer revoked-guest'},
  } as FastifyRequest, 'session'), {code: 'AUTH_REVOKED'});
  assert.deepEqual(revocationChecks, [true, false, true, true, true, true]);
  await auth.deleteUser('guest');
});

test('an attested deletion credential survives guest token loss and a missed deletion response', async () => {
  const guests = new Set(['test-guest', 'unrelated-guest']);
  const deleted: string[] = [];
  const verifier = {
    appCheck: async (token: string) => token === 'attested' ? 'guest-app' : 'legacy-app',
    idToken: async (token: string, checkRevoked: boolean) => {
      if (token === 'expired') throw Object.assign(new Error('Expired'), {code: 'auth/id-token-expired'});
      if (checkRevoked && !guests.has(token)) throw Object.assign(new Error('Gone'), {code: 'auth/user-not-found'});
      return {uid: token, provider: 'anonymous'};
    },
    deleteUser: async (uid: string) => {
      if (!guests.delete(uid)) throw Object.assign(new Error('Gone'), {code: 'auth/user-not-found'});
      deleted.push(uid);
    },
  };
  const f = fixture({auth: coachGuestAuth('guest-project', 'guest-app', deletionKey, verifier)});
  const headers = (authorization: string, attestation = 'attested') => ({
    authorization, 'x-firebase-appcheck': attestation,
  });
  try {
    const guest = headers('Bearer test-guest');
    const body = request();
    const legacy = await f.store.begin('test-guest', body.requestId, 'legacy-hash');
    const session = await f.enroll(guest);
    assert.equal(session.statusCode, 200);
    assert.equal(session.headers['cache-control'], 'no-store');
    const {deletionToken} = session.json<{deletionToken: string}>();
    assert.equal((await f.post(body, guest)).statusCode, 200);

    const proof = headers(`CoachDeletion ${deletionToken}`);
    assert.equal((await f.enroll(proof)).json().error.code, 'AUTH_INVALID');
    assert.equal((await f.post(request(), proof)).json().error.code, 'AUTH_INVALID');
    assert.equal((await f.remove(headers(proof.authorization, 'wrong-app'))).json().error.code, 'APP_CHECK_INVALID');
    const wrongProject = coachGuestAuth('different-project', 'guest-app', deletionKey, verifier);
    const wrongApp = coachGuestAuth('guest-project', 'different-app', deletionKey, verifier);
    const [version, , signature] = deletionToken.split('.');
    const otherUID = Buffer.from('unrelated-guest').toString('base64url');
    for (const invalidToken of [
      wrongProject.issueDeletionToken('test-guest'),
      wrongApp.issueDeletionToken('test-guest'),
      `${version}.${otherUID}.${signature}`,
      `${deletionToken}=`,
    ]) {
      const invalid = await f.remove(headers(`CoachDeletion ${invalidToken}`));
      assert.equal(invalid.statusCode, 401);
      assert.equal(invalid.json().error.code, 'AUTH_INVALID');
    }
    assert.deepEqual(deleted, []);
    assert.equal((await f.remove(headers('Bearer expired'))).json().error.code, 'AUTH_EXPIRED');
    assert.equal((await f.remove(proof)).statusCode, 204);
    assert.equal((await f.enroll(guest)).json().error.code, 'AUTH_REVOKED');
    const cleared = structuredClone(f.documents.data);
    f.advance(60_000);
    const retry = await f.remove(proof);
    assert.equal(retry.statusCode, 204);
    assert.equal(retry.headers['cache-control'], 'no-store');
    assert.deepEqual(f.documents.data, cleared);
    assert.deepEqual(deleted, ['test-guest']);
    assert.equal(guests.has('unrelated-guest'), true);
    assert.equal(await f.store.finish(legacy, {reply: 'Legacy still works', usageKnown: true}), true);
    assert.equal((await f.store.begin('test-guest', body.requestId, 'legacy-hash')).replay, 'Legacy still works');
    assert.equal(JSON.stringify([...f.documents.data.entries()]).includes(deletionToken), false);
  } finally { await f.app.close(); }
});

test('only supported distances and bounded, unambiguous edit requests validate', () => {
  for (const goal of ['5k', '10k', 'half_marathon', 'marathon']) {
    assert.ok(coachResponseSchema.safeParse({intent: {...createDraft.intent, goal}}).success);
  }
  const target = {date: null, weekday: null, relative: 'next'};
  const move = {
    type: 'edit_plan', action: 'move', target,
    moveTo: {date: '2027-01-15', weekday: null, relative: null}, durationMinutes: null,
  };
  assert.ok(coachResponseSchema.safeParse({intent: move}).success);
  for (const intent of [
    {...createDraft.intent, goal: 'ultra'},
    {...createDraft.intent, availableWeekdays: [2, 2]},
    {...createDraft.intent, raceDate: '2027-02-31'},
    {...createDraft.intent, extras: 'unsupported'},
    {...move, moveTo: null},
    {...move, durationMinutes: 20},
    {...move, target: {...target, weekday: 2}},
    {...move, action: 'shorten', moveTo: null, durationMinutes: -1},
    {...move, action: 'increase_load'},
  ]) {
    assert.equal(coachResponseSchema.safeParse({intent}).success, false);
  }
});

test('OpenAI draft requests are structured, bounded and content storage is disabled', async () => {
  const calls: Array<Parameters<OpenAI['responses']['create']>[0]> = [];
  const mock = {responses: {create: async (body: Parameters<OpenAI['responses']['create']>[0]) => {
    calls.push(body);
    return {
      status: 'completed', output_text: JSON.stringify(createDraft),
      usage: {input_tokens: 10, output_tokens: 12},
    };
  }}};
  const p = new OpenAICoachProvider(mock as unknown as OpenAI);
  assert.deepEqual((await p.draft({message: 'Bitte erstelle einen Halbmarathonplan.', language: 'de'})).response, createDraft);
  const [body] = calls;
  assert.ok(body);
  assert.equal(body.store, false);
  assert.equal(body.tools, undefined);
  assert.equal(body.max_output_tokens, 1024);
  assert.deepEqual(body.prompt_cache_options, {mode: 'explicit'});
  assert.deepEqual((body.input as object[])[1], {
    role: 'user',
    content: JSON.stringify({message: 'Bitte erstelle einen Halbmarathonplan.', language: 'de'}),
  });
  const format = body.text?.format;
  assert.equal(format?.type, 'json_schema');
  if (format?.type !== 'json_schema') throw new Error('Expected a structured-output schema');
  assert.equal(format.strict, true);
  assert.equal(format.schema.type, 'object');
  assert.equal(format.schema.additionalProperties, false);
  assert.ok(JSON.stringify(format.schema).includes('"anyOf"'));
});
