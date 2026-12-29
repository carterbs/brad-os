import { readFileSync } from 'node:fs';
import { initializeApp, deleteApp } from 'firebase-admin/app';
import { getFirestore, type DocumentReference } from 'firebase-admin/firestore';
import { expect, it } from 'vitest';
import { mealPlanSessionSchema } from '../../schemas/mealplan.schema.js';
import { MealPlanSessionRepository } from '../../repositories/mealplan-session.repository.js';
import {
  DEFAULT_VACATION_USER_ID,
  VacationRepository,
} from '../../repositories/vacation.repository.js';
import { runWithEnvironment } from '../../runtime/environment-context.js';
import { createMealPlanPolicyGuard } from '../../services/mealplan-vacation.service.js';
import { MealPlanPolicyConflictError, type MealPlanEntry } from '../../shared.js';

it('persistence: stale finalization leaves the session and meal recency unchanged', async () => {
  if (process.env['FIRESTORE_EMULATOR_HOST'] !== '127.0.0.1:8080') {
    throw new Error('This integration test requires the disposable local Firestore emulator');
  }
  const app = initializeApp({ projectId: 'demo-jev-eval' }, 'jev-finalize-cas-' + process.pid);
  const db = getFirestore(app);
  const repository = new MealPlanSessionRepository(db);
  const fixture = JSON.parse(readFileSync(new URL('./fixtures/may-catalog.json', import.meta.url), 'utf8')) as unknown;
  const catalog = mealPlanSessionSchema.shape.meals_snapshot.parse(fixture);
  const id = 'jev-finalize-cas-' + process.pid;
  const old = { ...catalog.find((meal) => meal.name === 'Garlic linguine')!, id: id + '-old', last_planned: null };
  const replacement = { ...catalog.find((meal) => meal.name === 'Frozen Pizza')!, id: id + '-new', last_planned: null };
  const sessionRef = db.collection('dev_meal_plan_sessions').doc(id);
  const mealRefs = [old, replacement].map((meal) => db.collection('dev_meals').doc(meal.id));
  const plan: MealPlanEntry[] = [{ day_index: 1, meal_track: 'family', meal_type: 'dinner', meal_id: old.id, meal_name: old.name }];
  const timestamp = '2026-09-20T12:00:00.000Z';
  try {
    const batch = db.batch();
    batch.set(sessionRef, { plan, meals_snapshot: [old, replacement], history: [], is_finalized: false, created_at: timestamp, updated_at: timestamp });
    for (const meal of [old, replacement]) batch.set(db.collection('dev_meals').doc(meal.id), meal);
    await batch.commit();
    const initial = await runWithEnvironment('dev', () => repository.findById(id));
    expect(initial).not.toBeNull();

    // A new conversation can have the same timestamp and unchanged plan.
    await sessionRef.update({ history: [{ role: 'user', content: 'Keep this draft for now.' }] });
    const beforeHistoryConflict = (await sessionRef.get()).data();
    const mealsBefore = await Promise.all(mealRefs.map(async (ref) => (await ref.get()).data()));
    expect(await runWithEnvironment('dev', () => repository.finalize(id, initial!))).toBeNull();
    expect((await sessionRef.get()).data()).toEqual(beforeHistoryConflict);
    expect(await Promise.all(mealRefs.map(async (ref) => (await ref.get()).data()))).toEqual(mealsBefore);

    const beforePlanChange = await runWithEnvironment('dev', () => repository.findById(id));
    expect(beforePlanChange).not.toBeNull();
    const updatedPlan = [{ ...plan[0]!, meal_id: replacement.id, meal_name: replacement.name }];
    await sessionRef.update({ plan: updatedPlan });
    const beforePlanConflict = (await sessionRef.get()).data();
    expect(await runWithEnvironment('dev', () => repository.finalize(id, beforePlanChange!))).toBeNull();
    expect((await sessionRef.get()).data()).toEqual(beforePlanConflict);
    expect(await Promise.all(mealRefs.map(async (ref) => (await ref.get()).data()))).toEqual(mealsBefore);

    const current = await runWithEnvironment('dev', () => repository.findById(id));
    expect(current).not.toBeNull();
    const finalized = await runWithEnvironment('dev', () => repository.finalize(id, current!));
    expect(finalized?.is_finalized).toBe(true);
    expect(finalized?.plan).toEqual(updatedPlan);
    expect(finalized?.history).toEqual(current!.history);
    expect(await runWithEnvironment('dev', () => repository.findById(id))).toEqual(finalized);
    expect((await mealRefs[0]!.get()).data()).toEqual(mealsBefore[0]);
    expect((await mealRefs[1]!.get()).get('last_planned')).toBe(finalized!.updated_at);
    expect((await mealRefs[1]!.get()).get('updated_at')).toBe(finalized!.updated_at);
  } finally {
    const cleanup = db.batch();
    cleanup.delete(sessionRef);
    for (const ref of mealRefs) cleanup.delete(ref);
    await cleanup.commit();
    await db.terminate();
    await deleteApp(app);
  }
});

