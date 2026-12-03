import {
  WORKOUT_INSTRUCTIONS,
  WORKOUT_SCHEMA,
  describesUnperformedWorkout,
  workoutClientOutput,
  workoutModelInput,
} from "../_shared/workout-command.ts";

import {
  isRelevantSafetyAnswer,
  isSafetyAnswerRequest,
  SAFETY_ANSWER_INSTRUCTIONS,
  SAFETY_ANSWER_SCHEMA,
  safetyAnswerOutput,
} from "../_shared/safety-answer.ts";

function respond(status: number, body: unknown): Response {
  return Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
}

async function requireUser(request: Request): Promise<Response | null> {
  const authorization = request.headers.get("Authorization");
  if (!authorization?.startsWith("Bearer ")) return respond(401, { error: "Sign in to interpret a workout." });
  const baseURL = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_ANON_KEY");
  if (!baseURL || !key) return respond(503, { error: "Workout interpretation is unavailable." });
  try {
    const user = await fetch(new URL("/auth/v1/user", baseURL), {
      headers: { Authorization: authorization, apikey: key },
      signal: AbortSignal.timeout(3_000),
    });
    if (user.status === 401 || user.status === 403) return respond(401, { error: "Sign in to interpret a workout." });
    if (!user.ok) return respond(503, { error: "Workout interpretation is unavailable." });
    return null;
  } catch {
    return respond(503, { error: "Workout interpretation is unavailable." });
  }
}

Deno.serve(async (request) => {
  if (request.method !== "POST") return respond(405, { error: "Method not allowed." });
  const authFailure = await requireUser(request);
  if (authFailure) return authFailure;

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return respond(400, { error: "Invalid workout request." });
  }
  let safetyTranscript: string | undefined;
  let context: ReturnType<typeof workoutModelInput> | undefined;
  if (isSafetyAnswerRequest(body)) {
    if (typeof body.transcript !== "string" || !body.transcript.trim() || body.transcript.length > 8000) {
      return respond(400, { error: "Invalid safety answer." });
    }
    if (!isRelevantSafetyAnswer(body.transcript)) return respond(200, { intent: "unclear" });
    safetyTranscript = body.transcript;
  } else {
    try {
      context = workoutModelInput(body);
    } catch {
      return respond(400, { error: "Invalid version 2 workout request." });
    }
    if (describesUnperformedWorkout(context.input.transcript)) {
      return respond(200, { version: 2, commands: [{ intent: "unclear" }], clarification: null });
    }
  }
  const input = context?.input ?? { transcript: safetyTranscript };
  const instructions = context ? WORKOUT_INSTRUCTIONS : SAFETY_ANSWER_INSTRUCTIONS;
  const format = context
    ? { name: "workout_command", schema: WORKOUT_SCHEMA }
    : { name: "safety_answer", schema: SAFETY_ANSWER_SCHEMA };

  const key = Deno.env.get("OPENAI_API_KEY")?.trim();
  if (!key) return respond(503, { error: "Workout interpretation is unavailable." });

  let response: Response;
  try {
    response = await fetch("https://api.openai.com/v1/responses", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      signal: AbortSignal.timeout(9_000),
      body: JSON.stringify({
        model: Deno.env.get("OPENAI_MODEL") ?? "gpt-4o-mini",
        instructions,
        input: JSON.stringify(input),
        store: false,
        text: { format: { type: "json_schema", strict: true, ...format } },
      }),
    });
  } catch (error) {
    const code = error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name)
      ? "provider_timeout" : "provider_connection_failed";
    console.error("Workout interpretation provider request failed", code);
    return respond(503, { error: "Workout interpretation is unavailable.", code });
  }

  try {
    if (!response.ok) {
      const provider = await response.json().catch(() => null);
      const upstreamCode = provider?.error?.code;
      const codes = ["invalid_api_key", "insufficient_quota", "model_not_found", "rate_limit_exceeded"];
      const code = codes.includes(upstreamCode) ? upstreamCode : "provider_rejected";
      console.error("Workout interpretation provider status", response.status, code);
      const status = response.status === 429 || response.status === 401 || response.status === 403 ? 503 : 502;
      return respond(status, { error: "Workout interpretation is unavailable.", code });
    }

    const payload = await response.json().catch(() => null);
    if (!payload || typeof payload !== "object") {
      return respond(502, { error: "Workout interpretation is unavailable.", code: "invalid_provider_json" });
    }
    const content = Array.isArray(payload.output)
      ? payload.output.flatMap((item: { content?: unknown[] }) => item.content ?? [])
      : [];
    const output = typeof payload.output_text === "string" ? payload.output_text
      : content.find((part: { type: string }) => part.type === "output_text")?.text;
    if (typeof output !== "string" || !output.trim()) {
      const refused = content.some((part: { type: string }) => part.type === "refusal");
      const code = refused ? "provider_refusal" : payload.status === "incomplete" ? "provider_incomplete" : "provider_no_output";
      return respond(502, { error: "Workout interpretation is unavailable.", code });
    }
    let structured: unknown;
    try {
      structured = JSON.parse(output);
    } catch {
      return respond(502, { error: "Workout interpretation is unavailable.", code: "provider_output_not_json" });
    }
    if (!context) return respond(200, safetyAnswerOutput(structured, safetyTranscript ?? ""));
    try {
      return respond(200, workoutClientOutput(structured, context));
    } catch (error) {
      const reasons = new Map([
        ["Invalid object.", "output_object"], ["Invalid list.", "output_list"], ["Invalid selection.", "output_selection"],
        ["Invalid command intent.", "output_intent"], ["Invalid command operation.", "output_operation"],
        ["Invalid weight unit.", "output_weight_unit"], ["Invalid text.", "output_text"],
        ["Invalid set index.", "output_set_index"], ["Invalid set count.", "output_set_count"],
        ["Invalid repetitions.", "output_repetitions"], ["Invalid duration.", "output_duration"],
        ["Invalid pain rating.", "output_pain_rating"], ["Invalid integer.", "output_integer"], ["Invalid boolean.", "output_boolean"],
        ["Quote was not in transcript.", "output_quote"], ["Unknown move reference.", "output_move"],
        ["Missing performed values.", "output_values"], ["Unsupported command combination.", "output_combination"],
        ["Missing symptom quote.", "output_symptom"], ["Invalid clarification.", "output_clarification"],
      ]);
      const reason = error instanceof Error ? reasons.get(error.message) ?? "output_validation" : "output_validation";
      console.error("Workout interpretation rejected a structured result", reason);
      return respond(502, { error: "Workout interpretation is unavailable.", code: reason });
    }
  } catch {
    // Do not include request, model response, or transcript in diagnostics.
    console.error("Workout interpretation received an invalid structured result");
    return respond(502, { error: "Workout interpretation is unavailable.", code: "invalid_provider_result" });
  }
});
