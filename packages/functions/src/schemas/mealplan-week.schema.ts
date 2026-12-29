import { z } from 'zod';

const civilDatePattern = /^(\d{4})-(\d{2})-(\d{2})$/u;

interface CivilDateParts {
  year: number;
  month: number;
  day: number;
}

function parseCivilDateParts(value: string): CivilDateParts | null {
  const match = civilDatePattern.exec(value);
  if (match === null) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (
    !Number.isInteger(year) ||
    !Number.isInteger(month) ||
    !Number.isInteger(day) ||
    year < 1000 ||
    year > 9999 ||
    month < 1 ||
    month > 12 ||
    day < 1 ||
    day > 31
  ) {
    return null;
  }
  const parsed = new Date(Date.UTC(year, month - 1, day));
  if (
    parsed.getUTCFullYear() !== year ||
    parsed.getUTCMonth() !== month - 1 ||
    parsed.getUTCDate() !== day
  ) {
    return null;
  }
  return { year, month, day };
}

export function isRealCivilDate(value: string): boolean {
  return parseCivilDateParts(value) !== null;
}

export function addCivilDays(value: string, days: number): string {
  const parts = parseCivilDateParts(value);
  if (parts === null || !Number.isInteger(days)) {
    throw new Error(`Invalid civil date or day offset: ${value} (${days})`);
  }
  const shifted = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days));
  const year = shifted.getUTCFullYear();
  const month = shifted.getUTCMonth() + 1;
  const day = shifted.getUTCDate();
  if (year < 1000 || year > 9999) {
    throw new Error(`Civil date out of range: ${value} (${days})`);
  }
  return `${String(year).padStart(4, '0')}-${String(month).padStart(2, '0')}-${String(day).padStart(2, '0')}`;
}

export function mondayForCivilDate(value: string): string {
  const parts = parseCivilDateParts(value);
  if (parts === null) {
    throw new Error(`Invalid civil date: ${value}`);
  }
  const weekday = new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay();
  const offset = weekday === 0 ? -6 : 1 - weekday;
  return addCivilDays(value, offset);
}

export function isMondayDate(value: string): boolean {
  const parts = parseCivilDateParts(value);
  if (parts === null) return false;
  return new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay() === 1;
}

export const mealPlanWeekStartSchema = z
  .string()
  .date()
  .refine(isMondayDate, { message: 'week_start must be a Monday (YYYY-MM-DD)' });
