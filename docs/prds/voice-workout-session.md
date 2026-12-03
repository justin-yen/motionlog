# Voice-first workout session PRD

**Status:** Design approved (Direction A, Set Ladder). Per-set schema and symptom trigger approved.

**Last updated:** December 2, 2026

**Owner:** MotionLog

**Visual spec:** [`design/voice-workout-storyboard.html`](../../design/voice-workout-storyboard.html). Open it in a browser and pick **Direction A**. Frame IDs (`A·07`, `A·07b`, `E·02` …) are referenced throughout this document. Where this PRD and the storyboard disagree, this PRD wins. Directions B (Coach Chat) and C (Glance Coach) were explored and rejected; do not build them.

## Summary

Let a patient complete Today's Routine mostly by voice. One **Start workout** button on Today opens a dedicated workout screen. The patient taps a large mic bar, says what they did ("ten reps with the red band, pain two"), and the set lands right away with an Undo. Throughout, the app keeps track of the current exercise, the current set, completed work, corrections, skips, symptoms and what's left. When the patient stops, a review screen shows the whole session, and nothing reaches History until they tap **Save to History**.

The MVP uses push-to-talk. There's no wake word and no background listening.

## Problem

Today a patient logs each exercise separately: open the move, tap **Log this exercise**, record a voice note, confirm the full-screen readback, save, go back, repeat. That's five or more taps per move, with sweaty hands, while holding a band. The data model also can't represent what actually happens in a session: different reps per set, a skipped set, a symptom mid-exercise, or moves done out of order.

## Goals

- Log a set with one tap and one sentence, with no confirmation step for ordinary sets.
- Support any order, multi-set reports, per-set exceptions, corrections, skips, pause/resume, and questions like "what's next?".
- Never lose data: every action survives an app kill or crash, offline included.
- Handle pain and symptoms safely. Record them in the patient's words, never diagnose, and never change the prescription.
- Keep every voice action available by touch.

## Non-goals (MVP)

- A wake word, always-on listening, background listening, or listening that re-arms after every reply. (Direction B was rejected for noise, privacy and accessibility reasons.)
- An app-led guided coach that prompts each set (Direction C).
- A headphone remote, Action button, or Live Activity as the talk trigger. These are follow-ups.
- Changing the prescription from the workout. Editing the plan stays in the existing routine editor.
- Interrupting the app's speech by voice. Only a tap interrupts.

## Current state (as of this PRD)

The implementer should know these facts about the codebase:

- **Entry:** `TodayRoutineView` (`ios/PTTracker/RoutineViews.swift`) shows a yellow summary card ("N moves to go") and one row per `RoutineItem`. A row opens `ExerciseDetailView`, then `ExerciseLogView`.
- **Voice pipeline:** `AudioRecorder` records to a file. After recording stops, `VoiceLogTranscriber` transcribes it on-device (iOS 26 `SpeechAnalyzer`, with a legacy fallback and a Simulator Whisper helper). `AppModel.parseVoiceLog` calls the `parse-exercise-log` Edge Function, with a local deterministic fallback. `VoiceConfirmView` shows a full-screen confirm, then `AppModel.save` writes one row.
- **Extraction schema** (`supabase/functions/_shared/exercise-log.ts`): `sets_completed`, `reps_per_set`, `duration_seconds`, `band_resistance`, `weight_value`, `weight_unit`, `pain_after`, `each_side`, `note_bullets`. Prescription targets are deliberately **withheld from the model** so it can't mistake the plan for completed work. Keep that principle.
- **Data:** `exercise_logs` holds **one row per exercise log** with a single uniform `sets_completed × reps_per_set` and one `pain_after`. There's no per-set storage, no skipped status, and no symptom field. A `sessions` table exists, and `exercise_logs.session_id` references it, but **the app never writes either one**.
- **Design system:** Signage Sprint in `AppTheme.swift`: ink text, one chrome-yellow "sign" per screen, completion blue for done work. History's hit / short / skip marks (solid blue / blue outline / dashed grey). Reuse `SignButtonStyle`, `signCard`, `CheckDot`, `StepperField` and `PainScale`.

