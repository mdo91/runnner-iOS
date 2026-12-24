import {createHash} from 'node:crypto';
import {Firestore} from '@google-cloud/firestore';
import {APIError, type ErrorCode, type Usage} from './contracts.js';

type Doc = Record<string, any>;
export interface Transaction {get(path:string): Promise<Doc | undefined>; set(path:string, value:Doc): void; delete(path:string): void}
export interface Documents {
  transaction<T>(action:(tx:Transaction)=>Promise<T>):Promise<T>;
  requests(actorKey:string):Promise<string[]>;
  scopedRequests(scope:string):Promise<string[]>;
}
export class MemoryDocuments implements Documents {
  readonly data = new Map<string,Doc>();
  private tail: Promise<unknown> = Promise.resolve();
  transaction<T>(action:(tx:Transaction)=>Promise<T>):Promise<T> {
    const run = this.tail.then(async () => {
      const writes = new Map<string,Doc | undefined>();
      const result = await action({get:async path=>structuredClone(this.data.get(path)),set:(path,value)=>writes.set(path,structuredClone(value)),delete:path=>writes.set(path,undefined)});
      for (const [path,value] of writes) { if (value === undefined) this.data.delete(path); else this.data.set(path,value); }
      return result;
    });
    this.tail = run.catch(()=>undefined); return run;
  }
  async scopedRequests(scope:string) { return [...this.data.entries()].filter(([path,value])=>path.startsWith('chatRequests/') && value.scope === scope).map(([path])=>path); }
  async requests(actorKey:string) { return [...this.data.entries()].filter(([path,value])=>path.startsWith('chatRequests/') && value.actorKey === actorKey).map(([path])=>path); }
}
export class FirestoreDocuments implements Documents {
  constructor(private db:Firestore) {}
  transaction<T>(action:(tx:Transaction)=>Promise<T>) {
    return this.db.runTransaction(native=>action({
      get:async path=>{const snap=await native.get(this.db.doc(path));return snap.exists?snap.data():undefined;},
      set:(path,value)=>{native.set(this.db.doc(path),value);}, delete:path=>{native.delete(this.db.doc(path));},
    }));
  }
  async scopedRequests(scope:string) { return (await this.db.collection('chatRequests').where('scope','==',scope).get()).docs.map(d=>d.ref.path); }
  async requests(actorKey:string) { return (await this.db.collection('chatRequests').where('actorKey','==',actorKey).get()).docs.map(d=>d.ref.path); }
}
export const RESERVATION_USD = 0.10;
export const MONTHLY_BUDGET_USD = 180;
const DAY = 86_400_000, LEASE = 90_000;
const PRO_ALLOWANCE = {attemptsPerMinute: 2, answersPerDay: 40};
const COACH_GUEST_ALLOWANCE = {attemptsPerMinute: 2, answersPerDay: 5, answersPerMonth: 30};

function dailyLimit(now: number) {
  const reset = new Date((Math.floor(now / DAY) + 1) * DAY).toISOString();
  return new APIError('DAILY_LIMIT', 429, 'The 40-message daily limit has been reached.', reset);
}

