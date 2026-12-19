-- ============================================================================
-- PATCH - Security review #10 (2026-12). Run once in the Supabase SQL Editor.
-- Already folded into schema.sql for a from-scratch build. Safe to re-run.
-- Proven against a real PostgreSQL instance loaded with this project's schema.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.force_server_columns()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-7, 8 and 9 first, then run this file again.';
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- 1. One signed-in user could make the database create millions of rows.
--    A project's "existing floors" number had no upper limit, and finishing the
--    project's setup creates 5 stages and about 8 checks for EVERY floor. A
--    project saved with 400 floors made 2,012 stages and 3,215 checks in one
--    click (proved); a bigger number, 20 projects a day, would fill the database
--    and make Trust Reports and the stage pages time out. Floors are now limited.
-- ----------------------------------------------------------------------------
alter table public.projects drop constraint if exists projects_requested_floor_count_range;
alter table public.projects
  add constraint projects_requested_floor_count_range check (requested_floor_count between 0 and 60) not valid;

alter table public.checklist_stages drop constraint if exists checklist_stages_floor_number_range;
alter table public.checklist_stages
  add constraint checklist_stages_floor_number_range check (floor_number is null or floor_number between 0 and 100) not valid;

-- Any project that was already saved with an absurd number AND has not been set up yet
-- is brought down to the limit, so it can never be used to flood the database later.
update public.projects p
   set requested_floor_count = 60
 where p.requested_floor_count > 60
   and not exists (select 1 from public.checklist_stages s where s.project_id = p.id);

-- ----------------------------------------------------------------------------
-- 2. The AI photo check could be started many times at once for the same photo,
--    and every run is a paid AI call. The server now has to "claim" a photo first;
--    only one claim can win. (A claim that never finished expires after 2 minutes.)
-- ----------------------------------------------------------------------------
create or replace function public.claim_ai_precheck_server(target_evidence_id uuid)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare won boolean := false;
begin
  update public.checkpoint_evidence
     set ai_precheck_note = 'checking:' || extract(epoch from now())::bigint::text
   where id = target_evidence_id
     and ai_precheck_status = 'pending'
     and (
       ai_precheck_note is null
       or (ai_precheck_note like 'checking:%'
           and extract(epoch from now()) - coalesce(nullif(substr(ai_precheck_note, 10), '')::numeric, 0) > 120)
     );
  won := found;
  return won;
end $$;
revoke all on function public.claim_ai_precheck_server(uuid) from public, anon, authenticated;
grant execute on function public.claim_ai_precheck_server(uuid) to service_role;

-- ----------------------------------------------------------------------------
-- 3. File uploads had no daily limit. The app limits database rows, but anyone signed
--    in can also send files straight to Storage, bypassing the app, and fill it
--    (each file up to 15 MB). A signed-in user can now upload at most 400 files in
--    any 24 hours, across all buckets. This is an extra "restrictive" rule, so none
--    of the existing upload rules change.
-- ----------------------------------------------------------------------------
do $$
begin
  create or replace function public.my_uploads_last_day()
  returns int language sql stable security definer set search_path = pg_temp as $f$
    select count(*)::int from storage.objects
     where owner_id = auth.uid()::text and created_at > now() - interval '1 day';
  $f$;
  revoke all on function public.my_uploads_last_day() from public, anon;
  grant execute on function public.my_uploads_last_day() to authenticated, service_role;

  drop policy if exists "daily upload cap per user" on storage.objects;
  create policy "daily upload cap per user"
    on storage.objects as restrictive for insert to authenticated
    with check (public.my_uploads_last_day() < 400);
exception when others then
  raise notice 'Could not add the daily upload limit from SQL (%). Everything else in this patch was applied.', sqlerrm;
end $$;