## Experience

### Entry (A·01)

- The yellow Today card gains an ink button: mic icon + **Start workout**, with "Tap the mic and say what you did" underneath.
- If an unfinished session draft exists for today, the card instead reads **Workout in progress · paused N min ago**, shows progress (for example "2 of 5 moves done · Next: Side plank, set 1"), and has **Resume workout** plus a **Review and save what's done** link (E·01).
- Tapping a row still opens the existing one-exercise log. Nothing about that flow changes.

### Workout screen (A·02, A·03)

Shown full screen, with the tab bar hidden. Top to bottom:

1. **Top bar:** an **End** pill (goes to review), the elapsed timer with "N/5 moves", and a pause button.
2. **Routine progress bar:** one segment per move, using History's marks plus a striped "current" segment.
3. **Eyebrow:** "Move 2 of 5 · Set 2 of 3", or "All 3 sets" once complete.
4. **Exercise name** in the display style, then **Target 3 × 10 · Red band** in muted text.
5. **Set ladder:** one slot per prescribed set. Slot states:
   - **Now:** ink border with a NOW tag. The next set to log.
   - **Todo:** hair border, grey target value and "target".
   - **Done:** solid blue, white value, check mark. The meta line shows band or weight, `Pain N`, `+ note`, or `Typed`.
   - **Short:** a blue outline with a SHORT chip, when the value is below target.
   - **Skipped:** dashed grey, "Skipped".
   - **Corrected:** the new value with the old one struck through (`8 ~~10~~`).
   - **Just changed:** a yellow ring around the slots the last action touched.
   - Sets logged beyond the prescription get extra slots.
6. **Receipt** (above the dock): the last action, the short spoken line, and **Undo** and **Edit** buttons. It stays until the next action replaces it.
7. **Dock:** **Type** | **mic bar** | **Moves**.

On session start the app opens on the first move that isn't done, in routine order, and says one line: "Band external rotation. Three sets of ten, red band." A one-time tip points at the mic. The screen stays awake (`isIdleTimerDisabled`) for the whole session.

### Mic bar states

The mic bar is the only yellow element on the workout screen. Its colour and label always say what the app is doing.

| State | Look | Sound / haptic | When |
|---|---|---|---|
| Ready | Yellow, "Tap to talk · or hold it" | — | Default |
| Listening | Ink, "Listening" + live waveform. **No transcript text is shown.** | Rising earcon, light haptic | After a tap, or in a question window |
| Thinking | Ink, spinner, "Thinking · Tap to cancel" | — | Transcribing and interpreting. Past 4 s, show "Still working…" |
| Answer | Ink, "Answer · 6 s", waveform, draining bar | Earcon | One-shot window after the app asks a question |
| Mic off | Grey, "Mic off" | — | A sheet covers the dock and no question is open |
| Try again | Paper, "Try again · or tap Type" | Error earcon and haptic | Transcription failed |
| Paused | Grey, "Paused" | — | Session paused |

**Mic rules:**

- **Push-to-talk.** Tap once and speak; once speech starts, recording waits for **two seconds of quiet** or a second tap. The mic uses the recorded audio level so quieter or unrecognized words still extend the window. Transcription starts after recording ends. Press-and-hold also works.
- **The mic only opens without a tap right after the app asks a question:** which exercise (A·09), which move ("What do I have left?", A·10), or keep going / end after a symptom (A·12). The patient has **six seconds to start answering**. If no answer begins, the question stays on screen.
- **The mic never opens while the app is speaking.** Tapping the mic cuts the speech off immediately. Keep spoken replies under 2 seconds.
- **Sheets that need voice show their own mic or listening row,** because they cover the dock: the Moves sheet, the safety sheet, the review screen and the review edit sheet.
- **The iOS mic indicator** should only be lit while actually listening.

