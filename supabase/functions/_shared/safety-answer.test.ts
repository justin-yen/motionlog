import { assertEquals } from "jsr:@std/assert";
import { isRelevantSafetyAnswer, safetyAnswerOutput } from "./safety-answer.ts";

Deno.test("relevant replies may be hosted; ambient conversation stays local", () => {
  for (const reply of ["Let's move on to the next exercise.", "I think I'm done.", "I'm not sure."]) {
    assertEquals(isRelevantSafetyAnswer(reply), true, reply);
  }
  for (const reply of ["Continue the meeting.", "The bus is late.", ""]) {
    assertEquals(isRelevantSafetyAnswer(reply), false, reply);
  }
});

Deno.test("only allowed decisions grounded in the spoken reply can be applied", () => {
  const reply = "Let's move on to the next exercise.";
  assertEquals(safetyAnswerOutput({ intent: "continue", evidence: reply }, reply), { intent: "continue" });
  assertEquals(safetyAnswerOutput({ intent: "continue", evidence: "let’s move on to the next exercise" }, reply), { intent: "continue" });
  assertEquals(safetyAnswerOutput({ intent: "end", evidence: "stop" }, reply), { intent: "unclear" });
  assertEquals(safetyAnswerOutput({ intent: "skip", evidence: reply }, reply), { intent: "unclear" });
  assertEquals(safetyAnswerOutput({ intent: "unclear", evidence: null }, reply), { intent: "unclear" });
  const hesitant = "Maybe I should continue the workout.";
  assertEquals(safetyAnswerOutput({ intent: "continue", evidence: "continue the workout" }, hesitant), { intent: "unclear" });
});
