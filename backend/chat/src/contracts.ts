import { z } from 'zod';

export const CONSENT_VERSION = 'openai-chat-2026-11-26';
export const LEGACY_CONSENT_VERSION = 'openai-chat-2026-11-25';
export const MODEL = 'gpt-6.2-sol';
export type ErrorCode = 'AUTH_INVALID' | 'AUTH_EXPIRED' | 'AUTH_REVOKED' | 'AUTH_DISABLED' | 'APP_CHECK_INVALID' | 'CONSENT_REQUIRED' | 'PROFILE_INVALID' | 'QUOTA' | 'DAILY_LIMIT' | 'RATE_LIMIT' | 'PRO_REQUIRED' | 'VERIFICATION_UNAVAILABLE' | 'BUDGET' | 'PROVIDER_UNAVAILABLE' | 'INVALID_REQUEST' | 'REQUEST_CONFLICT' | 'IN_PROGRESS' | 'SCOPE_RESTRICTED' | 'DATA_CLEARED' | 'COACH_COMPLETED' | 'COACH_REQUEST_ENDED';
export class APIError extends Error {
  constructor(public code: ErrorCode, public status: number, message: string, public resetAt?: string) { super(message); }
}
const finite = z.number().finite();
export const profileSchema = z.object({
  ageYears: z.number().int().min(18).max(120), heightCm: finite.min(100).max(250),
  weightKg: finite.min(30).max(300), heightUnit: z.enum(['cm', 'ft']), weightUnit: z.enum(['kg', 'lb']),
  gender: z.enum(['female', 'male', 'nonBinary', 'preferNotToSay']).optional(),
}).strict();
// Compact tuples are immutable, bounded summaries derived from recorded data.
// Explicit nulls preserve the position of unavailable optional measurements.
const heartRate = finite.positive().max(300);
const power = finite.min(0).max(3000);
const cadence = finite.min(0).max(400);
const seconds = finite.min(0).max(604_800);
const distance = finite.min(0).max(1_000_000);
const pace = finite.positive().max(36_000);
const splitSchema = z.tuple([
  z.number().int().min(1).max(1000), distance.positive(), seconds.positive(), pace,
  heartRate.nullable(), power.nullable(), cadence.nullable(),
]);
const pacePointSchema = z.tuple([seconds, distance.nullable(), pace, z.number().int().min(0).max(10_000)]);
const zoneBoundary = finite.min(0).max(300);
const heartRateZoneSchema = z.object({
  zone: z.number().int().min(1).max(9), lowerBoundBpm: zoneBoundary.optional(),
  upperBoundBpm: zoneBoundary.optional(), seconds,
}).strict().refine(zone=>zone.lowerBoundBpm===undefined || zone.upperBoundBpm===undefined || zone.upperBoundBpm>zone.lowerBoundBpm);
const workoutSchema = z.object({
  isSample: z.literal(false), date: z.iso.datetime({offset: true}), runID: z.uuid().optional(),
  distanceMeters: finite.min(0).max(1_000_000).optional(), movingSeconds: finite.min(0).max(604_800).optional(),
  averagePaceSecondsPerKm: finite.positive().max(36_000).optional(), averageHeartRate: finite.positive().max(300).optional(),
  pacingVariation: finite.min(0).max(10_000).optional(), unitRaw: z.enum(['metric', 'imperial']), language: z.enum(['en', 'de']),
  elapsedSeconds: finite.min(0).max(604_800).optional(),
  activeEnergyKcal: finite.min(0).max(100_000).optional(), totalEnergyKcal: finite.min(0).max(100_000).optional(),
  elevationGainMeters: finite.min(0).max(100_000).optional(), maxHeartRate: finite.positive().max(300).optional(),
  averagePowerWatts: power.optional(),
  averageCadenceStepsPerMinute: cadence.optional(),
  perceivedEffort: finite.min(1).max(10).optional(), sourceName: z.string().trim().min(1).max(80).optional(),
  weatherTemperatureCelsius: finite.min(-100).max(70).optional(),
  weatherHumidityPercent: finite.min(0).max(100).optional(),
  indoor: z.boolean().optional(), splits: z.array(splitSchema).max(64).optional(),
  totalSplitCount: z.number().int().min(0).max(1000).optional(),
  paceSeries: z.array(pacePointSchema).max(64).optional(),
  heartRateCoverage: finite.min(0).max(1).optional(), belowZoneOneSeconds: seconds.optional(),
  heartRateZoneSource: z.enum(['appleSystem','appleUser','appleApp','runnerCalculated']).optional(),
  heartRateZones: z.array(heartRateZoneSchema).max(9).optional(),
  postWorkoutHeartRate: z.array(z.tuple([finite.min(0).max(120), heartRate])).max(16).optional(),
}).strict().superRefine((workout, context)=>{
  const zones=workout.heartRateZones;
  const invalid=(message:string,path:(string|number)[]=[])=>context.addIssue({code:'custom',message,path:['heartRateZones',...path]});
  if(workout.heartRateZoneSource && !zones?.length) {
    invalid('Zone provenance requires zone data.');
    return;
  }
  if(!zones)return;
  const recorded=workout.heartRateZoneSource?.startsWith('apple')===true;
  if(recorded) {
    // A recorded group preserves all of its original, contiguous zones. Apple
    // uses unbounded first/last zones instead of a separate below-zone bucket.
    if(zones.length<3)invalid('Recorded zone groups contain 3 to 9 zones.');
    if(workout.belowZoneOneSeconds!==undefined)invalid('Recorded groups already include the lower unbounded range.');
    zones.forEach((zone,index)=>{
      if(zone.zone!==index+1)invalid('Recorded zones must be ordered and complete.',[index,'zone']);
      if(index===0 ? zone.lowerBoundBpm!==undefined : zone.lowerBoundBpm===undefined)
        invalid('Only the first recorded zone has no lower bound.',[index,'lowerBoundBpm']);
      if(index===zones.length-1 ? zone.upperBoundBpm!==undefined : zone.upperBoundBpm===undefined)
        invalid('Only the last recorded zone has no upper bound.',[index,'upperBoundBpm']);
      if(index>0 && zone.lowerBoundBpm!==zones[index-1]!.upperBoundBpm)
        invalid('Recorded zone boundaries must be contiguous.',[index,'lowerBoundBpm']);
    });
  } else {
    // Retain the existing wire shape for older clients and calculated summaries,
    // including representative/partial arrays with at most five zones.
    if(zones.length>5)invalid('Calculated summaries contain at most five zones.');
    zones.forEach((zone,index)=>{
      if(zone.zone>5 || zone.lowerBoundBpm===undefined || zone.lowerBoundBpm<=0
        || (zone.upperBoundBpm!==undefined && zone.upperBoundBpm<=0))
        invalid('Calculated zones require the legacy positive lower bound.',[index]);
    });
  }
});
export const requestSchema = z.object({
  conversationId: z.uuid(), requestId: z.uuid(), prompt: z.string().trim().min(1).max(2000),
  history: z.array(z.object({role: z.enum(['user','assistant']), text: z.string().min(1).max(12_000)}).strict()).max(24),
  profile: profileSchema, workout: workoutSchema.optional(), language: z.enum(['en','de']), consentVersion: z.enum([CONSENT_VERSION, LEGACY_CONSENT_VERSION]),
}).strict();
export type ChatRequest = z.infer<typeof requestSchema>;
export type RunnerChatProfile = z.infer<typeof profileSchema>;
export type Identity = {uid: string};
export type Usage = {inputTokens: number; outputTokens: number; costUsd: number};
export interface ChatProvider {
  classify(request: ChatRequest, deadline?: number): Promise<{allowed: boolean; usage: Usage}>;
  answer(request: ChatRequest, onDelta: (text: string) => Promise<void>, deadline?: number): Promise<{reply: string; usage: Usage}>;
}
const legacyWorkoutKeys = new Set([
  'isSample', 'date', 'runID', 'distanceMeters', 'movingSeconds', 'averagePaceSecondsPerKm',
  'averageHeartRate', 'pacingVariation', 'unitRaw', 'language',
]);
const richWorkoutKeys = new Set(Object.keys(workoutSchema.shape).filter(key=>!legacyWorkoutKeys.has(key)));
export function parseRequest(body: unknown): ChatRequest {
  const supplied = body && typeof body === 'object' ? body as Record<string, unknown> : undefined;
  const version = supplied?.consentVersion;
  if (version !== CONSENT_VERSION && version !== LEGACY_CONSENT_VERSION)
    throw new APIError('CONSENT_REQUIRED', 403, 'Please review and accept the current AI sharing consent.');
  if (version === LEGACY_CONSENT_VERSION) {
    const profile = supplied?.profile, workout = supplied?.workout;
    const hasGender = profile && typeof profile === 'object' && Object.hasOwn(profile, 'gender');
    const hasRicherWorkout = workout && typeof workout === 'object' && Object.keys(workout).some(key=>richWorkoutKeys.has(key));
    if (hasGender || hasRicherWorkout)
      throw new APIError('CONSENT_REQUIRED', 403, 'Please review the updated workout and profile sharing consent.');
  }
  const result = requestSchema.safeParse(body);
  if (!result.success) {
    const profile = result.error.issues.some(issue => issue.path[0] === 'profile');
    throw new APIError(profile ? 'PROFILE_INVALID' : 'INVALID_REQUEST', 400, profile ? 'A valid adult runner profile is required.' : 'The chat request is invalid.');
  }
  return result.data;
}