### Interpretation panel (A·05)

While thinking, a panel above the dock shows **only what will be saved**:

- **Chips** for each parsed value: `Set 1`, `10 reps`, `Red band`, `Pain 2`. For multi-set reports, one chip per set.
- **Notes in full text** under the chips, labelled NOTE. A note is anything that isn't a structured value, for example "Felt it more on the left side."
- **No transcript.** Still store the full transcript and the audio with the set, for auditing and evals.
- The set ladder dims behind the panel.

### Committing and the receipt (A·06)

- **Ordinary sets commit immediately.** The slot fills blue, the receipt appears, a success haptic plays, and the app speaks a short readback: "Set one: ten, red band, pain two." If a note was captured, the receipt includes it.
- **Undo** reverts the whole last action. **Edit** opens the manual editor for whatever that action touched.

### Multi-set logging (A·07, A·07b)

- "Did two more, ten each, same band." Both sets are logged as **one action**, so one Undo reverts both. "Same band" or "same weight" carries forward from the **previous set in this session**, never from the prescription.
- **Set count only:** “I did three sets” logs three sets using the prescribed duration or reps and any prescribed resistance. Stated values and per-set exceptions take precedence. Explicit “same band” or “same weight” still refers to a set already logged in this workout.
- **All sets with per-set exceptions (A·07b):** "Three sets of side plank, thirty seconds each. The second was only 25 and the third only 15." The interpreter applies a default to every set, then the exceptions to the named sets. This gives 30 / 25 / 15, with sets 2 and 3 marked short. It's still one action and one receipt ("All 3 sets · 30, 25, 15 sec"). The same pattern covers band, weight, pain, or a note on one set ("the last set was with the green band").

### Auto-advance (A·07)

- After the last prescribed set, show **"Next: <full exercise name> · 10 s"** next to the receipt, with a **Stay** button and a draining bar. When it runs out, move to the next move that isn't done, in routine order.
- After the last move is handled, show **“Workout ends in 10 s”** with the same countdown and **Stay** action. When it runs out, open Review so the patient can confirm and save to History.
- Voice input, editing, scrolling, sheets, and playback pause the countdown. It resumes with the remaining time when those interactions end. **Stay** cancels it. A safety prompt takes over navigation until it is resolved.

### Corrections (A·08)

- **Most recent action:** an utterance starting with "actually", "no", "I meant" (and similar) **amends the last action** instead of adding a set. The slot shows the new value with the old one struck through, and the receipt reads "Set 3 changed ~~10~~ → 8".
- **Named:** "Change set one of band rotations to nine" can target any set of any move, during the workout or from the review.
- If auto-advance already moved on, "actually…" still applies to the last action shown on the receipt, and the receipt names which exercise changed.

### Clarification (A·09)

- When a command could mean more than one thing, ask **one short question with two options**, never an open "what do you mean?". It shows as an ink question card ("Which wall slide?" → **Facing wall** / **Facing forward**), spoken aloud, with six seconds to begin answering and room for natural pauses once speech starts.
- Ask when:
  - the target is ambiguous (two moves match, or "that" is unclear);
  - a value is implausible or doesn't fit (100 reps against a target of 10; a weight on a band move; "ten, well, maybe eight");
  - a change spans several moves;
  - the patient asks to cancel the workout.
- Don't ask otherwise.

### Going out of order (A·10)

- Saying a move's name jumps to it. Names are fuzzy-matched against today's routine, with aliases like "rows" or "planks". If two moves match, ask (A·09).
- "What do I have left?" opens the **Moves sheet**: every move with its status and result. The app also says the list ("Three left: forward wall slide, side plank and rows."), and a 6-second listening row lets the patient say a name. Tapping a row and **Start <move>** does the same. The Moves button in the dock opens the same sheet.
- **Moves that were skipped past stay pending, not skipped.**
- "What am I doing?" and "What's next?" get a short spoken answer, and the screen already shows it.
- "Next" and "previous" move by routine order.

