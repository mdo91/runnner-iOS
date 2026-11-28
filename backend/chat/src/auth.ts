import {applicationDefault, getApps, initializeApp} from 'firebase-admin/app';
import {getAuth} from 'firebase-admin/auth';
import {getAppCheck} from 'firebase-admin/app-check';
import type {FastifyRequest} from 'fastify';
import {APIError, type Identity} from './contracts.js';
export type Authenticate = (request: FastifyRequest) => Promise<Identity>;
export function firebaseAuthenticator(projectId:string, allowedAppId:string):Authenticate {
  // Identity belongs to the original Runner Firebase project; ADC belongs to the
  // separate chat Cloud Run service. Grant only firebaseauth.users.get cross-project.
  const name='runner-primary-identity';
  const app=getApps().find(app=>app.name===name)??initializeApp({credential:applicationDefault(),projectId},name);
  return async request=>{
    const appCheck=request.headers['x-firebase-appcheck'];
    if(typeof appCheck!=='string')throw new APIError('APP_CHECK_INVALID',401,'Please verify the app and try again.');
    try {
      const claims=await getAppCheck(app).verifyToken(appCheck);
      if(claims.appId!==allowedAppId)throw new Error('Wrong app');
    } catch {throw new APIError('APP_CHECK_INVALID',401,'Please verify the app and try again.');}
    const authorization=request.headers.authorization;
    if(!authorization?.startsWith('Bearer '))throw new APIError('AUTH_INVALID',401,'Sign in with Apple to use Runner chat.');
    try {
      const claims=await getAuth(app).verifyIdToken(authorization.slice(7),true);
      if(claims.firebase?.sign_in_provider!=='apple.com')throw new APIError('AUTH_INVALID',401,'Sign in with Apple to use Runner chat.');
      return {uid:claims.uid};
    } catch(error) {
      if(error instanceof APIError)throw error;
      const code=(error as {code?:string}).code;
      if(code==='auth/id-token-expired')throw new APIError('AUTH_EXPIRED',401,'Your session needs to be refreshed.');
      if(code==='auth/id-token-revoked' || code==='auth/user-not-found')throw new APIError('AUTH_REVOKED',401,'Please sign in with Apple again.');
      if(code==='auth/user-disabled')throw new APIError('AUTH_DISABLED',403,'This Runner account is unavailable.');
      if(code==='auth/invalid-id-token' || code==='auth/argument-error')throw new APIError('AUTH_INVALID',401,'Please sign in with Apple again.');
      // IAM, network or upstream failures must never trigger an iOS logout loop.
      throw new APIError('PROVIDER_UNAVAILABLE',503,'Account verification is temporarily unavailable.');
    }
  };
}
