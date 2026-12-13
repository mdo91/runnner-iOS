import {createHmac, timingSafeEqual} from 'node:crypto';
import {applicationDefault, getApps, initializeApp} from 'firebase-admin/app';
import {getAuth} from 'firebase-admin/auth';
import {getAppCheck} from 'firebase-admin/app-check';
import type {FastifyRequest} from 'fastify';
import {APIError, type Identity} from './contracts.js';

export interface CoachGuestAuth {
  authenticate(request: FastifyRequest, purpose: 'session' | 'draft' | 'delete'): Promise<Identity>;
  issueDeletionToken(uid: string): string;
  deleteUser(uid: string): Promise<void>;
}

interface GuestVerifier {
  appCheck(token: string): Promise<string>;
  idToken(token: string, checkRevoked: boolean): Promise<{uid: string; provider: string}>;
  deleteUser(uid: string): Promise<void>;
}

function codeOf(error: unknown): string | undefined {
  return (error as {code?: string} | null)?.code;
}

export function coachGuestAuth(
  projectId: string, allowedAppId: string, deletionKey: string, verifier: GuestVerifier,
): CoachGuestAuth {
  if (Buffer.byteLength(deletionKey, 'utf8') < 32) {
    throw new Error('Coach AI requires a deletion key of at least 32 bytes.');
  }
  const signDeletion = (encodedUID: string) => createHmac('sha256', deletionKey)
    .update(JSON.stringify(['runner-coach-delete-v1', projectId, allowedAppId, encodedUID]))
    .digest('base64url');

  return {
    async authenticate(request, purpose) {
      const attestation = request.headers['x-firebase-appcheck'];
      try {
        if (typeof attestation !== 'string' || await verifier.appCheck(attestation) !== allowedAppId) {
          throw new Error('Wrong app');
        }
      } catch {
        throw new APIError('APP_CHECK_INVALID', 401, 'Please verify the app and try again.');
      }
      const authorization = request.headers.authorization;
      if (purpose === 'delete' && authorization?.startsWith('CoachDeletion ')) {
        const token = authorization.slice('CoachDeletion '.length);
        const [, encodedUID, signature] = /^v1\.([A-Za-z0-9_-]{1,512})\.([A-Za-z0-9_-]{43})$/.exec(token) ?? [];
        if (encodedUID && signature) {
          const uid = Buffer.from(encodedUID, 'base64url').toString('utf8');
          if (uid.length > 0 && uid.length <= 128 && Buffer.from(uid, 'utf8').toString('base64url') === encodedUID
            && timingSafeEqual(Buffer.from(signature), Buffer.from(signDeletion(encodedUID)))) {
            return {uid};
          }
        }
        throw new APIError('AUTH_INVALID', 401, 'The Coach AI deletion credential is invalid.');
      }
      if (!authorization?.startsWith('Bearer ')) {
        throw new APIError('AUTH_INVALID', 401, 'A Coach AI session is required.');
      }
      try {
        // A signed, unexpired token can retry deletion after the user has already
        // been removed. Enrollment and drafting must verify revocation and user state.
        const identity = await verifier.idToken(authorization.slice(7), purpose !== 'delete');
        if (identity.provider !== 'anonymous') {
          throw new APIError('AUTH_INVALID', 401, 'A Coach AI guest session is required.');
        }
        return {uid: identity.uid};
      } catch (error) {
        if (error instanceof APIError) throw error;
        const code = codeOf(error);
        if (code === 'auth/id-token-expired') {
          throw new APIError('AUTH_EXPIRED', 401, 'Refresh the Coach AI session and try again.');
        }
        if (code === 'auth/id-token-revoked' || code === 'auth/user-not-found') {
          throw new APIError('AUTH_REVOKED', 401, 'The Coach AI session has ended.');
        }
        if (code === 'auth/user-disabled') {
          throw new APIError('AUTH_DISABLED', 403, 'The Coach AI session is unavailable.');
        }
        if (code === 'auth/invalid-id-token' || code === 'auth/argument-error') {
          throw new APIError('AUTH_INVALID', 401, 'The Coach AI session is invalid.');
        }
        throw new APIError('PROVIDER_UNAVAILABLE', 503, 'Coach AI verification is temporarily unavailable.');
      }
    },
    issueDeletionToken(uid) {
      const encodedUID = Buffer.from(uid, 'utf8').toString('base64url');
      return `v1.${encodedUID}.${signDeletion(encodedUID)}`;
    },
    async deleteUser(uid) {
      try {
        await verifier.deleteUser(uid);
      } catch (error) {
        if (codeOf(error) !== 'auth/user-not-found') throw error;
      }
    },
  };
}

export function firebaseCoachGuestAuth(projectId: string, appId: string, deletionKey: string): CoachGuestAuth {
  const name = 'runner-coach-guest-identity';
  const app = getApps().find(candidate => candidate.name === name)
    ?? initializeApp({credential: applicationDefault(), projectId}, name);
  if (app.options.projectId !== projectId) throw new Error('Unexpected Coach AI identity project.');
  const auth = getAuth(app);
  const appCheck = getAppCheck(app);
  return coachGuestAuth(projectId, appId, deletionKey, {
    appCheck: async token => (await appCheck.verifyToken(token)).appId,
    idToken: async (token, checkRevoked) => {
      const claims = await auth.verifyIdToken(token, checkRevoked);
      return {uid: claims.uid, provider: claims.firebase.sign_in_provider};
    },
    deleteUser: uid => auth.deleteUser(uid),
  });
}