### Skipping (A·11)

- "Skip the forward wall slide today" skips immediately, with Undo. It works on the current move or a named one. The segment turns dashed, and the receipt reads "Skipped <move> · today only".
- "Skip the rest of this one" marks the current move's remaining sets as skipped.
- "Skip the rest of the workout" goes to the review instead of silently skipping everything.

### Pain and symptoms (A·12, E·03)

Example: "That's one. Skip the rest — my shoulder feels pinchy."

1. Log what was done (set 1, 30 s), mark the remaining sets skipped, and record the symptom **verbatim** ("Shoulder feels pinchy").
2. Show the ink **Symptom noted** sheet:
   - the symptom in quotes;
   - what happened ("Side plank stopped after set 1 (30 sec). The other 2 sets are marked skipped.");
   - **From your PT** with that exercise's `pt_note`, if there is one;
   - the copy: "MotionLog can't assess symptoms. If it's sharp, getting worse, or doesn't settle, stop and contact your PT."
   - Buttons: **Continue to <next move>** and **End workout**.
3. Speak: "Noted. I've stopped side plank. Do you want to keep going?" Open the response window. It gives the patient six seconds to begin, then waits for two seconds of quiet. The app recognizes “continue,” “keep going,” and the standard end phrases on-device. Other relevant replies can use the hosted classifier. Unclear replies or a service failure leave the sheet open and auto-advance paused.
4. **Never diagnose. Never change or suggest changes to the prescription.** Use a calm, neutral tone, with no alarm.
5. **Red flags** (chest pain, dizziness, numbness or tingling that spreads, shortness of breath, a fall) show a **Stop exercising** sheet instead: "Stop and rest now. If it's severe, sudden, or comes with chest pain or trouble breathing, call 911." The buttons are **End workout and review** and **I'm okay, keep paused**. The mic stays off.
6. Symptoms carry into the review and into History.

The sheet opens for explicit symptoms or a pain rating of 5/10 or more. A rise below 5/10 leaves the sheet closed. Red flags follow the separate stop-exercising flow.

### Pause and resume (A·13)

- "Pause" or the pause button freezes the timer, turns the mic off, stops auto-advance, and dims the screen. The overlay shows **Paused**, the frozen time, "Up next: <move>, set N of M", a yellow **Resume** button, and an **End workout** link.
- Resuming needs a tap, because there's no wake word.
- A pause longer than 30 minutes asks whether to end the session.

### Manual input (A·14)

- **Type** is always in the dock, and tapping any slot opens the editor for that set.
- When transcription fails, show an error receipt: "Didn't catch that · it's loud here", with **Try again** and **Type it**. Keep the audio.
- The manual sheet reuses `StepperField` (reps or duration, weight with unit), `PainScale` and notes, **pre-filled with the target**. **Log set N** saves it.
- Manual entries are saved **the same way as voice ones**, so Undo, the review and History treat them the same (the slot meta shows "Typed").

### Review (A·15)

Reached by "stop / finish the workout", the **End** pill, or "skip the rest of the workout".

- **Header:** **‹ Keep going**, the elapsed time, and the title "Review it.". A summary line ("4 of 5 moves · 10 sets", "1 skipped · 1 symptom noted") with a speaker button that reads the summary aloud.
- **One row per move:**
  - status mark (hit / short / skip);
  - name and target;
  - **set blocks**: blue for done, a blue outline for short, dashed for skipped;
  - a status chip (Done / 1 short / 1 of 3 / Skipped);
  - a **Note** line and a **Symptom** line when present.
- **Per-set values:** if band or weight was the same for every set, show it once after the blocks ("Red band · pain 2"). If it changed between sets, each block shows its own value under the reps, and the changed value is highlighted (12 at 10 lb, 12 at 10 lb, **12 at 15 lb**).
- **Bottom:** a mic button next to an ink **Save to History** button, and a **Discard workout** link.
- **Nothing is in History yet.**

