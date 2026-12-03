import { assertEquals, assertThrows } from "jsr:@std/assert";
import { describesUnperformedWorkout, workoutClientOutput, workoutModelInput } from "./workout-command.ts";

const first = "00000000-0000-0000-0000-000000000001";
const second = "00000000-0000-0000-0000-000000000002";
const context = (transcript: string, fillsPrescriptionForSetCount = false) => workoutModelInput({
  version: 2,
  transcript,
  fillsPrescriptionForSetCount,
  moves: [
    { id: first, name: "Band external rotation", trackingMode: "reps", slots: 3, targetReps: 20 },
    { id: second, name: "Side plank", trackingMode: "duration", slots: 3, targetSeconds: 30 },
  ],
  currentItemID: first,
  currentSet: 2,
  lastItemID: second,
  lastSetIndexes: [1, 2],
  ownerID: "private identifier",
});

Deno.test("model context omits stable identifiers and prescribed values", () => {
  const { input } = context("A dozen reps.");
  assertEquals(input.moves, [
    { ref: "move_1", name: "Band external rotation", trackingMode: "reps", slots: 3 },
    { ref: "move_2", name: "Side plank", trackingMode: "duration", slots: 3 },
  ]);
  assertEquals(input.currentMove, "move_1");
  assertEquals(input.lastMove, "move_2");
});

Deno.test("recognizes a hosted set with a verbatim symptom and note", () => {
  const phrase = "I managed a dozen reps. I moved slowly. My shoulder hurts.";
  const result = workoutClientOutput({
    commands: [
      { intent: "log_sets", moveRef: "move_1", operation: "current", defaults: { reps: 12, note: "I moved slowly" } },
      { intent: "symptom", moveRef: "move_1", symptom: "my shoulder hurts" },
    ],
  }, context(phrase));
  assertEquals(result.version, 2);
  assertEquals(result.commands[0].itemID, first);
  assertEquals(result.commands[0].operation, null);
  assertEquals(result.commands[0].defaults?.reps, 12);
  assertEquals(result.commands[0].defaults?.note, "I moved slowly");
  assertEquals(result.commands[1].symptom, "My shoulder hurts");
});

Deno.test("keeps shared values and exceptions in a multi-set report", () => {
  const result = workoutClientOutput({ commands: [{
    intent: "log_sets", moveRef: "move_2", count: 30, defaults: { durationSeconds: 30 },
    sets: [{ index: 2, values: { durationSeconds: 25 } }, { index: -1, values: { durationSeconds: 15 } }],
  }] }, context("Three sets: thirty seconds, then twenty-five and fifteen."));
  assertEquals(result.commands[0].count, 3);
  assertEquals(result.commands[0].sets?.map((set) => [set.index, set.values.durationSeconds]), [[2, 25], [-1, 15]]);
});

Deno.test("a stated set count can defer all prescribed values to the app", () => {
  const command = { intent: "log_sets", moveRef: "move_2", count: 2, defaults: null };
  const result = workoutClientOutput({ commands: [command] }, context("I got both sets done.", true));
  assertEquals(result.commands[0].count, 2);
  assertEquals(result.commands[0].defaults, null);
  assertThrows(() => workoutClientOutput({ commands: [command] }, context("I did two repetitions.", true)));
  assertThrows(() => workoutClientOutput({ commands: [command] }, context("I got both sets done.")));
});

Deno.test("a named correction uses the actual set index", () => {
  const result = workoutClientOutput({ commands: [{
    intent: "amend", moveRef: "move_2", defaults: { durationSeconds: 25 }, sets: [{ index: 2, values: {} }],
  }] }, context("Correct side plank set two to twenty-five seconds."));
  assertEquals(result.commands[0].itemID, second);
  assertEquals(result.commands[0].defaults?.durationSeconds, 25);
  assertEquals(result.commands[0].sets?.[0].index, 2);
});

Deno.test("rejects invalid references, missing performance, unwritten symptoms and out-of-range pain", () => {
  const request = context("I did a dozen reps, pain five.");
  for (const command of [
    { intent: "log_sets", moveRef: "move_99", defaults: { reps: 12 } },
    { intent: "log_sets", moveRef: "move_1", defaults: { pain: 5 } },
    { intent: "symptom", symptom: "Chest pain" },
    { intent: "log_sets", defaults: { reps: 12, pain: 11 } },
  ]) {
    assertThrows(() => workoutClientOutput({ commands: [command] }, request));
  }
});

Deno.test("requires two distinct resolved clarification options", () => {
  const options = [10, 12].map((reps) => ({
    label: `${reps} reps`, commands: [{ intent: "log_sets", defaults: { reps } }],
  }));
  const req = context("It was ten or a dozen reps.");
  const result = workoutClientOutput({ commands: [], clarification: { question: "How many reps?", options } }, req);
  assertEquals(result.clarification?.options.map(({ label }) => label), ["10 reps", "12 reps"]);
  assertThrows(() => workoutClientOutput({ commands: [], clarification: { question: "How many reps?", options: [options[0]] } }, req));
});


Deno.test("a rep quantity cannot inflate set count and an attached pain quote is preserved", () => {
  const req = context("I managed a dozen reps with the red band. Pain was five out of ten.");
  const result = workoutClientOutput({ commands: [{
    intent: "log_sets", moveRef: "move_1", count: 12,
    defaults: { reps: 12, bandResistance: "red", pain: 5 }, symptom: "Pain was five out of ten.",
  }] }, req);
  assertEquals(result.commands[0].count, null);
  assertEquals(result.commands[0].defaults?.reps, 12);
  assertEquals(result.commands[0].defaults?.bandResistance, "Red band");
  assertEquals(result.commands[1].intent, "symptom");
  assertEquals(result.commands[1].symptom, "Pain was five out of ten.");
});


Deno.test("explicitly enumerated from-zero output is mapped to the stated sets", () => {
  const req = context("Three rounds, thirty, twenty-five and fifteen seconds.");
  const result = workoutClientOutput({ commands: [{
    intent: "log_sets", count: 3, moveRef: "move_2",
    sets: [30, 25, 15].map((durationSeconds, index) => ({ index, values: { reps: 0, durationSeconds } })),
  }] }, req);
  assertEquals(result.commands[0].sets?.map((set) => [set.index, set.values.reps, set.values.durationSeconds]),
    [[1, null, 30], [2, null, 25], [3, null, 15]]);
});


Deno.test("hypothetical and negated work stays outside the model request", () => {
  assertEquals(describesUnperformedWorkout("I plan to do eight repetitions tomorrow."), true);
  assertEquals(describesUnperformedWorkout("Don't log eight reps."), true);
  assertEquals(describesUnperformedWorkout("I'll do three sets after lunch."), true);
  assertEquals(describesUnperformedWorkout("I managed a dozen repetitions. My shoulder hurts."), false);
});
