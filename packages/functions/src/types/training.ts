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
}
export interface HistoryInput {
  today: string;
  closedThrough: string;
  verifiedThrough: string;
  plans: TrainingPlan[];
  sessions: Session[];
}
export interface TrainingEntry extends Session {
  status: 'completed' | 'missed' | 'pending' | 'planned' | 'fulfilled';
  scheduledDate?: string;
  planId?: string;
  credit: number;
  reason: string;
  adherence: 'completed' | 'missed' | 'excluded';
}
export interface TrainingSummary {
  today: string;
  timeZone: string;
  current: number;
  best: number;
  completed: number;
  resolved: number;
  pending: number;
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
