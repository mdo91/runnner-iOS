import OpenAI from 'openai';
import {Firestore} from '@google-cloud/firestore';
import {APIError, MODEL, type ChatProvider} from './contracts.js';
import {firebaseAuthenticator} from './auth.js';
import {OpenAIChatProvider} from './provider.js';
import {FirestoreDocuments,QuotaStore} from './store.js';
import {createApp} from './app.js';

function required(name:string):string {const value=process.env[name];if(!value)throw new Error(`Missing required configuration: ${name}`);return value;}
const projectId=required('GOOGLE_CLOUD_PROJECT');
if(projectId==='runner-mdo-production')throw new Error('Chat storage must use the separate Runner chat project.');
if(process.env.OPENAI_MODEL && process.env.OPENAI_MODEL!==MODEL)throw new Error('This release supports only gpt-6.2-sol; review pricing and regression tests before changing model.');
const identityProject=required('FIREBASE_PROJECT_ID'),appId=required('FIREBASE_APP_ID');
if(identityProject!=='runner-mdo-production' || appId!=='1:42099202530:ios:5582ad2e8f01b26c4ec1bb')throw new Error('Unexpected Runner identity configuration.');
const db=new Firestore({projectId,ignoreUndefinedProperties:true});
const enabled=process.env.CHAT_ENABLED==='true';
const disabledProvider:ChatProvider={classify:async()=>{throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is being configured.');},answer:async()=>{throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is being configured.');}};
const provider=enabled?new OpenAIChatProvider(new OpenAI({apiKey:required('OPENAI_API_KEY'),timeout:40_000,maxRetries:0,logLevel:'off'})):disabledProvider;
const app=createApp({authenticate:firebaseAuthenticator(identityProject,appId),provider,store:new QuotaStore(new FirestoreDocuments(db),Date.now,Number(process.env.BUDGET_CYCLE_START_DAY??26)),enabled});
await app.listen({host:'0.0.0.0',port:Number(process.env.PORT??8080)});
for(const signal of ['SIGTERM','SIGINT'] as const)process.on(signal,()=>{void app.close().then(()=>db.terminate()).then(()=>process.exit(0));});
