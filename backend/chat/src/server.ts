import OpenAI from 'openai';
import {Firestore} from '@google-cloud/firestore';
import {APIError, MODEL, type ChatProvider} from './contracts.js';
import {appleEnvironment, appleVerifier} from './apple.js';
import {firebaseAuthenticator} from './auth.js';
import {OpenAIChatProvider} from './provider.js';
import {FirestoreDocuments,QuotaStore} from './store.js';
import {createApp} from './app.js';
import {firebaseCoachGuestAuth} from './coach-auth.js';
import {OpenAICoachProvider} from './coach-provider.js';
import type {CoachRoutes} from './coach-routes.js';

function required(name:string):string {const value=process.env[name];if(!value)throw new Error(`Missing required configuration: ${name}`);return value;}
const projectId=required('GOOGLE_CLOUD_PROJECT');
if(projectId==='runner-mdo-production')throw new Error('Chat storage must use the separate Runner chat project.');
if(process.env.OPENAI_MODEL && process.env.OPENAI_MODEL!==MODEL)throw new Error('This release supports only gpt-6.2-sol; review pricing and regression tests before changing model.');
const identityProject=required('FIREBASE_PROJECT_ID'),appId=required('FIREBASE_APP_ID');
if(identityProject!=='runner-mdo-production' || appId!=='1:42099202530:ios:5582ad2e8f01b26c4ec1bb')throw new Error('Unexpected Runner identity configuration.');
const db=new Firestore({projectId,ignoreUndefinedProperties:true});
const enabled=process.env.CHAT_ENABLED==='true';
const coachEnabled=process.env.COACH_DRAFTS_ENABLED==='true';
const client=enabled || coachEnabled
  ? new OpenAI({apiKey:required('OPENAI_API_KEY'),timeout:40_000,maxRetries:0,logLevel:'off'})
  : undefined;
const disabledProvider:ChatProvider={classify:async()=>{throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is being configured.');},answer:async()=>{throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is being configured.');}};
const provider=enabled && client?new OpenAIChatProvider(client):disabledProvider;
const guestProject=process.env.COACH_FIREBASE_PROJECT_ID;
const guestAppId=process.env.COACH_FIREBASE_APP_ID;
let coach: CoachRoutes | undefined;
if (coachEnabled || guestProject || guestAppId) {
  if (!guestProject || !guestAppId || guestProject===identityProject || guestAppId===appId) {
    throw new Error('Coach AI requires a separate Firebase guest identity project and app.');
  }
  const deletionKey=required('COACH_DELETION_HMAC_KEY');
  coach={auth:firebaseCoachGuestAuth(guestProject,guestAppId,deletionKey)};
  if (coachEnabled && client) {
    const receiptKey=required('COACH_RECEIPT_HMAC_KEY');
    if (Buffer.byteLength(receiptKey,'utf8')<32) throw new Error('Coach AI requires a receipt key of at least 32 bytes.');
    coach.drafting={provider:new OpenAICoachProvider(client),receiptKey};
  }
}
// Keep cleanup available during rollback even if the App Store credentials are unavailable.
const environment = appleEnvironment(required('APPLE_ENVIRONMENT'));
const verifyPro = enabled
  ? appleVerifier(environment, required('APPLE_ISSUER_ID'), required('APPLE_KEY_ID'), required('APPLE_PRIVATE_KEY'))
  : async () => { throw new APIError('VERIFICATION_UNAVAILABLE', 503, 'Runner Pro is unavailable.'); };
const store = new QuotaStore(new FirestoreDocuments(db), Date.now,
  Number(process.env.BUDGET_CYCLE_START_DAY ?? 26), environment === 'Sandbox');
const app = createApp({
  auth: firebaseAuthenticator(identityProject, appId, environment, verifyPro), provider, store, enabled, coach,
});
await app.listen({host:'0.0.0.0',port:Number(process.env.PORT??8080)});
for(const signal of ['SIGTERM','SIGINT'] as const)process.on(signal,()=>{void app.close().then(()=>db.terminate()).then(()=>process.exit(0));});
