/** Sanitized planned cycling events returned to the native Today screen. */
export type IntervalsCalendarStatus =
  | 'connected'
  | 'not_configured'
  | 'unauthorized'
  | 'forbidden'
  | 'unavailable';

export interface IntervalsPlannedRide {
  /** Stable Intervals.icu calendar event ID, represented as a string. */
  providerId: string;
  date: string;
  title: string;
  activityType: string;
  durationMinutes?: number;
  pairedActivityId?: string;
  /** Canonical BradOS ride linked automatically or by an earlier confirmation. */
  confirmedActivityId?: string;
}

export interface IntervalsPlannedRidesResponse {
  status: IntervalsCalendarStatus;
  events: IntervalsPlannedRide[];
  lastSuccessfulAt: string | null;
  isStale: boolean;
  message: string;
}

export interface IntervalsRideConfirmation {
  activityId: string;
  eventDate: string;
  confirmedAt: string;
}

export interface IntervalsCalendarCache {
  startDate: string;
  endDate: string;
  fetchedAt: string;
  events: IntervalsPlannedRide[];
}

export interface IntervalsCalendarState {
  cache: IntervalsCalendarCache | null;
  confirmations: Record<string, IntervalsRideConfirmation>;
}

export interface IntervalsCalendarRepositoryProtocol {
  read(userId: string): Promise<IntervalsCalendarState>;
  saveSnapshot(userId: string, cache: IntervalsCalendarCache): Promise<void>;
  confirm(
    userId: string,
    eventId: string,
    eventDate: string,
    activityId: string,
    confirmedAt: string
  ): Promise<void>;
  clearConfirmation(userId: string, eventId: string): Promise<void>;
}