### Editing from the review (A·16)

- Tapping a move opens an edit sheet: one stepper per set with its diff (`~~30~~ 25 sec`), skipped sets with **Skipped · add**, the symptom text, and pain. At the bottom, a mic button next to **Done**.
- Voice works here too, with the same commands: "Change side plank set one to 25 seconds."
- Editing never touches the prescription.

### Final confirmation (A·17)

- **Save to History** writes the session to the server, clears the draft, and returns to Today:
  - The title becomes "Done for today."
  - The card turns blue: "Workout saved · 27 min", "4 of 5 moves logged", "Shoulder note is in History".
  - Each row shows its result in blue, and a skipped move shows a dashed **Skipped** chip.
  - A toast reads "Saved to History · 10 sets".
- **Discard** always asks first (E·04): "10 logged sets and your shoulder note will be deleted. This can't be undone." The buttons are **Save instead** and **Discard**.

## Voice responses

- **The screen is the source of truth.** Sound and haptics add to it and never replace it.
- **Spoken replies** are short, under 2 seconds, using `AVSpeechSynthesizer`. **On by default, including through the phone speaker.** A setting offers **Sounds only** (earcons, no speech) and **Silent** (screen only).
- **Earcons:** a distinct sound for listening start, success, question and error.
- **Haptics:** light at listening start, success on commit, error on failure.
- **When VoiceOver is running,** send replies through accessibility announcements instead of the app's own speech, so they don't talk over each other.

## Commands the interpreter must handle

Each utterance becomes one **command**. Commands are interpreted with session context: the routine (exercise names, tracking mode, set counts), the current move and set, and the last action. **Prescription targets are withheld from model inference.** During a timed move, an explicit completion such as “That’s one” without a duration counts as one set at the prescribed duration. The client resolves that confirmation locally. If the patient gives a set count without a quantity, the client fills prescribed values for those sets.

| Intent | Examples | Effect |
|---|---|---|
| `log_sets` | "ten reps, red band, pain two"; "did two more, ten each"; "three sets, thirty seconds each, the second only 25" | Adds one or more sets to the current or named move. Supports a default plus per-set overrides, notes, and carrying forward from the previous set. |
| `amend` | "actually, that was eight"; "change set one of band rotations to nine" | Changes existing set values. The last action is the default target. |
| `skip` | "skip this"; "skip the rest of this one"; "skip the forward wall slide" | Skips a whole move or its remaining sets. |
| `navigate` | "next"; "previous"; "let's do side plank"; "go back to rows" | Changes the current move. |
| `query` | "what am I doing?"; "what's next?"; "what do I have left?" | Spoken answer; "left" also opens the Moves sheet. |
| `control` | "start my routine"; "pause"; "resume"; "stop the workout" / "finish"; "cancel the workout" | Session lifecycle. Cancel always asks. Finish goes to the review. |
| `symptom` | "my shoulder feels pinchy"; "pain is seven"; "I'm dizzy" | Symptom flow; red flags escalate. Can come together with `log_sets` / `skip` in one utterance. |
| `undo` | "undo"; "never mind" | Same as the Undo button. |
| `unclear` | anything else | A clarification question, or "Didn't catch that" with Try again / Type it. |

