import {createHmac} from 'node:crypto';
import type {FastifyInstance} from 'fastify';
import type {CoachGuestAuth} from './coach-auth.js';
import {parseCoachRequest, type CoachProvider} from './coach-contracts.js';
import {APIError} from './contracts.js';
import {ProviderFailure} from './provider.js';
import type {QuotaStore} from './store.js';

export interface CoachRoutes {
  auth: CoachGuestAuth;
  drafting?: {provider: CoachProvider; receiptKey: string};
}

export function registerCoachRoutes(app: FastifyInstance, coach: CoachRoutes | undefined, store: QuotaStore) {
  app.post('/v1/coach/session', async (request, reply) => {
    if (!coach) throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI is unavailable.');
    const identity = await coach.auth.authenticate(request, 'session');
    return reply.header('Cache-Control', 'no-store').send({deletionToken: coach.auth.issueDeletionToken(identity.uid)});
  });

  app.delete('/v1/coach/data', async (request, reply) => {
    if (!coach) throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI is unavailable.');
    const identity = await coach.auth.authenticate(request, 'delete');
    await store.retireCoachGuest(identity.uid);
    await coach.auth.deleteUser(identity.uid);
    return reply.header('Cache-Control', 'no-store').code(204).send();
  });

  app.post('/v1/coach/drafts', async (request, reply) => {
    if (!coach?.drafting) throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI drafting is unavailable.');
    const identity = await coach.auth.authenticate(request, 'draft');
    const body = parseCoachRequest(request.body);
    const hash = createHmac('sha256', coach.drafting.receiptKey).update(JSON.stringify(body)).digest('hex');
    const admission = await store.beginCoachGuest(identity.uid, body.requestId, hash);
    let usageKnown = true;
    try {
      await store.startAnswer(admission);
      usageKnown = false;
      const draft = await coach.drafting.provider.draft({message: body.message, language: body.language});
      await store.recordUsage(admission, 'answer', draft.usage);
      usageKnown = true;
      const completed = await store.finish(admission, {draftCompleted: true, usageKnown});
      if (!await store.current(admission)) throw new APIError('DATA_CLEARED', 409, 'Coach AI data was deleted.');
      if (!completed) throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI could not deliver the draft.');
      return reply.header('Cache-Control', 'no-store').send(draft.response);
    } catch (error) {
      if (error instanceof ProviderFailure && error.usage) {
        try {
          await store.recordUsage(admission, 'answer', error.usage);
          usageKnown = true;
        } catch { usageKnown = false; }
      }
      const safe = error instanceof APIError
        ? error
        : new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI is temporarily unavailable.');
      try {
        await store.finish(admission, {errorCode: safe.code, usageKnown});
      } catch { /* Keep the lease for conservative reconciliation. */ }
      throw safe;
    }
  });
}
