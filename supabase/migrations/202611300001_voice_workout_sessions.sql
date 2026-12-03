create type public.log_status as enum ('completed', 'partial', 'skipped');
create type public.entry_source as enum ('voice', 'typed');
create type public.session_end as enum ('user', 'auto');

alter table public.sessions add column ended_by public.session_end;
alter table public.exercise_logs
  add column status public.log_status not null default 'completed',
  add column symptom_text text;

create table public.exercise_sets (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  exercise_log_id uuid not null references public.exercise_logs(id) on delete cascade,
  set_index smallint not null check (set_index >= 1),
  skipped boolean not null default false,
  reps integer check (reps > 0),
  duration_seconds integer check (duration_seconds > 0),
  each_side boolean,
  band_resistance text,
  weight_value numeric(8,2) check (weight_value >= 0),
  weight_unit public.weight_unit,
  pain smallint check (pain between 0 and 10),
  note text,
  source public.entry_source not null default 'typed',
  audio_recording_id uuid references public.audio_recordings(id) on delete set null,
  performed_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (exercise_log_id, set_index),
  check (not skipped or (reps is null and duration_seconds is null and weight_value is null)),
  check ((weight_value is null) = (weight_unit is null))
);

create index exercise_sets_log_idx on public.exercise_sets(exercise_log_id, set_index);

create trigger exercise_sets_set_updated_at before update on public.exercise_sets
for each row execute function public.set_updated_at();

alter table public.exercise_sets enable row level security;
grant select, insert, update, delete on public.exercise_sets to authenticated;
create policy "exercise sets are owned" on public.exercise_sets for all
using ((select auth.uid()) = owner_id) with check (
  (select auth.uid()) = owner_id
  and exists (
    select 1 from public.exercise_logs log
    where log.id = exercise_log_id and log.owner_id = (select auth.uid())
  )
  and (audio_recording_id is null or exists (
    select 1 from public.audio_recordings recording
    where recording.id = audio_recording_id and recording.owner_id = (select auth.uid())
  ))
);

-- Final rows become visible in one transaction. The client uploads private audio with
-- stable IDs first, then retries this function with the same session UUID if needed.
create function public.save_workout_session(
  workout_id uuid,
  plan_id uuid,
  started timestamptz,
  completed timestamptz,
  ending public.session_end,
  moves jsonb,
  recordings jsonb,
  sets jsonb
) returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  patient uuid := (select auth.uid());
begin
  if patient is null then
    raise exception 'An authenticated user is required' using errcode = '42501';
  end if;

  insert into public.sessions (id, owner_id, routine_id, started_at, completed_at, ended_by)
  values (
    workout_id, patient, (select id from public.routines where id = plan_id and owner_id = patient),
    started, completed, ending
  ) on conflict (id) do nothing;

  if not found then
    if exists (select 1 from public.sessions where id = workout_id and owner_id = patient and ended_by is not null) then
      return;
    end if;
    raise exception 'Workout ID is unavailable' using errcode = '42501';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(moves) as m(exercise_id uuid)
    where not exists (select 1 from public.exercises e where e.id = m.exercise_id and e.owner_id = patient)
  ) then
    raise exception 'A workout move is unavailable' using errcode = '42501';
  end if;

  insert into public.exercise_logs (
    id, owner_id, session_id, exercise_id, routine_item_id, performed_at, status,
    sets_completed, reps_per_set, duration_seconds, band_resistance, weight_value, weight_unit,
    pain_after, notes, symptom_text
  )
  select
    m.id, patient, workout_id, m.exercise_id,
    (select id from public.routine_items ri
     where ri.id = m.routine_item_id and ri.exercise_id = m.exercise_id and ri.owner_id = patient),
    m.performed_at, m.status, m.sets_completed, m.reps_per_set, m.duration_seconds,
    m.band_resistance, m.weight_value, m.weight_unit, m.pain_after, m.notes, m.symptom_text
  from jsonb_to_recordset(moves) as m(
    id uuid, exercise_id uuid, routine_item_id uuid, performed_at timestamptz, status public.log_status,
    sets_completed integer, reps_per_set integer, duration_seconds integer,
    band_resistance text, weight_value numeric, weight_unit public.weight_unit,
    pain_after smallint, notes text, symptom_text text
  );

  insert into public.audio_recordings (
    id, owner_id, session_id, exercise_log_id, storage_path, transcript, structured_data, transcription_status
  )
  select
    r.id, patient, workout_id,
    (select id from public.exercise_logs l where l.id = r.exercise_log_id and l.session_id = workout_id and l.owner_id = patient),
    case when r.uploaded then patient::text || '/' || r.id::text || '.m4a' end, r.transcript, r.structured_data,
    case when r.transcript is null then 'failed'::public.transcription_status else 'complete'::public.transcription_status end
  from jsonb_to_recordset(recordings) as r(
    id uuid, exercise_log_id uuid, uploaded boolean, transcript text, structured_data jsonb
  );

  insert into public.exercise_sets (
    id, owner_id, exercise_log_id, set_index, skipped, reps, duration_seconds, each_side,
    band_resistance, weight_value, weight_unit, pain, note, source, audio_recording_id, performed_at
  )
  select
    s.id, patient,
    (select id from public.exercise_logs l where l.id = s.exercise_log_id and l.session_id = workout_id and l.owner_id = patient),
    s.set_index, s.skipped, s.reps, s.duration_seconds, s.each_side, s.band_resistance, s.weight_value,
    s.weight_unit, s.pain, s.note, s.source,
    (select id from public.audio_recordings r where r.id = s.audio_recording_id and r.session_id = workout_id and r.owner_id = patient),
    s.performed_at
  from jsonb_to_recordset(sets) as s(
    id uuid, exercise_log_id uuid, set_index smallint, skipped boolean, reps integer, duration_seconds integer,
    each_side boolean, band_resistance text, weight_value numeric, weight_unit public.weight_unit,
    pain smallint, note text, source public.entry_source, audio_recording_id uuid, performed_at timestamptz
  );
end;
$$;

revoke execute on function public.save_workout_session(uuid, uuid, timestamptz, timestamptz, public.session_end, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.save_workout_session(uuid, uuid, timestamptz, timestamptz, public.session_end, jsonb, jsonb, jsonb) to authenticated;