it('persistence: dated week identity and policy guards stay atomic across create, critique, and finalize', async () => {
  if (process.env['FIRESTORE_EMULATOR_HOST'] !== '127.0.0.1:8080') {
    throw new Error('This integration test requires the disposable local Firestore emulator');
  }
  const unique = 'mealplan-vacation-' + process.pid;
  const app = initializeApp({ projectId: unique }, unique);
  const db = getFirestore(app);
  const repository = new MealPlanSessionRepository(db);
  const vacationRepository = new VacationRepository(db);
  const fixture = JSON.parse(
    readFileSync(new URL('./fixtures/may-catalog.json', import.meta.url), 'utf8')
  ) as unknown;
  const catalog = mealPlanSessionSchema.shape.meals_snapshot.parse(fixture);
  const awayMeal = {
    ...catalog.find((meal) => meal.name === 'Garlic linguine')!,
    id: unique + '-away',
    last_planned: null,
  };
  const homeMeal = {
    ...catalog.find((meal) => meal.name === 'Frozen Pizza')!,
    id: unique + '-home',
    last_planned: null,
  };
  const replacementMeal = {
    ...catalog.find((meal) => meal.name === 'Beef Tacos, tortilla chips')!,
    id: unique + '-replacement',
    last_planned: null,
  };
  const sessionId = unique + '-session';
  const sessionRef = db.collection('dev_meal_plan_sessions').doc(sessionId);
  let createdSessionRef: DocumentReference | null = null;
  const mealRefs = [awayMeal, homeMeal, replacementMeal].map((meal) =>
    db.collection('dev_meals').doc(meal.id)
  );
  const timestamp = '2026-12-29T12:00:00.000Z';
  const plan: MealPlanEntry[] = [
    { day_index: 0, meal_track: 'family', meal_type: 'dinner', meal_id: awayMeal.id, meal_name: awayMeal.name },
    { day_index: 2, meal_track: 'family', meal_type: 'dinner', meal_id: homeMeal.id, meal_name: homeMeal.name },
  ];
  const policyDoc = db.doc(`dev_users/${DEFAULT_VACATION_USER_ID}/integrations/vacationPolicy`);

  const writePolicyRevision = async (revision: number): Promise<void> => {
    await runWithEnvironment('dev', () => vacationRepository.runTransaction(async (transaction) => {
      const existing = await vacationRepository.readInTransaction(transaction);
      vacationRepository.writePolicy(transaction, DEFAULT_VACATION_USER_ID, {
        revision,
        planningTimeZone: existing?.planningTimeZone ?? 'America/New_York',
        windows: [{
          id: 'meal-trip',
          startDate: '2027-01-18',
          lastAwayDate: '2027-01-18',
          scopes: ['meals'],
        }],
        createdAt: existing?.createdAt ?? timestamp,
        updatedAt: timestamp,
      });
    }));
  };

  try {
    const seed = db.batch();
    seed.set(sessionRef, {
      week_start: '2027-01-18',
      policy_revision: 1,
      plan,
      meals_snapshot: [awayMeal, homeMeal, replacementMeal],
      history: [],
      is_finalized: false,
      created_at: timestamp,
      updated_at: timestamp,
    });
    for (const meal of [awayMeal, homeMeal, replacementMeal]) {
      seed.set(db.collection('dev_meals').doc(meal.id), meal);
    }
    await seed.commit();
    await writePolicyRevision(1);

    const created = await runWithEnvironment('dev', () => repository.create(
      {
        week_start: '2027-01-25',
        policy_revision: 1,
        plan: [],
        meals_snapshot: [],
        history: [],
        is_finalized: false,
      },
      createMealPlanPolicyGuard(1, db)
    ));
    createdSessionRef = db.collection('dev_meal_plan_sessions').doc(created.id);
    expect(created.week_start).toBe('2027-01-25');
    expect(created.policy_revision).toBe(1);

    const initial = await runWithEnvironment('dev', () => repository.findById(sessionId));
    expect(initial?.week_start).toBe('2027-01-18');
    expect(initial?.policy_revision).toBe(1);

    await writePolicyRevision(2);

    await expect(runWithEnvironment('dev', () => repository.create(
      {
        week_start: '2027-01-25',
        policy_revision: 2,
        plan: [],
        meals_snapshot: [],
        history: [],
        is_finalized: false,
      },
      createMealPlanPolicyGuard(1, db)
    ))).rejects.toBeInstanceOf(MealPlanPolicyConflictError);
    const laterWeek = await runWithEnvironment('dev', () =>
      repository.findLatestForWeek('2027-01-25')
    );
    expect(laterWeek?.id).toBe(created.id);

    const replacementPlan: MealPlanEntry[] = [
      plan[0]!,
      { ...plan[1]!, meal_id: replacementMeal.id, meal_name: replacementMeal.name },
    ];
    await expect(runWithEnvironment('dev', () => repository.applyCritiqueUpdates(
      sessionId,
      { role: 'user', content: 'Swap home dinner' },
      { role: 'assistant', content: 'Updated home dinner.' },
      replacementPlan,
      initial!,
      createMealPlanPolicyGuard(1, db)
    ))).rejects.toBeInstanceOf(MealPlanPolicyConflictError);
    expect((await sessionRef.get()).data()?.plan).toEqual(plan);

    expect(await runWithEnvironment('dev', () => repository.applyCritiqueUpdates(
      sessionId,
      { role: 'user', content: 'Swap home dinner' },
      { role: 'assistant', content: 'Updated home dinner.' },
      replacementPlan,
      initial!,
      createMealPlanPolicyGuard(2, db)
    ))).toBe(true);
    const reviewed = await runWithEnvironment('dev', () => repository.findById(sessionId));
    expect(reviewed?.plan).toEqual(replacementPlan);

    await expect(runWithEnvironment('dev', () => repository.finalize(
      sessionId,
      reviewed!,
      undefined,
      {
        awayDayIndices: [0],
        policyGuard: createMealPlanPolicyGuard(1, db),
      }
    ))).rejects.toBeInstanceOf(MealPlanPolicyConflictError);
    expect((await sessionRef.get()).data()?.is_finalized).toBe(false);

    const finalized = await runWithEnvironment('dev', () => repository.finalize(
      sessionId,
      reviewed!,
      undefined,
      {
        awayDayIndices: [0],
        policyGuard: createMealPlanPolicyGuard(2, db),
      }
    ));
    expect(finalized?.is_finalized).toBe(true);
    expect(finalized?.plan).toEqual(replacementPlan);
    expect((await mealRefs[0]!.get()).data()?.last_planned).toBeNull();
    expect((await mealRefs[1]!.get()).data()?.last_planned).toBeNull();
    expect((await mealRefs[2]!.get()).data()?.last_planned).toBe(finalized?.updated_at);
    const datedLookup = await runWithEnvironment('dev', () =>
      repository.findLatestForWeek('2027-01-18')
    );
    expect(datedLookup).toEqual(finalized);
  } finally {
    const cleanup = db.batch();
    cleanup.delete(sessionRef);
    if (createdSessionRef !== null) cleanup.delete(createdSessionRef);
    cleanup.delete(policyDoc);
    for (const ref of mealRefs) cleanup.delete(ref);
    await cleanup.commit();
    await db.terminate();
    await deleteApp(app);
  }
});
