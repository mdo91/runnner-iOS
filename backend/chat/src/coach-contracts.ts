import {z} from 'zod';
import {APIError, type Usage} from './contracts.js';

export const COACH_CONSENT_VERSION = 'openai-coach-guest-v1';

const requestSchema = z.strictObject({
  requestId: z.uuid(),
  message: z.string().trim().min(1).max(2000),
  language: z.enum(['en', 'de']),
  consentVersion: z.literal(COACH_CONSENT_VERSION),
});

export type CoachRequest = z.infer<typeof requestSchema>;
export type CoachMessage = Pick<CoachRequest, 'message' | 'language'>;

export function parseCoachRequest(body: unknown): CoachRequest {
  const parsed = requestSchema.safeParse(body);
  if (parsed.success) return parsed.data;
  if (parsed.error.issues.some(issue => issue.path[0] === 'consentVersion')) {
    throw new APIError('CONSENT_REQUIRED', 403, 'Please review and accept the current Coach AI consent.');
  }
  throw new APIError('INVALID_REQUEST', 400, 'The Coach AI request is invalid.');
}

const weekday = z.number().int().min(1).max(7);
const duration = z.number().int().min(1).max(300);
const day = z.strictObject({
  date: z.iso.date().nullable(),
  weekday: weekday.nullable(),
  relative: z.enum(['today', 'tomorrow', 'next']).nullable(),
}).refine(value => Object.values(value).filter(item => item !== null).length === 1, 'Specify one target day.');

const create = z.strictObject({
  type: z.literal('create_plan'),
  goal: z.enum(['5k', '10k', 'half_marathon', 'marathon']).nullable(),
  raceDate: z.iso.date().nullable(),
  availableWeekdays: z.array(weekday).min(1).max(7).nullable(),
  longRunWeekday: weekday.nullable(),
  minutesPerRun: duration.nullable(),
}).refine(value => {
  const days = value.availableWeekdays;
  return days === null || (new Set(days).size === days.length &&
    (value.longRunWeekday === null || days.includes(value.longRunWeekday)));
}, 'Use distinct available weekdays and select a long run from those days.');

const edit = z.strictObject({
  type: z.literal('edit_plan'),
  action: z.enum(['move', 'shorten', 'switch_to_easy', 'rest', 'skip']),
  target: day,
  moveTo: day.nullable(),
  durationMinutes: duration.nullable(),
}).refine(value => (value.action === 'move') === (value.moveTo !== null) &&
  (value.action === 'shorten') === (value.durationMinutes !== null),
'Supply a destination for a move or an explicit duration for a shorten action.');

const clarify = z.strictObject({
  type: z.literal('clarify'),
  question: z.string().trim().min(1).max(300),
});

// Structured Outputs require an object root even when its field is a union.
export const coachResponseSchema = z.strictObject({
  intent: z.discriminatedUnion('type', [create, edit, clarify]),
});

export type CoachResponse = z.infer<typeof coachResponseSchema>;

export interface CoachProvider {
  draft(input: CoachMessage): Promise<{response: CoachResponse; usage: Usage}>;
}