export function actorKey(uid:string) { return createHash('sha256').update(uid).digest('hex'); }
function coachGuest(uid:string) { return `runner-coach-guest\0${uid}`; }
export function requestHash(body:unknown) { return createHash('sha256').update(JSON.stringify(body)).digest('hex'); }
export function budgetCycle(now:number,startDay:number):string {
  const date=new Date(now);
  if(date.getUTCDate()<startDay)date.setUTCMonth(date.getUTCMonth()-1);
  return date.toISOString().slice(0,7)+'-'+String(startDay).padStart(2,'0');
}
function keys(now:number) { const iso=new Date(now).toISOString();return {day:iso.slice(0,10),month:iso.slice(0,7),minute:Math.floor(now/60_000)}; }
function retiredPath(scope:string) { return `chatRetiredKeys/${scope}`; }
async function retired(tx:Transaction, scope?:string) {
  return !!scope && !!await tx.get(retiredPath(scope));
}
function userPath(key:string) { return `chatUsers/${key}`; }
function budgetPath(month:string) { return `chatBudgets/${month}`; }
function defaultBudget() { return {spentUsd:0,reservedUsd:0}; }
function refundQuota(actor:Doc, record:Doc) {
  if (record.quotaReleased || record.answerStarted) return;
  if (actor.day === record.day) actor.dayCount=Math.max(0,(actor.dayCount??0)-1);
  if (actor.month === record.month) actor.monthCount=Math.max(0,(actor.monthCount??0)-1);
  record.quotaReleased=true;
}
export type Admission = {actorKey:string;requestPath:string;epoch:number;requestId:string;scope?:string;replay?:string};
export class QuotaStore {
  constructor(readonly documents:Documents, private clock:()=>number=Date.now, private budgetCycleStartDay=26, private sandbox=false) {
    if(!Number.isInteger(budgetCycleStartDay)||budgetCycleStartDay<1||budgetCycleStartDay>28)throw new Error('Budget cycle start day must be between 1 and 28.');
  }
  async begin(uid:string,requestId:string,hash:string,scope?:string):Promise<Admission> {
    return this.admit(uid,requestId,hash,false,scope);
  }
  async beginCoachGuest(uid:string,requestId:string,hash:string):Promise<Admission> {
    return this.admit(coachGuest(uid),requestId,hash,true);
  }
  private async admit(uid:string,requestId:string,hash:string,draftOnly:boolean,scope?:string):Promise<Admission> {
    const key=actorKey(uid), path=`chatRequests/${key}_${requestId}`;
    return this.documents.transaction(async tx=>{
      const actor=await tx.get(userPath(key))??{epoch:0};
      // Waiting for the actor or retrying a transaction can cross a UTC reset.
      const now=this.clock(), period=keys(now);
      const costPeriod=(this.sandbox?'sandbox-':'')+budgetCycle(now,this.budgetCycleStartDay);
      const existing=await tx.get(path);
      if (await retired(tx, scope)) throw new APIError('DATA_CLEARED',409,'Chat data was cleared.');
      if(actor.retired)throw new APIError('DATA_CLEARED',409,'Coach AI data has been deleted.');
      if(actor.clearing)throw new APIError('DATA_CLEARED',409,'Chat data is being cleared. Please try again.');
      const budget=await tx.get(budgetPath(costPeriod))??defaultBudget();
      let expiredRecord:Doc|undefined, expiredPath:string|undefined, expiredBudget:Doc|undefined;
      if (actor.active && actor.active.leaseUntil <= now) {
        expiredPath=actor.active.path;
        expiredRecord=await tx.get(expiredPath!);
        if (expiredRecord && !expiredRecord.settled) {
          expiredBudget=(expiredRecord.budgetPeriod??expiredRecord.month)===costPeriod ? budget : await tx.get(budgetPath(expiredRecord.budgetPeriod??expiredRecord.month))??defaultBudget();
        }
      }
      if (existing && existing.expiresMillis > now) {
        // A different chat can retain a failed turn across key rotation. Distinguish
        // its erased receipt from a live request belonging to another installation.
        if (scope && (existing.cleared || (existing.scope !== scope && await retired(tx, existing.scope)))) {
          throw new APIError('DATA_CLEARED',409,'Chat data was cleared.');
        }
        if (existing.scope !== scope) throw new APIError('REQUEST_CONFLICT',409,'This receipt belongs to another installation.');
        if (existing.hash !== hash) throw new APIError('REQUEST_CONFLICT',409,'This request identifier was already used for different content.');
        if (draftOnly && existing.state==='completed' && existing.epoch===actor.epoch)
          throw new APIError('COACH_COMPLETED',409,'The draft was already generated and cannot be replayed.');
        if (existing.state==='completed' && typeof existing.reply==='string' && existing.epoch===actor.epoch)
          return {actorKey:key,requestPath:path,epoch:actor.epoch,requestId,scope,replay:existing.reply};
        if (existing.state==='running' && existing.leaseUntil > now) throw new APIError('IN_PROGRESS',409,'This analysis is already in progress.');
        if (draftOnly) throw new APIError('COACH_REQUEST_ENDED',409,'This draft request has ended.');
        throw new APIError(existing.errorCode??'PROVIDER_UNAVAILABLE',409,'This request has ended. Retry with a new request identifier.');
      }
      // A crashed generation remains conservatively charged, rather than silently
      // refunding provider usage that cannot be recovered after losing its stream.
      if (expiredRecord && expiredBudget && !expiredRecord.settled) {
        expiredBudget.reservedUsd=Math.max(0,expiredBudget.reservedUsd-expiredRecord.reservationUsd);
        expiredBudget.spentUsd+=(Math.max(expiredRecord.reservationUsd,expiredRecord.actualUsd??0));
        expiredRecord.settled=true;expiredRecord.state='failed';expiredRecord.errorCode='PROVIDER_UNAVAILABLE';expiredRecord.usageUnknown=true;
        refundQuota(actor,expiredRecord);
      }
      if (actor.active && actor.active.leaseUntil > now) throw new APIError('IN_PROGRESS',409,'Only one analysis can run at a time.');
      const burst=actor.minute===period.minute?actor.burstCount??0:0;
      const daily=actor.day===period.day?actor.dayCount??0:0;
      const monthly=actor.month===period.month?actor.monthCount??0:0;
      if (draftOnly) {
        if (burst >= COACH_GUEST_ALLOWANCE.attemptsPerMinute || daily >= COACH_GUEST_ALLOWANCE.answersPerDay
          || monthly >= COACH_GUEST_ALLOWANCE.answersPerMonth) {
          throw new APIError('QUOTA', 429, 'Your draft allowance has been reached.');
        }
      } else {
        // A restore, a different installation or an old test override cannot increase this cap.
        if (daily >= PRO_ALLOWANCE.answersPerDay) throw dailyLimit(now);
        if (burst >= PRO_ALLOWANCE.attemptsPerMinute) {
          throw new APIError('RATE_LIMIT', 429, 'Please wait a moment before sending again.');
        }
      }
      if (budget.spentUsd+budget.reservedUsd+RESERVATION_USD > MONTHLY_BUDGET_USD+1e-9) throw new APIError('BUDGET',429,'Runner AI has reached its monthly service budget.');
      actor.minute=period.minute;actor.burstCount=burst+1;actor.day=period.day;actor.dayCount=daily+1;actor.month=period.month;actor.monthCount=monthly+1;
      actor.active={path,leaseUntil:now+LEASE};actor.expiresAt=new Date(now+35*DAY);
      const record={actorKey:key,requestId,hash,...(scope ? {scope} : {}),epoch:actor.epoch,state:'running',day:period.day,month:period.month,budgetPeriod:costPeriod,leaseUntil:now+LEASE,
        expiresMillis:now+DAY,expiresAt:new Date(now+DAY),reservationUsd:RESERVATION_USD,actualUsd:0,usage:{},settled:false,quotaReleased:false};
      budget.reservedUsd+=RESERVATION_USD;
      if (expiredRecord && expiredBudget && expiredPath && !expiredRecord._written) {
        tx.set(expiredPath,expiredRecord);
        if ((expiredRecord.budgetPeriod??expiredRecord.month)!==costPeriod) tx.set(budgetPath(expiredRecord.budgetPeriod??expiredRecord.month),expiredBudget);
      }
      tx.set(userPath(key),actor);tx.set(path,draftOnly ? {...record,draftOnly:true} : record);tx.set(budgetPath(costPeriod),budget);
      return {actorKey:key,requestPath:path,epoch:actor.epoch,requestId,scope};
    });
  }
  async startAnswer(admission:Admission):Promise<void> {
    await this.documents.transaction(async tx=>{
      const record=await tx.get(admission.requestPath),actor=await tx.get(userPath(admission.actorKey));
      if(!record||record.settled)throw new APIError('PROVIDER_UNAVAILABLE',503,'This request has already ended.');
      if(record.cleared||actor?.epoch!==admission.epoch||await retired(tx,admission.scope))throw new APIError('DATA_CLEARED',409,'Chat data was cleared.');
      // Count against the UTC day the answer begins, even if classification crossed midnight.
      const now=this.clock(), period=keys(now);
      if (!record.draftOnly && !record.answerStarted && record.day!==period.day) {
        const count=actor.day===period.day ? actor.dayCount??0 : 0;
        if (count>=PRO_ALLOWANCE.answersPerDay) throw dailyLimit(now);
        record.day=actor.day=period.day;
        actor.dayCount=count+1;
        tx.set(userPath(admission.actorKey),actor);
      }
      record.answerStarted=true;tx.set(admission.requestPath,record);
    });
  }
  async recordUsage(admission:Admission,phase:'gate'|'answer',usage:Usage):Promise<void> {
    await this.documents.transaction(async tx=>{
      const record=await tx.get(admission.requestPath);
      if (!record || record.settled || record.usage?.[phase]) return;
      record.usage??={};record.usage[phase]=usage;record.actualUsd=(record.actualUsd??0)+usage.costUsd;
      tx.set(admission.requestPath,record);
    });
  }
  async renew(admission:Admission):Promise<void> {
    const until=this.clock()+LEASE;
    await this.documents.transaction(async tx=>{
      const actor=await tx.get(userPath(admission.actorKey)),record=await tx.get(admission.requestPath);
      if(actor?.epoch!==admission.epoch||actor?.active?.path!==admission.requestPath||!record||record.settled||record.cleared)return;
      actor.active.leaseUntil=until;record.leaseUntil=until;tx.set(userPath(admission.actorKey),actor);tx.set(admission.requestPath,record);
    });
  }
  async current(admission:Admission):Promise<boolean> {
    return this.documents.transaction(async tx=>{
      const actor=await tx.get(userPath(admission.actorKey));
      return actor?.epoch===admission.epoch && !await retired(tx,admission.scope);
    });
  }
  async finish(admission:Admission,outcome:{reply?:string;draftCompleted?:boolean;errorCode?:ErrorCode;usageKnown:boolean}):Promise<boolean> {
    const now=this.clock();
    return this.documents.transaction(async tx=>{
      const record=await tx.get(admission.requestPath), actor=await tx.get(userPath(admission.actorKey));
      if (!record || record.settled) return false;
      const budget=await tx.get(budgetPath(record.budgetPeriod??record.month))??defaultBudget();
      const valid=actor?.epoch===admission.epoch && !record.cleared && !await retired(tx,admission.scope);
      const success=(record.draftOnly ? outcome.draftCompleted===true : !!outcome.reply) && valid && !outcome.errorCode;
      budget.reservedUsd=Math.max(0,budget.reservedUsd-record.reservationUsd);
      budget.spentUsd+=outcome.usageKnown?record.actualUsd:Math.max(record.reservationUsd,record.actualUsd??0);
      record.settled=true;record.state=success?'completed':'failed';record.usageUnknown=!outcome.usageKnown;
      record.expiresAt=new Date(now+DAY);record.expiresMillis=now+DAY;
      if (success) {
        if (!record.draftOnly) record.reply=outcome.reply;
      }
      else {delete record.reply;record.errorCode=valid?(outcome.errorCode??'PROVIDER_UNAVAILABLE'):'DATA_CLEARED';if(actor)refundQuota(actor,record);}
      if (actor?.active?.path===admission.requestPath) delete actor.active;
      tx.set(admission.requestPath,record);tx.set(budgetPath(record.budgetPeriod??record.month),budget);
      if(actor)tx.set(userPath(admission.actorKey),actor);
      return success;
    });
  }
  async clearInstallation(scope:string):Promise<void> {
    const now=this.clock();
    // An in-flight or delayed POST can arrive after DELETE. A short-lived tombstone
    // blocks that credential even if there were no receipts yet. Only this installation
    // rotates its credential; other devices keep their own replies and shared allowance.
    await this.documents.transaction(async tx=>{
      if (!await retired(tx,scope)) tx.set(retiredPath(scope), {expiresAt:new Date(now+35*DAY)});
    });
    const paths=await this.documents.scopedRequests(scope);
    await this.eraseReplies(paths, now, record=>record.scope===scope, true);
  }
  async clear(uid:string):Promise<void> {
    return this.clearActor(uid,false);
  }
  async retireCoachGuest(uid:string):Promise<void> {
    return this.clearActor(coachGuest(uid),true);
  }
  private async clearActor(uid:string,retire:boolean):Promise<void> {
    const key=actorKey(uid), now=this.clock();
    const clearedEpoch=await this.documents.transaction(async tx=>{
      const actor=await tx.get(userPath(key))??{epoch:0};
      if (retire && actor.retired && !actor.clearing) return undefined;
      const active=actor.active?await tx.get(actor.active.path):undefined;
      actor.epoch=(actor.epoch??0)+1;actor.clearing=true;actor.expiresAt=new Date(now+35*DAY);
      if (retire) actor.retired=true;
      if (active) {active.cleared=true;delete active.reply;refundQuota(actor,active);tx.set(actor.active.path,active);}
      tx.set(userPath(key),actor);return actor.epoch as number;
    });
    if (clearedEpoch === undefined) return;
    // Keep only bounded, hashed-identity security/accounting records; remove all
    // cached generated text. Quotas are retained to prevent allowance-reset abuse.
    const paths=await this.documents.requests(key);
    await this.eraseReplies(paths, now, record=>record.actorKey===key && record.epoch<clearedEpoch, retire);
    await this.documents.transaction(async tx=>{
      const actor=await tx.get(userPath(key));
      if(actor?.epoch===clearedEpoch){actor.clearing=false;tx.set(userPath(key),actor);}
    });
  }
  private async eraseReplies(paths:string[], now:number, matches:(record:Doc)=>boolean, retire:boolean) {
    // Bound Firestore concurrency while allowing accounts with many short-lived
    // receipts to finish deletion within the request deadline.
    for(let offset=0;offset<paths.length;offset+=16) {
      const results=await Promise.allSettled(paths.slice(offset,offset+16).map(path=>this.documents.transaction(async tx=>{
        const record=await tx.get(path);
        if(!record || !matches(record) || record.cleared && record.settled)return;
        delete record.reply;record.cleared=true;record.state=record.settled?'failed':record.state;record.errorCode='DATA_CLEARED';
        if (retire) delete record.hash;
        record.expiresAt=new Date(now+DAY);record.expiresMillis=now+DAY;tx.set(path,record);
      })));
      // Settle the entire batch before returning an error; a retry can resume
      // clearing without transactions from this request still running.
      const failed=results.find(result=>result.status==='rejected');
      if(failed?.status==='rejected')throw failed.reason;
    }
  }
}
