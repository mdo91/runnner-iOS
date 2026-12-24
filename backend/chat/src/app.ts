import Fastify from 'fastify';
import {APIError, parseRequest, type ChatProvider, type ErrorCode} from './contracts.js';
import {type ChatAuth} from './auth.js';
import {assertInputBudget, ProviderFailure} from './provider.js';
import {QuotaStore, requestHash, type Admission} from './store.js';
import {registerCoachRoutes, type CoachRoutes} from './coach-routes.js';

export function createApp(deps:{auth:ChatAuth;provider:ChatProvider;store:QuotaStore;enabled?:boolean;coach?:CoachRoutes}) {
  const app=Fastify({logger:false,bodyLimit:32_768,requestTimeout:60_000});
  app.setErrorHandler((error,_request,reply)=>{
    const status=(error as {statusCode?:number}).statusCode;
    const safe=error instanceof APIError?error:status===400||status===413?new APIError('INVALID_REQUEST',status,'The request could not be processed.'):new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is temporarily unavailable. Please try again.');
    reply.header('Cache-Control','no-store').code(safe.status).send({error:{code:safe.code,message:safe.message,resetAt:safe.resetAt}});
  });
  const health=async()=>({status:'ok',chatReady:deps.enabled??true,coachReady:!!deps.coach?.drafting});
  app.get('/health',health);
  app.get('/healthz',health); // Local compatibility; Cloud Run reserves some z-ending paths.
  registerCoachRoutes(app,deps.coach,deps.store);
  app.delete('/v1/chat/data',async(request,reply)=>{
    const identity=await deps.auth.cleanup(request);
    if ('scope' in identity) await deps.store.clearInstallation(identity.scope);
    else await deps.store.clear(identity.legacyUID);
    return reply.header('Cache-Control','no-store').code(204).send();
  });
  app.post('/v1/chat/messages',async(request,reply)=>{
    const deadline=Date.now()+55_000;
    if(deps.enabled===false)throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is being configured. Please try again later.');
    const identity=await deps.auth.message(request), body=parseRequest(request.body);
    assertInputBudget(body);
    const admission=await deps.store.begin(identity.uid,body.requestId,requestHash(body),identity.scope);
    reply.hijack();
    reply.raw.writeHead(200,{'Content-Type':'text/event-stream; charset=utf-8','Cache-Control':'no-store, no-transform','Connection':'keep-alive','X-Accel-Buffering':'no'});
    let disconnected=false, cleared=false;
    reply.raw.on('close',()=>{disconnected=true;});
    const send=(event:string,data:unknown)=>{
      if(!disconnected && !reply.raw.destroyed)reply.raw.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
    };
    const heartbeat=setInterval(()=>{if(!disconnected && !reply.raw.destroyed)reply.raw.write(': heartbeat\n\n');if(!admission.replay)void deps.store.renew(admission).catch(()=>undefined);},15_000);
    heartbeat.unref();
    let usageKnown=true, phase:'gate'|'answer'='gate';
    try {
      if(admission.replay!==undefined) {
        if(!await deps.store.current(admission))throw new APIError('DATA_CLEARED',409,'Chat data was cleared.');
        send('delta',{text:admission.replay});send('completed',{requestId:body.requestId,reply:admission.replay,replayed:true});return;
      }
      const gate=await deps.provider.classify(body,deadline);
      await deps.store.recordUsage(admission,'gate',gate.usage);
      if(!gate.allowed)throw new APIError('SCOPE_RESTRICTED',422,body.language==='de'?'Ich helfe bei Fragen zum Laufen, Training und zur Laufregeneration.':'I can help with running, training, and running-related recovery questions.');
      if(disconnected) {await deps.store.finish(admission,{errorCode:'PROVIDER_UNAVAILABLE',usageKnown:true});return;}
      if(!await deps.store.current(admission))throw new APIError('DATA_CLEARED',409,'Chat data was cleared.');
      if(Date.now()>=deadline-1000)throw new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI took too long. Please try again.');
      await deps.store.startAnswer(admission);
      phase='answer';
      const answer=await deps.provider.answer(body,async text=>{
        cleared=!await deps.store.current(admission);
        if(!cleared)send('delta',{text});
      },deadline);
      await deps.store.recordUsage(admission,'answer',answer.usage);
      const accepted=await deps.store.finish(admission,{reply:disconnected||cleared?undefined:answer.reply,errorCode:disconnected?'PROVIDER_UNAVAILABLE':cleared?'DATA_CLEARED':undefined,usageKnown:true});
      if(accepted)send('completed',{requestId:body.requestId,reply:answer.reply,replayed:false});
      else if(!disconnected){const current=await deps.store.current(admission);send('error',{code:current?'PROVIDER_UNAVAILABLE':'DATA_CLEARED',message:current?'Runner AI is temporarily unavailable. Please try again.':'Chat data was cleared.'});}
    } catch(error) {
      if(error instanceof ProviderFailure) {
        if(error.usage){try{await deps.store.recordUsage(admission,phase,error.usage);}catch{usageKnown=false;}}
        else usageKnown=false;
      } else if(!(error instanceof APIError))usageKnown=false;
      const safe=error instanceof APIError?error:new APIError('PROVIDER_UNAVAILABLE',503,'Runner AI is temporarily unavailable. Please try again.');
      await settleFailure(deps.store,admission,safe.code,usageKnown);
      send('error',{code:safe.code,message:safe.message});
    } finally {clearInterval(heartbeat);if(!reply.raw.destroyed)reply.raw.end();}
  });
  return app;
}
async function settleFailure(store:QuotaStore,admission:Admission,code:ErrorCode,usageKnown:boolean) {
  // If Firestore itself is unavailable the unexpired reservation remains held;
  // admission's expired-lease recovery will reconcile it conservatively.
  try {await store.finish(admission,{errorCode:code,usageKnown});} catch { /* no sensitive logging */ }
}
