import {applicationDefault, getApps, initializeApp} from 'firebase-admin/app';
import {getAuth} from 'firebase-admin/auth';
import {getAppCheck} from 'firebase-admin/app-check';
import {createHash} from 'node:crypto';
import type {FastifyRequest} from 'fastify';
import {APIError} from './contracts.js';
import {proRequired, type VerifyPro} from './apple.js';

export interface ChatAuth {
  message(request: FastifyRequest): Promise<{uid: string; scope: string}>;
  cleanup(request: FastifyRequest): Promise<{legacyUID: string} | {scope: string}>;
}

interface IdentityChecks {
  appCheck(token: string): Promise<string>;
  legacyToken(token: string): Promise<{uid: string; provider?: string}>;
}

// A per-installation, per-owner capability is independent of the subscription.
// It can delete cached replies after expiry but can never authorize a new message.
function deletionScope(request: FastifyRequest, environment: string) {
  const key = request.headers['x-runner-deletion-key'];
  if (typeof key !== 'string' || !/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(key)) {
    throw new APIError('INVALID_REQUEST', 400, 'A valid deletion credential is required.');
  }
  return createHash('sha256').update(['runner-delete', environment, key.toLowerCase()].join('\0')).digest('hex');
}

export function chatAuth(
  allowedAppId: string, environment: string, checks: IdentityChecks, verifyPro: VerifyPro,
): ChatAuth {
  async function attest(request: FastifyRequest) {
    const token = request.headers['x-firebase-appcheck'];
    try {
      if (typeof token !== 'string' || await checks.appCheck(token) !== allowedAppId) throw new Error('Wrong app');
    } catch {
      throw new APIError('APP_CHECK_INVALID', 401, 'Please verify the app and try again.');
    }
  }

  return {
    async message(request) {
      await attest(request);
      const proof = request.headers['x-runner-transaction'];
      if (typeof proof !== 'string' || !proof.length || proof.length > 12_000) throw proRequired();
      const scope = deletionScope(request, environment);
      return {uid: await verifyPro(proof), scope};
    },
    async cleanup(request) {
      await attest(request);
      if (request.headers['x-runner-deletion-key'] !== undefined) {
        return {scope: deletionScope(request, environment)};
      }
      // Prior versions used Firebase UID ownership. Only the matching existing
      // Apple session can erase these receipts. It never authorizes chat.
      const authorization = request.headers.authorization;
      if (!authorization?.startsWith('Bearer ')) {
        throw new APIError('AUTH_INVALID', 401, 'A deletion credential is required.');
      }
      try {
        const claims = await checks.legacyToken(authorization.slice(7));
        if (claims.provider !== 'apple.com') throw new APIError('AUTH_INVALID', 401, 'Invalid legacy session.');
        return {legacyUID: claims.uid};
      } catch (error) {
        if (error instanceof APIError) throw error;
        const code = (error as {code?: string}).code;
        if (code === 'auth/id-token-expired') throw new APIError('AUTH_EXPIRED', 401, 'Refresh the existing session.');
        if (code === 'auth/id-token-revoked' || code === 'auth/user-not-found') {
          throw new APIError('AUTH_REVOKED', 401, 'The existing session has ended.');
        }
        if (code === 'auth/user-disabled') throw new APIError('AUTH_DISABLED', 403, 'This Runner account is unavailable.');
        if (code === 'auth/invalid-id-token' || code === 'auth/argument-error') {
          throw new APIError('AUTH_INVALID', 401, 'Invalid legacy session.');
        }
        throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Account verification is temporarily unavailable.');
      }
    },
  };
}

export function firebaseAuthenticator(
  projectId: string, allowedAppId: string, environment: string, verifyPro: VerifyPro,
): ChatAuth {
  const name = 'runner-primary-identity';
  const app = getApps().find(item => item.name === name) ?? initializeApp({credential: applicationDefault(), projectId}, name);
  return chatAuth(allowedAppId, environment, {
    appCheck: async token => (await getAppCheck(app).verifyToken(token)).appId,
    legacyToken: async token => {
      const claims = await getAuth(app).verifyIdToken(token, true);
      return {uid: claims.uid, provider: claims.firebase?.sign_in_provider};
    },
  }, verifyPro);
}
