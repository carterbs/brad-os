import type { VacationPause, VacationSnapshot } from './vacation.js';

export type Kind = 'lift' | 'ride' | 'stretch' | 'meditation';
export interface Session {
  id: string;
  kind: Kind;
  date: string;
  name: string;
  time?: string;
  minutes?: number;
}
export interface TrainingPlan extends Session {
  confirmedId?: string;
  skipped?: boolean;
  startedAt?: string;
}
export interface HistoryInput {
  today: string;
  closedThrough: string;
  verifiedThrough: string;
  plans: TrainingPlan[];
  sessions: Session[];
  vacation?: VacationSnapshot | null;
  vacationActivations?: Record<string, string>;
  timeZone?: string;
}
export interface TrainingEntry extends Session {
  status: 'completed' | 'missed' | 'pending' | 'planned' | 'fulfilled' | 'paused';
  scheduledDate?: string;
  planId?: string;
  credit: number;
  reason: string;
  adherence: 'completed' | 'missed' | 'excluded';
  vacationPause?: VacationPause;
}
export interface TrainingSummary {
  today: string;
  timeZone: string;
  current: number;
  best: number;
  completed: number;
  resolved: number;
  pending: number;
  paused: number;
  percent: number | null;
  revision: string;
  coverageStart: string | null;
  verifiedThrough: string | null;
  delayed: boolean;
  todayCredit: number;
}
export interface TrainingHistory {
  summary: TrainingSummary;
  entries: TrainingEntry[];
}
