import type { Transaction } from 'firebase-admin/firestore';
import type { VacationSnapshot } from './vacation.js';

export interface WorkoutServiceOptions {
  now?: () => Date;
  readVacation?: (transaction?: Transaction) => Promise<VacationSnapshot>;
}
