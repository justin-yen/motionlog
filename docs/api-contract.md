# MVP API contract

All user-owned tables use the authenticated Supabase user ID and Row Level Security. Exercise `name` is the only required prescription field; all targets and media are optional.

## Authentication

### Request SMS code

`POST /auth/v1/otp`

```json
{ "phone": "+12125550123", "create_user": true }
```

### Verify SMS code

`POST /auth/v1/verify`

```json
{ "phone": "+12125550123", "token": "123456", "type": "sms" }
```

The returned access and refresh tokens are stored in the iOS Keychain. Phone numbers remain in Supabase Auth and are not duplicated into health-data tables.

## Current routine

`GET /rest/v1/routines?scheduled_for=lte.2026-11-06&order=scheduled_for.desc&limit=1&select=*,routine_items(*,exercise:exercises(*))`

For the MVP, `scheduled_for` is the routine version's effective date. The most recent routine whose effective date is today or earlier is the user's current prescription and remains active until a newer version is created. Routine items are ordered by `position`. Exercise logs are date-specific, so changing the current prescription does not rewrite past adherence.

## Exercise log

`POST /rest/v1/exercise_logs`

```json
{
  "session_id": "uuid",
  "exercise_id": "uuid",
  "routine_item_id": "uuid-or-null",
  "performed_at": "2026-11-06T15:20:00Z",
  "sets_completed": 3,
  "reps_per_set": 10,
  "duration_seconds": null,
  "band_resistance": "Red band",
  "weight_value": null,
  "weight_unit": null,
  "notes": null
}
```

Only `exercise_id` is required. Repetition, duration, resistance, weight, and symptom fields may all be omitted.

## Retained voice note

1. Generate an `audio_recordings` ID on the client.
2. Upload the source recording to the private `session-audio` bucket at `{user_id}/{recording_id}.m4a`.
3. Apple speech recognition transcribes the local recording.
4. The authenticated app sends the transcript and current exercise context to `POST /functions/v1/parse-exercise-log`.
5. The Edge Function calls the model with a strict JSON schema, validates its response, and returns nullable structured values. Ambiguous values remain `null`; no separate ambiguity UI is shown.
6. The user confirms or edits populated values in the normal exercise form.
7. Upload the raw audio and create the linked row with `transcript`, `structured_data`, and a completed `transcription_status`.

If local transcription is unavailable, the raw audio is still uploaded with a pending status so a future server worker can retry it.

Raw audio is retained for the MVP. Access is restricted to its owner.

### Parse an exercise transcript

`POST /functions/v1/parse-exercise-log`

The request is authenticated with the user's Supabase access token. Version 1 accepts the transcript, exercise name and tracking mode, and nullable prescription context. The contract retains prescription context for compatibility, but the Edge Function deliberately withholds prescription targets from the model so assigned values cannot be mistaken for completed work.

The response contains nullable fields for sets, repetitions, duration, band resistance, weight, pain, and each-side status plus an array of note fragments. The iOS app accesses this contract through `ExerciseLogParsingService`, allowing the endpoint to move to a standalone MotionLog backend later without changing the form UI.

## History

`GET /rest/v1/exercise_logs?select=*,exercise:exercises(name)&order=performed_at.desc`

## Weekly report

The `weekly_adherence` view aggregates prescribed and completed routine items by week. Symptom notes remain available separately so a report can distinguish adherence from response to exercise.


## Voice workout sessions

Apply `202611300001_voice_workout_sessions.sql` to the environment before enabling server-backed workout saves.

`sessions` holds the routine ID, start and completion times, and `ended_by` (`user` or `auto`). A workout writes one `exercise_logs` row per move touched. The row carries `session_id`, `status` (`completed`, `partial`, or `skipped`), and optional `symptom_text` in the patient's words. Its summary columns contain the number of performed sets, values shared across performed sets, the highest recorded pain rating, and set notes. The first set timestamp is used for the History day.

`exercise_sets` holds final per-set values. Rows include a 1-based index, skipped flag, reps or duration, each-side flag, band or paired weight and unit, pain, note, entry source, performed timestamp, and an optional link to the recording that last changed the set. Skipped sets have no performed quantity. RLS limits rows and their referenced logs and recordings to the signed-in owner.

The app journals draft actions on the device. At Save to History, it uploads retained clips to the private `session-audio` bucket using stable recording IDs and then calls `POST /rest/v1/rpc/save_workout_session`:

| Argument | Meaning |
|---|---|
| `workout_id`, `plan_id` | Stable workout UUID and the prescription snapshot's routine UUID |
| `started`, `completed`, `ending` | Timestamps and ending source |
| `moves`, `recordings`, `sets` | Final exercise log, audio metadata and per-set rows |

The RPC derives ownership from the authenticated user and commits the session, logs, recording metadata, and sets together. Retrying the same workout UUID is idempotent. The draft stays on the phone until the server confirms. An older draft is saved against its own set timestamps, with the last journal event as the completion time, and an automatic save is retried on the next launch or day change after a failed upload. Corrections and Undo are local journal events. Hosted rows receive final values, plus retained audio, transcripts and parsed commands for review and audit.


### Workout command interpretation

The signed-in app calls `POST /functions/v1/interpret-session-command` for unresolved online requests. The version 2 body contains `transcript`, the current and last action’s move and set references, and an array of move IDs, names, tracking modes and slot counts. Supabase verifies the user and replaces the move IDs with temporary references before sending the transcript and context to OpenAI. No audio or prescribed performed values are sent to the provider.

A success response contains `version: 2` and `commands` or a `clarification` with two options. A set command can include `itemID`, `count`, shared `defaults` and `sets` with per-set patches. The service validates references, values and transcript quotations before returning. The iOS client interprets missing move IDs against its local state and applies safety rules. A rejected request, unavailable service or unresolved response retains the recording for Review.

Clients that send `fillsPrescriptionForSetCount: true` can receive a completed set count with no other values. The service verifies that the count comes from the transcript. The client fills in missing prescribed values and preserves any explicit values and exceptions.


**Symptom-sheet answers.** The authenticated `interpret-session-command` endpoint also accepts `{ "mode": "safety_answer", "transcript": "…" }`. The app checks common answer phrases locally and sends only other relevant text. The function returns `{ "intent": "continue" | "end" | "unclear" }` and requires transcript evidence for actionable decisions. An unclear or failed reply leaves the sheet open.