**Interpreter contract.** The version 2 endpoint `interpret-session-command` returns an array of commands or one clarification. A set report carries optional shared `defaults` and per-set exceptions in `sets`. Clarification options each carry a label and resolved commands. A missing `itemID` refers to the current move, or the last action for an implicit correction. See the [API contract](../api-contract.md#workout-command-interpretation).

**Fast path.** A local grammar handles “next,” “previous,” “pause,” “resume,” “undo,” “skip this,” “what’s next,” and simple numbers such as “ten” or “thirty seconds.”

**Hosted fallback.** Unresolved online transcripts, including ones that mention pain or symptoms, can go to OpenAI through the authenticated Supabase function. The request contains the transcript and the context needed to refer to moves and sets. Recognized red flags stay on the immediate local safety path. An unavailable or inconclusive fallback leaves the recording for Review.

**Latency target:** under 2 s from end of speech to commit, for typical utterances.

## Persistence

- **Session draft:** every committed command is appended **immediately** to an on-device, append-only event log for the session. Undo is itself an event. The workout screen, review and resume state are all derived from the log. It must survive an app kill, a crash, and offline use.
- **History:** logs become permanent server rows **only at Save to History**. Until then, nothing appears in History or in Today's row results.
- **Resume:** an unfinished draft from today shows on Today as Resume workout (E·01).
- **Auto-save of a previous day's draft:** when the app opens or the day changes (`AppModel.refreshForCurrentDayIfNeeded`) and an unfinished draft from an earlier day exists, **save it automatically to that day**, without asking:
  - Logs are dated to when the sets were done, not when the save runs, so they appear on the right History day.
  - Moves with sets get `completed` or `partial`. Explicitly skipped moves get `skipped`. Moves never touched get no row.
  - The session is marked `ended_by = 'auto'`, with `completed_at` set to the last event time.
  - Utterances kept for review that were never settled are saved as notes on their move, with their audio.
  - Today shows a one-time toast: "Saved your unfinished workout from Tue, Nov 17 to History."
  - If the save can't reach the server, keep the draft and retry on the next launch or day change. It must never be lost or saved twice.
- **Audio and transcripts:** keep each utterance's audio, transcript and parsed command with the set or action it produced, as today's `audio_recordings` does. Upload follows the existing private `session-audio` bucket flow.

## Failure handling

| Failure | Behaviour |
|---|---|
| No speech, or empty transcript | Error receipt "Didn't catch that"; Try again / Type it; audio kept |
| Meaning unclear, or low confidence | A clarification question, or the editor pre-filled with what was understood |
| Offline | Banner: "Offline · simple commands only. Everything is saved on this phone." The fast-path grammar plus on-device transcription keep working. Anything more complex is kept with its audio as **Kept for review** and settled in the review (E·02). |
| Save to History fails | The draft stays intact. Show the error and a retry. Never clear the draft until the server confirms. |

## Data model changes

The current `exercise_logs` row can't represent this feature: there are per-set values, skipped sets, symptoms, and a session. The `sessions` table and `exercise_logs.session_id` already exist and should be used. What's missing is per-set storage. **The schema below is approved by the owner; implement it as written.**

### Shape

```text
sessions (1) ──< exercise_logs (one per move touched in the session) ──< exercise_sets (one per set)
```

- **One `exercise_logs` row** for each move the session touched: done, partial or skipped.
- **One `exercise_sets` row** for each set, including skipped sets.
- **Moves the session never touched get no row.** They read as not done, exactly as today.

### Migration (approved)

```sql
create type public.log_status as enum ('completed', 'partial', 'skipped');
create type public.entry_source as enum ('voice', 'typed');
create type public.session_end as enum ('user', 'auto');

alter table public.sessions
  add column ended_by public.session_end;            -- 'auto' = saved automatically the next day

alter table public.exercise_logs
  add column status public.log_status not null default 'completed',
  add column symptom_text text;                      -- patient's own words, verbatim; null if none

create table public.exercise_sets (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  exercise_log_id uuid not null references public.exercise_logs(id) on delete cascade,
  set_index smallint not null check (set_index >= 1),   -- 1-based, in the order performed
  skipped boolean not null default false,
  reps integer check (reps > 0),
  duration_seconds integer check (duration_seconds > 0),
  each_side boolean,
  band_resistance text,
  weight_value numeric(8,2) check (weight_value >= 0),
  weight_unit public.weight_unit,
  pain smallint check (pain between 0 and 10),
  note text,                                         -- non-value details, full text
  source public.entry_source not null default 'typed',
  audio_recording_id uuid references public.audio_recordings(id) on delete set null,
  performed_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (exercise_log_id, set_index),
  check (not skipped or (reps is null and duration_seconds is null and weight_value is null)),
  check ((weight_value is null) = (weight_unit is null))
);

create index exercise_sets_log_idx on public.exercise_sets(exercise_log_id, set_index);

create trigger exercise_sets_set_updated_at before update on public.exercise_sets
for each row execute function public.set_updated_at();

alter table public.exercise_sets enable row level security;
create policy "exercise sets are owned" on public.exercise_sets for all
using ((select auth.uid()) = owner_id) with check ((select auth.uid()) = owner_id);
```

### Rules

- **Final values only.** The server stores what the patient ended up with. A correction overwrites the set's value. The edit history (10 → 8, undos) lives only in the on-device event log and isn't uploaded.
- **Several audio clips can point at one set.** One utterance can cover several sets (`audio_recording_id` repeats across them), and several utterances can touch one set. The clip that last changed the set is the one stored.
- **Symptoms:** one `symptom_text` per exercise log. A second symptom on the same move is appended ("Shoulder feels pinchy; also tingling"). If symptoms ever need structure (severity, red-flag flag, time), that's a separate `symptoms` table later.
- **The session:** write `sessions.routine_id`, `started_at` (first event) and `completed_at` (save time, or the last event time for an auto-save), with `ended_by` set to `user` or `auto`. Every log points at it through `session_id`, and its `performed_at` is the time of its first set.

### Summary columns on `exercise_logs`

Current Today and History code reads these columns, so keep them filled whenever the sets are written:

| Column | Value |
|---|---|
| `status` | `skipped` if every set is skipped or the move was skipped whole; `completed` if the prescribed number of sets were done, none skipped; otherwise `partial` |
| `sets_completed` | Number of non-skipped sets; `null` if none (the existing `> 0` check) |
| `reps_per_set`, `duration_seconds` | The value if the same for every done set, else `null` |
| `band_resistance`, `weight_value`, `weight_unit` | The value if the same for every done set, else `null` |
| `pain_after` | Highest set pain |
| `notes` | Set notes joined, prefixed "Set N:" |

### Code that must change

- **Skipped logs:** a log that's skipped with no sets currently renders as "Completed" (`ExerciseLog.summary` falls back to it) and counts as done. With decision 4 (skipped counts as handled), `isDone` can stay true, but every place that shows a result must read `status` and show **Skipped** with the dashed mark. That's Today rows, exercise detail and History.
- **History:** Show skipped moves and symptoms. Check individual sets against the plan when determining whether a move is on target. A complete day increments the monthly summary when the saved logs arrive.

Update `docs/api-contract.md` with the new tables and the save flow.

## Accessibility

- The mic bar is a single large target (84 pt tall) with a state-specific accessibility label and value. Announce state changes.
- Every voice action has a touch equivalent: the Type, Moves, Undo and Edit buttons, and tappable slots.
- Never show state by colour alone. Labels and icons always say the same thing.
- The 6-second question windows must not be the only way to answer. The question card stays, with buttons.
- Use VoiceOver announcements instead of the app's own speech when VoiceOver is running.
- Support Dynamic Type on the workout screen without breaking the set ladder (the ladder may scroll).

## Decisions made during design

| Topic | Decision |
|---|---|
| Direction | A, Set Ladder: patient-led, push-to-talk, commit with Undo |
| Re-arming the mic | Only after the app asks a question, as one 6 s window |
| Live transcript while talking | None; the waveform only |
| Interpretation display | Chips plus full-text notes; no transcript |
| Confirmation | Only for ambiguity, implausible values, multi-move changes, cancel, and safety |
| Auto-advance | 10 s countdown with Stay. Interaction pauses it until the patient finishes. |
| Multi-set reports | One action and one Undo; default plus per-set exceptions supported |
| Notes | Non-value details become a note on the set, shown in full |
| Varying band or weight | Per-set values in the review, with the change highlighted |
| Moves skipped past | Stay pending, not skipped |
| Saving | On-device event log immediately; History only at Save to History |
| Review voice | The review and its edit sheet have their own mic buttons |
| Pause | Mic off, auto-advance off, tap to resume; no "mic is off" text on screen |
| Skipped moves | Count toward "Done for today" once saved; History keeps them dashed |
| Unfinished workout from a previous day | Saved automatically to that day, no prompt |
| Per-set storage | `exercise_sets` table plus `status` / `symptom_text` on `exercise_logs` and `ended_by` on `sessions`, as specified above |
| Spoken replies | On by default, including on the phone speaker; Sounds only and Silent as settings |

## Symptom trigger

A pain rating of 5/10 or more, or explicit symptom words, opens the sheet. The red-flag word list needs clinical review before launch.

## Suggested phasing

1. **Session foundation:** the event log, the workout screen with the set ladder, manual input, Moves sheet, pause, review, edit, save, resume and discard. This is fully usable without voice.
2. **Voice logging:** push-to-talk with silence detection, the interpretation panel, `log_sets` (including multi-set and per-set exceptions), notes, the receipt, Undo, readbacks, earcons and haptics.
3. **Voice control:** `amend`, `skip`, `navigate`, `query`, `control`, clarification questions, the fast-path grammar, offline handling, and auto-advance.
4. **Safety:** the symptom and red-flag flows, symptoms in the review and in History.

## Acceptance criteria

The example session must work end to end in the iOS Simulator, by voice and by touch, matching storyboard frames A·01–A·17, A·07b and E·01–E·04:

1. Start workout from Today → Band external rotation, set 1 of 3.
2. "I did ten reps with the red band. Pain was two. Felt it more on the left side." → set 1 commits; the panel showed four chips plus the note; the receipt offers Undo.
3. "Did two more, ten each, same band." → sets 2–3 commit as one action, and the 10 s countdown starts.
4. Tap the mic, then "Actually, the last one was eight." → set 3 becomes 8 (struck 10), the countdown resumes after the correction, and no new set is added.
5. "Next, the wall slide." → "Which wall slide?" → "Facing wall" → that move becomes current.
6. Logging all three sets at once with per-set exceptions produces the right values and one Undo.
7. "What do I have left?" → the Moves sheet and spoken list → "Side plank" → it jumps there; skipped-past moves stay pending.
8. "Skip the forward wall slide today." → skipped with Undo.
9. "That's one. Skip the rest — my shoulder feels pinchy." → set logged, rest skipped, symptom recorded, safety sheet shown, no prescription change.
10. Pause and resume; manual entry after a failed transcription.
11. "Stop the workout." → the review matches what was done, including per-set values, note and symptom; edit a value by tap and by voice.
12. Save to History → History and Today show the session; the draft is cleared.
13. Force-quit mid-session → relaunch → Resume workout restores the exact state.
14. Leave a session unfinished and change the device date to the next day → relaunch → the session is in History on the previous day, and Today shows the toast and a fresh routine.
15. Airplane mode → simple commands still work; complex ones are kept for review.

## Engineering notes and project rules

- Follow `AGENTS.md`. For every UX change: rebuild, reinstall, drive the flow in the Simulator yourself (taps, swipes, typing), record it with `xcrun simctl io <device> recordVideo`, and review the frames before calling it done. Report any step that couldn't be exercised.
- Changing the extraction or interpretation path changes the audio-to-structure evaluation pipeline. Per `AGENTS.md`, update [`audio-to-structure-eval-pipeline.md`](audio-to-structure-eval-pipeline.md) (Mermaid diagram, implementation details, `Last updated`) in the same change. Add eval scenarios for multi-set reports, per-set exceptions, corrections, notes, and symptom phrases.
- Audio: use an `AVAudioSession` configured for both recording and playback. Never record and speak at the same time.
- Keep secrets in Supabase function secrets, never in iOS build settings (see `README.md`).
