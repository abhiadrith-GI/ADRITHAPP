-- ============================================================================
-- ADRITH platform — foundation schema
-- Tool #1: Civil/RCC construction quality-control checklist
--
-- Design principles this schema enforces (from project requirements):
--   1. Every action is tied to the logged-in account (auth.uid()), never a
--      client-supplied user id.
--   2. Evidence and sign-offs are INSERT-ONLY — no UPDATE or DELETE policy
--      exists for them, so a timestamp or confirmation can never be edited
--      or backdated after the fact.
--   3. Users can never grant themselves a role or verified-license status —
--      those columns are excluded from the self-update policy.
--   4. Access is scoped to project membership, not "any logged-in user can
--      see any project's data" — EXCEPT for the platform admin (see below).
--   5. Exactly one flag, is_platform_admin, exists outside that scoping —
--      for the app owner only. It can never be set through the app, by
--      anyone, including an existing admin. See make-me-admin.sql.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. PROFILES
-- One row per auth.users row. Holds app-specific fields Supabase Auth
-- doesn't store natively (role, license info).
-- ----------------------------------------------------------------------------
create type user_role as enum ('owner', 'contractor', 'engineer', 'architect', 'student', 'shop_owner');

create table profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text not null,
  role user_role not null,
  license_number text,
  license_verified boolean not null default false,
  is_platform_admin boolean not null default false,
  created_at timestamptz not null default now()
);

alter table profiles enable row level security;

-- Anyone logged in can read a profile (needed to show names/roles on a
-- shared project). Nothing sensitive (no license number) is exposed here
-- beyond what teammates already need to see.
create policy "profiles are readable by any authenticated user"
  on profiles for select
  to authenticated
  using (true);

-- Users may update their OWN row, but role and license_verified are
-- deliberately left out of what this policy allows changing in practice —
-- enforced below via a trigger, since RLS alone can't restrict columns.
create policy "users can update their own profile"
  on profiles for update
  to authenticated
  using (id = auth.uid())
  with check (id = auth.uid());

-- Prevents a user from setting their own role/license_verified via a
-- crafted update request. role/license_verified CAN be changed by a
-- platform admin (e.g. verifying someone else's license) or a service-role
-- process. is_platform_admin itself is locked completely — it cannot be
-- changed through the app by anyone, admin included. See make-me-admin.sql.
create or replace function lock_privileged_profile_fields()
returns trigger as $$
declare
  requester_is_admin boolean;
  has_jwt_context boolean;
begin
  -- Direct database access (the Supabase SQL Editor, or any other direct
  -- connection) never carries a JWT at all - no request.jwt.claims, no
  -- auth.uid(). That's deliberately the one path allowed to grant these
  -- fields, since it's exactly how the very first admin has to be
  -- bootstrapped - nothing in the app itself can grant admin status, by
  -- design (see make-me-admin.sql). A request arriving WITH a JWT is a
  -- real, authenticated app user; for that path, only an existing admin
  -- can change these fields, never a regular user granting themselves
  -- anything.
  --
  -- coalesce()'d on both checks below so a missing/null value is treated
  -- as "not admin" / "no JWT" (fail closed) rather than silently passing
  -- through via SQL's three-valued NULL logic (fail open). An earlier
  -- version of this function coalesced the service-role check but not
  -- this one - which is exactly why, when run from the SQL Editor,
  -- license_verified and role were slipping through unprotected while
  -- is_platform_admin stayed correctly blocked: requester_is_admin came
  -- back NULL (auth.uid() matches no row outside a real session), and
  -- "if not NULL" silently skips the whole block instead of enforcing it.
  has_jwt_context := coalesce(auth.jwt(), '{}'::jsonb) != '{}'::jsonb;

  select coalesce(is_platform_admin, false) into requester_is_admin
  from profiles where id = auth.uid();
  requester_is_admin := coalesce(requester_is_admin, false);

  if has_jwt_context and not requester_is_admin then
    new.role := old.role;
    new.is_platform_admin := old.is_platform_admin;
    new.license_verified := old.license_verified;
  end if;

  return new;
end;
$$ language plpgsql security definer;

create trigger lock_privileged_profile_fields_trigger
  before update on profiles
  for each row execute function lock_privileged_profile_fields();

-- Helper used across every table below: is the logged-in user the platform
-- admin? Named distinctly from the is_platform_admin COLUMN to avoid any
-- ambiguity between the column and this function in policy definitions.
create or replace function current_user_is_admin()
returns boolean as $$
  select coalesce(
    (select is_platform_admin from profiles where id = auth.uid()),
    false
  );
$$ language sql security definer stable;

-- Lets the admin edit any profile (e.g. to verify a license or correct a
-- misselected role) — the trigger above still blocks is_platform_admin
-- from changing through this path, admin session or not.
create policy "admin can update any profile"
  on profiles for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

-- Auto-create a profile row whenever someone signs up via Supabase Auth.
--
-- BUG FIX: previously cast to plain `user_role`, unqualified. That type has
-- always lived in `public` and always existed - the problem was never that
-- it was missing, only that this function's search_path (set by whichever
-- internal connection invokes it) didn't necessarily include `public`,
-- so Postgres couldn't find it: "type user_role does not exist". This is
-- exactly why every real signup attempt failed with a 500. Explicitly
-- qualifying the type, and pinning the function's own search_path so this
-- can't recur for the same reason again, fixes it for good rather than by
-- coincidence of whatever connection happens to invoke it.
create or replace function handle_new_user()
returns trigger as $$
declare
  requested_role public.user_role;
  dob date;
begin
  requested_role := coalesce((new.raw_user_meta_data ->> 'role')::public.user_role, 'contractor');

  -- Student accounts require confirming 18+ - enforced here, not just as
  -- a UI hint, since under-18 data processing has real, specific legal
  -- requirements (verifiable parental consent) this app isn't built to
  -- handle. A malformed or missing date of birth is treated the same as
  -- failing the check, not as passing it by default. Compares actual
  -- calendar dates rather than intervals deliberately - Postgres compares
  -- intervals using an approximate 360-day year, which doesn't reliably
  -- match real calendar math right at the 18-year boundary.
  if requested_role = 'student' then
    dob := (new.raw_user_meta_data ->> 'date_of_birth')::date;
    if dob is null or dob > (current_date - interval '18 years')::date then
      raise exception 'Student accounts require confirming you are 18 or older.';
    end if;
  end if;

  insert into public.profiles (id, full_name, role)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'full_name', ''),
    requested_role
  );
  return new;
end;
$$ language plpgsql security definer set search_path = public;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function handle_new_user();

-- ----------------------------------------------------------------------------
-- 2. PROJECTS
-- ----------------------------------------------------------------------------
create table projects (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  location text,
  created_by uuid not null references profiles (id),
  created_at timestamptz not null default now()
);

alter table projects enable row level security;

create table project_members (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  user_id uuid not null references profiles (id),
  role_on_project user_role not null,
  added_at timestamptz not null default now(),
  unique (project_id, user_id)
);

alter table project_members enable row level security;

-- Helper used by several policies below: is auth.uid() a member of this project?
create or replace function is_project_member(target_project_id uuid)
returns boolean as $$
  select exists (
    select 1 from project_members
    where project_id = target_project_id and user_id = auth.uid()
  );
$$ language sql security definer stable;

create policy "members can view their projects"
  on projects for select
  to authenticated
  using (is_project_member(id) or created_by = auth.uid() or current_user_is_admin());

create policy "authenticated users can create a project"
  on projects for insert
  to authenticated
  with check (created_by = auth.uid());

create policy "members can view the member list of their projects"
  on project_members for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "only the project creator can add members"
  on project_members for insert
  to authenticated
  with check (
    exists (select 1 from projects where id = project_id and created_by = auth.uid())
  );

-- Cap: 4 members per project, including the creator - so at most 3 more
-- can be added beyond whoever created it. This is a per-project limit
-- only - the same person can be a member of any number of different
-- projects with no cap across them, they just have to be added to each
-- one separately (membership is real, per-project data, not something
-- that carries over automatically). Advisory-locked per project_id, same
-- pattern already proven for the Ask Vastu
-- message limit - so two near-simultaneous adds on a project sitting at
-- 3 members can't both slip through and land it at 5.
create or replace function enforce_project_member_limit()
returns trigger as $$
declare
  current_count int;
begin
  perform pg_advisory_xact_lock(hashtext(new.project_id::text || ':members'));

  select count(*) into current_count
  from project_members
  where project_id = new.project_id;

  if current_count >= 4 then
    raise exception 'This project already has the maximum of 4 members (including the creator)';
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_project_member_limit_trigger on project_members;
create trigger enforce_project_member_limit_trigger
  before insert on project_members
  for each row execute function enforce_project_member_limit();

-- ----------------------------------------------------------------------------
-- 3. CHECKLIST STAGES  (Foundation -> Steel -> RCC Casting -> Brickwork ->
--    Plastering -> Finishing — stage-gated, matches the construction sequence)
-- ----------------------------------------------------------------------------
-- not_tracked: stages before wherever a project chose to start tracking
-- from (see requested_start_stage_key below) — distinct from 'locked',
-- which means "will unlock later," since a not_tracked stage never will.
create type stage_status as enum ('locked', 'in_progress', 'submitted', 'approved', 'rejected', 'not_tracked');

create table checklist_stages (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  stage_key text not null,
  display_name text not null,
  order_index int not null,
  status stage_status not null default 'locked',
  unlocked_at timestamptz,
  -- Null = Foundation (happens once, whole building). 0 = Ground Floor,
  -- 1 = 1st Floor, 2 = 2nd Floor, and so on — each added on demand via
  -- add_next_floor as construction actually reaches that point, not all
  -- pre-created upfront.
  floor_number int,
  unique (project_id, stage_key)
);

alter table checklist_stages enable row level security;

create policy "members can view stages of their projects"
  on checklist_stages for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

-- ----------------------------------------------------------------------------
-- 4. CHECKPOINTS  (individual quality checks within a stage, e.g. IS 456
--    cover requirements, TMT bar grade verification, curing period, etc.)
-- ----------------------------------------------------------------------------
create type checkpoint_status as enum ('pending', 'pass', 'fail', 'flagged');

create table checkpoints (
  id uuid primary key default gen_random_uuid(),
  stage_id uuid not null references checklist_stages (id) on delete cascade,
  description text not null,
  standard_reference text,
  status checkpoint_status not null default 'pending',
  order_index int not null
);

alter table checkpoints enable row level security;

create policy "members can view checkpoints of their projects"
  on checkpoints for select
  to authenticated
  using (
    is_project_member((select project_id from checklist_stages where id = stage_id))
    or current_user_is_admin()
  );

-- Checkpoint status updates (Pass/Fail/Flag) are restricted to this
-- project's nominated designer only — see the actual policy for this much
-- further down, right after current_user_is_project_designer is defined
-- (that function doesn't exist yet at this point in the file). Photo
-- evidence (checkpoint_evidence, above) is a completely separate table
-- and stays open to every project member, untouched.

-- ----------------------------------------------------------------------------
-- 5. CHECKPOINT EVIDENCE  (photos — insert-only, never editable)
-- ----------------------------------------------------------------------------
create table checkpoint_evidence (
  id uuid primary key default gen_random_uuid(),
  checkpoint_id uuid not null references checkpoints (id) on delete cascade,
  storage_path text not null,
  uploaded_by uuid not null references profiles (id),
  uploaded_at timestamptz not null default now(),
  device_metadata jsonb,
  -- Set asynchronously, after upload, via record_ai_precheck below - never
  -- part of the initial insert. 'pending' until the AI call actually
  -- returns (or fails); the photo itself is already permanent by then
  -- regardless of what happens with this.
  ai_precheck_status text not null default 'pending' check (ai_precheck_status in ('pending', 'done', 'failed')),
  ai_precheck_note text
);

alter table checkpoint_evidence enable row level security;

create policy "members can view evidence in their projects"
  on checkpoint_evidence for select
  to authenticated
  using (
    is_project_member((
      select cs.project_id from checkpoints cp
      join checklist_stages cs on cs.id = cp.stage_id
      where cp.id = checkpoint_id
    ))
    or current_user_is_admin()
  );

create policy "project members can upload evidence as themselves"
  on checkpoint_evidence for insert
  to authenticated
  with check (
    uploaded_by = auth.uid()
    and is_project_member((
      select cs.project_id from checkpoints cp
      join checklist_stages cs on cs.id = cp.stage_id
      where cp.id = checkpoint_id
    ))
  );
-- Deliberately no general UPDATE or DELETE policy on this table — the
-- fields that make evidence trustworthy (storage_path, uploaded_by,
-- uploaded_at) can never be changed by anyone, at any time, through any
-- path. record_ai_precheck below is the one narrow exception: it can
-- only ever touch the two ai_precheck_* columns, hardcoded in the
-- function body itself, not something a caller can redirect.

-- At most 2 photos per checkpoint - enforced here, not just hidden in the
-- UI once a checkpoint already has two.
create or replace function enforce_evidence_limit()
returns trigger as $$
declare
  existing_count int;
begin
  -- Advisory lock scoped to this one checkpoint, held until the
  -- transaction ends. Closes a real race: without this, two uploads
  -- landing within the same instant could each see "only 1 photo exists"
  -- before either commits, letting 3 through instead of the intended 2.
  -- Different checkpoints use different lock keys, so this only
  -- serializes uploads competing for the *same* checkpoint, nothing else.
  perform pg_advisory_xact_lock(hashtext(new.checkpoint_id::text));

  select count(*) into existing_count
  from checkpoint_evidence where checkpoint_id = new.checkpoint_id;

  if existing_count >= 2 then
    raise exception 'This checkpoint already has 2 photos, the limit per checkpoint.';
  end if;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_evidence_limit_trigger on checkpoint_evidence;

create trigger enforce_evidence_limit_trigger
  before insert on checkpoint_evidence
  for each row execute function enforce_evidence_limit();

-- Called by the server after an AI precheck actually completes (or fails)
-- for a specific photo. Only ever writes ai_precheck_status/ai_precheck_note
-- - every other column is untouchable through this path, by construction,
-- not by convention. This is advisory only: it informs the engineer's
-- judgment, it never blocks or overrides Pass/Fail/Flag, which stays
-- entirely the designer's call either way.
create or replace function record_ai_precheck(
  target_evidence_id uuid,
  new_status text,
  note text
)
returns void as $$
declare
  target_project_id uuid;
begin
  select cs.project_id into target_project_id
  from checkpoint_evidence ce
  join checkpoints cp on cp.id = ce.checkpoint_id
  join checklist_stages cs on cs.id = cp.stage_id
  where ce.id = target_evidence_id;

  if not (is_project_member(target_project_id) or current_user_is_admin()) then
    raise exception 'Not a member of this project.';
  end if;

  update checkpoint_evidence
  set ai_precheck_status = new_status, ai_precheck_note = note
  where id = target_evidence_id;
end;
$$ language plpgsql security definer;

grant execute on function record_ai_precheck(uuid, text, text) to authenticated;

-- ----------------------------------------------------------------------------
-- 6. SIGN-OFFS  (explicit confirmation, insert-only, never editable)
-- ----------------------------------------------------------------------------
create table sign_offs (
  id uuid primary key default gen_random_uuid(),
  stage_id uuid not null references checklist_stages (id),
  user_id uuid not null references profiles (id),
  role_at_signing user_role not null,
  confirmation_text text not null,
  signed_at timestamptz not null default now()
);

alter table sign_offs enable row level security;

create policy "members can view sign-offs in their projects"
  on sign_offs for select
  to authenticated
  using (
    is_project_member((select project_id from checklist_stages where id = stage_id))
    or current_user_is_admin()
  );

create policy "project members can sign off as themselves"
  on sign_offs for insert
  to authenticated
  with check (
    user_id = auth.uid()
    and is_project_member((select project_id from checklist_stages where id = stage_id))
  );
-- Same as evidence: no UPDATE or DELETE policy. A sign-off is a signature,
-- not a checkbox you can silently uncheck later.

-- ============================================================================
-- ADDITIONS — subscription exemption, per-project designer, and the
-- automation that actually makes the six-stage workflow function: stages +
-- real checkpoints auto-created on project creation, next stage auto-unlocked
-- on sign-off. None of this existed yet; the tables above had no logic
-- connecting them into an actual working sequence.
-- ============================================================================

-- Adrith Designs' own projects are free for everyone on them; every other
-- project pays. Only the platform admin can set this (enforced below).
alter table projects add column fee_exempt boolean not null default false;

-- Whichever of engineer/architect is the actual design lead on a project —
-- chosen explicitly at project setup, never inferred from role/title alone.
-- This person is the project group's admin and the one whose sign-off
-- authority the checklist relies on.
alter table project_members add column is_project_designer boolean not null default false;

-- Being nominated as a project's designer now requires two things together:
-- the right role (engineer/architect) AND license_verified = true on that
-- person's own account. Enforced here, not just in the app's screens —
-- since any project's creator can add anyone as anything, nothing stops a
-- client from sending is_project_designer=true for someone who shouldn't
-- have it, unless the database itself checks. Silently corrects back to
-- false rather than raising an error, same pattern as
-- lock_privileged_profile_fields below. Granting license_verified itself
-- is still an admin-only action either way (see that trigger) — this just
-- makes sure the designer flag can never be true without it.
create or replace function enforce_designer_eligibility()
returns trigger as $$
declare
  target_verified boolean;
begin
  if new.is_project_designer then
    select license_verified into target_verified from profiles where id = new.user_id;

    if not (new.role_on_project in ('engineer', 'architect') and coalesce(target_verified, false)) then
      new.is_project_designer := false;
    end if;
  end if;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_designer_eligibility_trigger on project_members;

create trigger enforce_designer_eligibility_trigger
  before insert or update on project_members
  for each row execute function enforce_designer_eligibility();

-- Lets a project's creator look up an already-registered user by email, to
-- add them as a member (Contractor and Owner accounts must already exist
-- before they can be added — no invite-by-email-to-a-stranger flow).
-- Exposes only what's needed for that (name, role, verification status) —
-- nothing else from auth.users is ever surfaced this way.
create or replace function find_user_by_email(lookup_email text)
returns table (id uuid, full_name text, role user_role, license_verified boolean)
as $$
  select p.id, p.full_name, p.role, p.license_verified
  from profiles p
  join auth.users u on u.id = p.id
  where lower(u.email) = lower(lookup_email)
  limit 1;
$$ language sql security definer stable;

grant execute on function find_user_by_email(text) to authenticated;

-- Lets a project start tracking from any of the six stages, not only
-- Foundation — for a firm joining mid-construction (e.g. the slab is
-- already poured). Null/'foundation' is the ordinary default start, no
-- request involved. Requesting any other stage needs confirmation from
-- this project's nominated designer or a platform admin before the
-- checklist_stages rows actually get created — see finalize_project_setup
-- and approve_project_start_stage further below.
alter table projects add column requested_start_stage_key text;
alter table projects add column start_stage_pending boolean not null default false;
-- How many floors already exist above Ground when a project starts
-- mid-construction (0 = just Ground Floor, the ordinary default for a
-- brand-new build). Only read once, at initial seeding — further floors
-- beyond this are added later via add_next_floor as construction reaches
-- them, not by changing this number after the fact.
alter table projects add column requested_floor_count int not null default 0;

-- Only the platform admin may toggle fee_exempt — same enforcement pattern
-- as the existing lock_privileged_profile_fields trigger on profiles.
create or replace function lock_fee_exempt_field()
returns trigger as $$
begin
  if not current_user_is_admin() then
    new.fee_exempt := old.fee_exempt;
  end if;
  return new;
end;
$$ language plpgsql security definer;

create trigger lock_fee_exempt_field_trigger
  before update on projects
  for each row execute function lock_fee_exempt_field();

create policy "admin can update any project"
  on projects for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

-- ----------------------------------------------------------------------------
-- Stage + checkpoint templates. Two parts now, not one fixed list:
--   1. Foundation — happens once, whole building, seeded at project creation.
--   2. A per-floor template — the same five stages repeat for every floor
--      (Ground, 1st, 2nd, ...), each floor's stages only created once
--      construction actually reaches that floor (see add_next_floor below),
--      except however many floors already exist when a project starts
--      mid-construction (see initial_floor_count in the seeding function).
--
-- Checkpoints are written in plain language first (what the contractor
-- actually reads), with the IS-code reference as secondary/supporting
-- detail for the reviewing engineer — never the other way round. Every
-- checkpoint tests an outcome (is it correct?), never a method (how was it
-- done?) — a manually-marked layout passes exactly the same as an
-- instrument-marked one, provided the result is right.
--
-- This structure — and every checkpoint in it — came directly from the
-- architect using this platform, stage by stage, confirmed back to them
-- and corrected where they said so, not written from general research.
-- ----------------------------------------------------------------------------
create or replace function create_default_stages_and_checkpoints(
  target_project_id uuid,
  start_stage_key text default 'layout',
  initial_floor_count int default 0
)
returns void as $$
declare
  foundation_defs jsonb := '[
    {"key":"layout","name":"Site Layout","checkpoints":[
      {"d":"Confirm the building layout and column centre-lines match the approved drawing","r":"Per structural drawing"}
    ]},
    {"key":"excavation_soil","name":"Excavation & Soil Test","checkpoints":[
      {"d":"Confirm excavation depth matches the drawing, and the soil at the base looks firm and undisturbed, with no loose fill or standing water","r":"IS 1904"}
    ]},
    {"key":"pcc","name":"PCC","checkpoints":[
      {"d":"Confirm the plain cement concrete (PCC) base layer is laid evenly before footing steel starts","r":"IS 456:2000"}
    ]},
    {"key":"footing_steel","name":"Footing Steel","checkpoints":[
      {"d":"Confirm footing reinforcement — bar diameter, spacing, and cover — matches the drawing","r":"IS 456:2000, Table 16"}
    ]},
    {"key":"footing_concrete","name":"Footing Concreting","checkpoints":[
      {"d":"Confirm the concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]},
    {"key":"plinth_beam_steel","name":"Plinth Beam Steel","checkpoints":[
      {"d":"Confirm plinth beam reinforcement — bar diameter, spacing, and lap length — matches the drawing","r":"IS 456:2000"}
    ]},
    {"key":"plinth_beam_concrete","name":"Plinth Beam Concreting","checkpoints":[
      {"d":"Confirm the plinth beam concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]}
  ]'::jsonb;
  floor_defs jsonb := '[
    {"key":"column","name":"Column","checkpoints":[
      {"d":"Confirm column reinforcement — bar diameter, spacing, and ties — matches the drawing","r":"IS 456:2000"},
      {"d":"Confirm the concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]},
    {"key":"brickwork","name":"Brickwork","checkpoints":[
      {"d":"Confirm brick/block type, mortar joint thickness, and wall plumb (verticality) are all consistent with the specification","r":"IS 2212"}
    ]},
    {"key":"lintel","name":"Lintel","checkpoints":[
      {"d":"Confirm lintel reinforcement and bearing length over the opening match the drawing before concreting","r":"IS 456:2000"}
    ]},
    {"key":"slab_beam","name":"Slab & Beam","checkpoints":[
      {"d":"Confirm slab and beam reinforcement, spacing, and cover match the drawing","r":"IS 456:2000"},
      {"d":"Confirm the concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]},
    {"key":"plastering","name":"Plastering","checkpoints":[
      {"d":"Confirm the wall surface was properly cleaned and wetted, and the first coat thickness looks consistent","r":"IS 1661"},
      {"d":"Confirm the final coat is complete, with no visible cracking after initial curing","r":"IS 2402"}
    ]}
  ]'::jsonb;
  stage jsonb;
  cp jsonb;
  new_stage_id uuid;
  idx int := 0;
  floor_num int;
  floor_label text;
  reached_start boolean := false;
  computed_status stage_status;
begin
  -- Foundation first — floor_number is null, happens once.
  for stage in select * from jsonb_array_elements(foundation_defs)
  loop
    if stage->>'key' = start_stage_key then
      computed_status := 'in_progress';
      reached_start := true;
    elsif reached_start then
      computed_status := 'locked';
    else
      computed_status := 'not_tracked';
    end if;

    insert into checklist_stages (project_id, stage_key, display_name, order_index, status, unlocked_at, floor_number)
    values (
      target_project_id, stage->>'key', stage->>'name', idx, computed_status,
      case when computed_status = 'in_progress' then now() else null end, null
    )
    returning id into new_stage_id;

    for cp in select * from jsonb_array_elements(stage->'checkpoints')
    loop
      insert into checkpoints (stage_id, description, standard_reference, order_index)
      values (new_stage_id, cp->>'d', cp->>'r', 0);
    end loop;

    idx := idx + 1;
  end loop;

  -- Then each floor already known to exist (0 = Ground, 1 = 1st, ...) — for
  -- an ordinary new project this is just Ground Floor (initial_floor_count
  -- defaults to 0). Joining a project already several floors in seeds all
  -- of them at once here; anything further comes later via add_next_floor.
  for floor_num in 0..initial_floor_count loop
    floor_label := case floor_num
      when 0 then 'Ground Floor'
      when 1 then '1st Floor'
      when 2 then '2nd Floor'
      when 3 then '3rd Floor'
      else floor_num || 'th Floor'
    end;

    for stage in select * from jsonb_array_elements(floor_defs)
    loop
      if 'f' || floor_num || '_' || (stage->>'key') = start_stage_key then
        computed_status := 'in_progress';
        reached_start := true;
      elsif reached_start then
        computed_status := 'locked';
      else
        computed_status := 'not_tracked';
      end if;

      insert into checklist_stages (project_id, stage_key, display_name, order_index, status, unlocked_at, floor_number)
      values (
        target_project_id,
        'f' || floor_num || '_' || (stage->>'key'),
        floor_label || ' — ' || (stage->>'name'),
        idx, computed_status,
        case when computed_status = 'in_progress' then now() else null end,
        floor_num
      )
      returning id into new_stage_id;

      for cp in select * from jsonb_array_elements(stage->'checkpoints')
      loop
        insert into checkpoints (stage_id, description, standard_reference, order_index)
        values (new_stage_id, cp->>'d', cp->>'r', 0);
      end loop;

      idx := idx + 1;
    end loop;
  end loop;

  if not reached_start then
    raise exception 'Invalid start_stage_key: % is not one of the seeded stages', start_stage_key;
  end if;
end;
$$ language plpgsql security definer;

-- Adds the next floor's five stages (Column, Brickwork, Lintel, Slab & Beam,
-- Plastering) once construction actually reaches that point. Only this
-- project's nominated designer or a platform admin can call it, and only
-- once the current topmost floor's Slab & Beam has actually been signed
-- off — matches real sequence: the next floor's columns don't start until
-- the floor below is cast and cured.
create or replace function add_next_floor(target_project_id uuid)
returns void as $$
declare
  current_max_floor int;
  next_floor int;
  floor_label text;
  slab_beam_status stage_status;
  stage jsonb;
  cp jsonb;
  new_stage_id uuid;
  next_order int;
  floor_defs jsonb := '[
    {"key":"column","name":"Column","checkpoints":[
      {"d":"Confirm column reinforcement — bar diameter, spacing, and ties — matches the drawing","r":"IS 456:2000"},
      {"d":"Confirm the concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]},
    {"key":"brickwork","name":"Brickwork","checkpoints":[
      {"d":"Confirm brick/block type, mortar joint thickness, and wall plumb (verticality) are all consistent with the specification","r":"IS 2212"}
    ]},
    {"key":"lintel","name":"Lintel","checkpoints":[
      {"d":"Confirm lintel reinforcement and bearing length over the opening match the drawing before concreting","r":"IS 456:2000"}
    ]},
    {"key":"slab_beam","name":"Slab & Beam","checkpoints":[
      {"d":"Confirm slab and beam reinforcement, spacing, and cover match the drawing","r":"IS 456:2000"},
      {"d":"Confirm the concrete grade matches the drawing, a cube sample was taken, and curing has started","r":"IS 456:2000"}
    ]},
    {"key":"plastering","name":"Plastering","checkpoints":[
      {"d":"Confirm the wall surface was properly cleaned and wetted, and the first coat thickness looks consistent","r":"IS 1661"},
      {"d":"Confirm the final coat is complete, with no visible cracking after initial curing","r":"IS 2402"}
    ]}
  ]'::jsonb;
begin
  if not (current_user_is_project_designer(target_project_id) or current_user_is_admin()) then
    raise exception 'Only this project''s nominated designer or a platform admin can add the next floor.';
  end if;

  select max(floor_number) into current_max_floor
  from checklist_stages where project_id = target_project_id and floor_number is not null;

  if current_max_floor is null then
    raise exception 'This project has no floors seeded yet.';
  end if;

  select status into slab_beam_status
  from checklist_stages
  where project_id = target_project_id and floor_number = current_max_floor and stage_key like '%_slab_beam';

  if slab_beam_status is distinct from 'approved' then
    raise exception 'The current top floor''s Slab & Beam must be signed off before adding the next floor.';
  end if;

  next_floor := current_max_floor + 1;
  floor_label := case next_floor
    when 1 then '1st Floor' when 2 then '2nd Floor' when 3 then '3rd Floor'
    else next_floor || 'th Floor'
  end;

  select coalesce(max(order_index), -1) + 1 into next_order
  from checklist_stages where project_id = target_project_id;

  for stage in select * from jsonb_array_elements(floor_defs)
  loop
    insert into checklist_stages (project_id, stage_key, display_name, order_index, status, unlocked_at, floor_number)
    values (
      target_project_id,
      'f' || next_floor || '_' || (stage->>'key'),
      floor_label || ' — ' || (stage->>'name'),
      next_order,
      'locked',
      null,
      next_floor
    )
    returning id into new_stage_id;

    for cp in select * from jsonb_array_elements(stage->'checkpoints')
    loop
      insert into checkpoints (stage_id, description, standard_reference, order_index)
      values (new_stage_id, cp->>'d', cp->>'r', 0);
    end loop;

    next_order := next_order + 1;
  end loop;

  -- The new floor's first stage (Column) starts in_progress immediately —
  -- the gate condition (previous floor's Slab & Beam approved) was already
  -- checked above before any of this ran. Everything after it starts
  -- locked and unlocks in turn via the existing sign-off trigger.
  update checklist_stages set status = 'in_progress', unlocked_at = now()
    where project_id = target_project_id and floor_number = next_floor
      and order_index = (select min(order_index) from checklist_stages where project_id = target_project_id and floor_number = next_floor);
end;
$$ language plpgsql security definer;

grant execute on function add_next_floor(uuid) to authenticated;

-- Only this project's creator can delete it — not the designer, not an
-- admin, deliberately, per the explicit decision that this authority
-- stays narrower than everything else in the app. Blocked entirely, with
-- no override, the moment any stage on the project has been signed off —
-- that's the line between "clean up something that shouldn't exist" and
-- "erase a confirmed record," and it's not negotiable once crossed.
-- checklist_stages, checkpoints, checkpoint_evidence, and project_members
-- all cascade automatically on the actual delete below; sign_offs
-- deliberately does not (see its table definition), which is exactly why
-- this check has to happen first, explicitly, with a clear message,
-- rather than letting that absence surface as a raw constraint error.
create or replace function delete_project(target_project_id uuid)
returns void as $$
declare
  is_creator boolean;
  has_signoffs boolean;
begin
  select (created_by = auth.uid()) into is_creator
  from projects where id = target_project_id;

  if not coalesce(is_creator, false) then
    raise exception 'Only this project''s creator can delete it.';
  end if;

  select exists(
    select 1 from sign_offs so
    join checklist_stages cs on cs.id = so.stage_id
    where cs.project_id = target_project_id
  ) into has_signoffs;

  if has_signoffs then
    raise exception 'This project has at least one signed-off stage and can no longer be deleted — once work is confirmed, the record is permanent.';
  end if;

  delete from projects where id = target_project_id;
end;
$$ language plpgsql security definer;

grant execute on function delete_project(uuid) to authenticated;

-- ----------------------------------------------------------------------------
-- Performance indexes.
-- project_members(project_id, user_id) and checklist_stages(project_id,
-- stage_key) already have an index each, as a side effect of their unique
-- constraints above - genuinely nothing more needed there. These three
-- don't have that side effect, since nothing about them is unique, and
-- every one of them gets queried constantly (every stage's checkpoints,
-- every checkpoint's evidence, every sign-off check) - worth adding
-- explicitly now, before real usage at scale makes the gap felt, rather
-- than after.
-- ----------------------------------------------------------------------------
create index if not exists idx_checkpoints_stage_id on checkpoints (stage_id);
create index if not exists idx_checkpoint_evidence_checkpoint_id on checkpoint_evidence (checkpoint_id);
create index if not exists idx_sign_offs_stage_id on sign_offs (stage_id);

-- ----------------------------------------------------------------------------
-- Stage seeding used to run automatically via an on_project_created trigger,
-- firing immediately after the projects row was inserted. That worked fine
-- when every project always started at Foundation — but "start from any
-- stage" needs to know whether the CREATOR is this project's designer, and
-- that lives on project_members, which the client only inserts in a second,
-- separate call right after creating the project. A trigger firing on the
-- projects insert would run before that row exists, so it could never
-- correctly check designer authorization. Replacing the trigger with an
-- explicit function the client calls once both inserts have succeeded.
--
-- finalize_project_setup: called right after project_members is inserted.
--   - No special start requested (null or 'foundation'): seeds immediately,
--     identical to the old always-Foundation behavior.
--   - A later stage requested, and the creator already has the authority to
--     confirm it (they're this project's nominated designer, or a platform
--     admin): seeds immediately, with earlier stages marked not_tracked.
--   - A later stage requested, creator does NOT have that authority: no
--     stages are created yet. start_stage_pending is set true, and the
--     project sits waiting for approve_project_start_stage below.
create or replace function finalize_project_setup(target_project_id uuid)
returns void as $$
declare
  requested_key text;
  requested_floors int;
begin
  select requested_start_stage_key, requested_floor_count
    into requested_key, requested_floors
  from projects where id = target_project_id;

  if requested_key is null or requested_key = 'layout' then
    perform create_default_stages_and_checkpoints(target_project_id, 'layout', coalesce(requested_floors, 0));
    return;
  end if;

  if current_user_is_project_designer(target_project_id) or current_user_is_admin() then
    perform create_default_stages_and_checkpoints(target_project_id, requested_key, coalesce(requested_floors, 0));
  else
    update projects set start_stage_pending = true where id = target_project_id;
  end if;
end;
$$ language plpgsql security definer;

grant execute on function finalize_project_setup(uuid) to authenticated;

-- Called by this project's nominated designer, or a platform admin, to
-- confirm a pending "start from a later stage" request someone else made
-- at project creation. Re-checks authorization itself rather than trusting
-- the caller — the same "RLS/database is the real boundary, not the UI"
-- principle the sign-off fix above exists to enforce.
create or replace function approve_project_start_stage(target_project_id uuid)
returns void as $$
declare
  requested_key text;
  requested_floors int;
  already_seeded boolean;
begin
  if not (current_user_is_project_designer(target_project_id) or current_user_is_admin()) then
    raise exception 'Only this project''s nominated designer or a platform admin can confirm the starting stage.';
  end if;

  select exists(select 1 from checklist_stages where project_id = target_project_id) into already_seeded;
  if already_seeded then
    raise exception 'This project''s stages have already been set up.';
  end if;

  select requested_start_stage_key, requested_floor_count
    into requested_key, requested_floors
  from projects where id = target_project_id;

  perform create_default_stages_and_checkpoints(
    target_project_id, coalesce(requested_key, 'layout'), coalesce(requested_floors, 0)
  );

  update projects set start_stage_pending = false where id = target_project_id;
end;
$$ language plpgsql security definer;

grant execute on function approve_project_start_stage(uuid) to authenticated;

-- ----------------------------------------------------------------------------
-- Stage-gating: the moment a sign-off is inserted for a stage, that stage
-- becomes 'approved' and the next stage (by order_index) becomes
-- 'in_progress' and unlocked. This is the actual mechanism behind "only
-- Foundation starts unlocked; the rest unlock one at a time."
-- ----------------------------------------------------------------------------
create or replace function unlock_next_stage_on_signoff()
returns trigger as $$
declare
  this_project_id uuid;
  this_order_index int;
begin
  update checklist_stages
    set status = 'approved'
    where id = new.stage_id;

  select project_id, order_index into this_project_id, this_order_index
    from checklist_stages where id = new.stage_id;

  update checklist_stages
    set status = 'in_progress', unlocked_at = now()
    where project_id = this_project_id
      and order_index = this_order_index + 1
      and status = 'locked';

  return new;
end;
$$ language plpgsql security definer;

create trigger unlock_next_stage_on_signoff_trigger
  after insert on sign_offs
  for each row execute function unlock_next_stage_on_signoff();

-- ----------------------------------------------------------------------------
-- Storage bucket for checkpoint evidence photos. Private (not public) —
-- access goes through the same project-membership check as every other
-- table, via the storage policies below, not a guessable public URL.
-- Path convention: {project_id}/{checkpoint_id}/{uuid}.jpg
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('checkpoint-evidence', 'checkpoint-evidence', false, 15728640)
on conflict (id) do update set file_size_limit = 15728640;

create policy "members can view evidence files of their projects"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'checkpoint-evidence'
    and (is_project_member((storage.foldername(name))[1]::uuid) or current_user_is_admin())
  );

create policy "members can upload evidence files to their projects"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'checkpoint-evidence'
    and is_project_member((storage.foldername(name))[1]::uuid)
  );
-- No update/delete policy here either — same immutability rule as the
-- checkpoint_evidence table row that points at this file.


-- ============================================================================
-- FIX — sign-off was only restricted to the nominated designer in the app's
-- UI (hiding the button from everyone else), not in the database itself.
-- Anyone could still have called the API directly and signed off as a
-- non-designer, which would also have unlocked the next stage — the same
-- gap the "RLS is the real boundary, the UI is not" principle exists to
-- catch. Replacing the original insert policy with one that checks
-- is_project_designer at the database level, not just project membership.
-- ============================================================================
create or replace function current_user_is_project_designer(target_project_id uuid)
returns boolean as $$
  select exists (
    select 1 from project_members
    where project_id = target_project_id
      and user_id = auth.uid()
      and is_project_designer = true
  );
$$ language sql security definer stable;

drop policy "project members can sign off as themselves" on sign_offs;

-- ============================================================================
-- PLUMBING & ELECTRICAL MATERIAL CALCULATOR — two calculators (trade
-- distinguishes them), same underlying data model, categorized by room
-- per instruction. AI reads a photo/plan/description per room and
-- proposes materials with a real quantity engine backing it - the AI's
-- job is recognition and description, not inventing numbers from nothing;
-- see lib/materials/grounding.ts for the actual constraint.
--
-- Lifecycle: draft (fully editable) -> finalized (permanently locked,
-- enforced below by trigger, not just by hiding the edit button in the
-- UI). No financial content from ADRITH itself anywhere in this schema -
-- quotations carry a shop owner's own submitted price as free text,
-- which ADRITH stores and displays but never calculates, checks, or is
-- responsible for.
--
-- This section was rewritten once, in place, after the original version
-- was found to have never actually reached the live database - the
-- batch had been handed over earlier and set aside ("I will do that
-- shortly"), and by the time it was finally run, it failed outright.
-- Investigating why turned up two real, independent bugs in the
-- original SQL, neither related to why it got set aside in the first
-- place:
--
-- 1) An ordering bug: the "invited shop owners can view lists shared
--    with them" policy on material_lists referenced
--    material_list_shop_invites before that table existed yet in
--    statement order. CREATE POLICY validates table references at
--    creation time, so this fails immediately on a fresh run - almost
--    certainly the actual reason the batch failed when it was finally
--    attempted. Fixed by moving material_list_shop_invites's table
--    creation earlier; its own policies stay where they were, since
--    those only need the material_lists TABLE (not any particular
--    policy on it) to exist.
--
-- 2) A genuine circular RLS reference, only found by testing against
--    real data rather than re-reading the SQL: that same "invited shop
--    owners" policy reads material_list_shop_invites, whose own
--    "project members can view invites on their lists" policy reads
--    back into material_lists - a real mutual reference Postgres
--    correctly refuses to evaluate ("infinite recursion detected in
--    policy for relation material_lists"). Fixed with a small
--    security-definer helper function, is_invited_shop_owner_for_list()
--    - the same technique is_project_member() already uses everywhere
--    else in this schema to safely cross an RLS boundary without
--    triggering the other table's own policies.
--
-- Retested end to end after both fixes: DDL loads clean standalone, and
-- a full functional lifecycle (create draft, finalize, invite a shop
-- owner, submit a quotation, confirm an unrelated user and an uninvited
-- shop owner see neither) passes against real rows, not just empty
-- tables - the recursion specifically only surfaces once real data
-- makes the policies actually evaluate against each other.
-- ============================================================================
create table if not exists material_lists (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  created_by uuid not null references profiles (id),
  trade text not null check (trade in ('plumbing', 'electrical')),
  room_type text not null,
  -- Full room-by-room material breakdown as structured JSON - see
  -- lib/materials/types.ts for the real shape. Replaced wholesale on
  -- each edit while in draft, same pattern as other structured-data
  -- tables in this platform (vastu_assessments, quantity_calculations).
  items jsonb not null default '[]'::jsonb,
  -- What the AI actually saw, kept for reference even after finalizing.
  source_type text check (source_type in ('photo', 'plan', 'description')),
  source_storage_path text,
  source_description text,
  status text not null default 'draft' check (status in ('draft', 'finalized')),
  finalized_by uuid references profiles (id),
  finalized_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table material_lists enable row level security;

-- Moved up from later in the original section - has to exist before the
-- "invited shop owners can view lists shared with them" policy below,
-- which references it. See header note.
create table if not exists material_list_shop_invites (
  id uuid primary key default gen_random_uuid(),
  material_list_id uuid not null references material_lists (id) on delete cascade,
  shop_owner_id uuid not null references profiles (id),
  invited_by uuid not null references profiles (id),
  created_at timestamptz not null default now(),
  unique (material_list_id, shop_owner_id)
);

alter table material_list_shop_invites enable row level security;

-- Breaks a real circular RLS reference: this policy needs to check
-- material_list_shop_invites, whose own "project members can view
-- invites" policy reads back into material_lists - a genuine mutual
-- reference Postgres correctly refuses to evaluate ("infinite recursion
-- detected in policy for relation material_lists"), caught only by
-- actually running a real query against real data, not by reading the
-- SQL. A security-definer helper (same trick is_project_member() already
-- uses everywhere else in this schema) bypasses RLS on the table it
-- reads internally, which is exactly what breaks the cycle.
create or replace function is_invited_shop_owner_for_list(target_list_id uuid)
returns boolean as $$
  select exists (
    select 1 from material_list_shop_invites
    where material_list_id = target_list_id and shop_owner_id = auth.uid()
  );
$$ language sql security definer stable;

drop policy if exists "project members can view their project's material lists" on material_lists;
drop policy if exists "invited shop owners can view lists shared with them" on material_lists;
drop policy if exists "project members can create material lists" on material_lists;
drop policy if exists "creator can update their own draft material list" on material_lists;

create policy "project members can view their project's material lists"
  on material_lists for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "invited shop owners can view lists shared with them"
  on material_lists for select
  to authenticated
  using (is_invited_shop_owner_for_list(id));

create policy "project members can create material lists"
  on material_lists for insert
  to authenticated
  with check (created_by = auth.uid() and is_project_member(project_id));

create policy "creator can update their own draft material list"
  on material_lists for update
  to authenticated
  using (created_by = auth.uid() and is_project_member(project_id))
  with check (created_by = auth.uid());

-- The real lock enforcement - a finalized list cannot be edited again by
-- anyone, including its own creator, regardless of what the UI shows.
-- Only the specific draft->finalized transition is allowed through.
create or replace function enforce_material_list_lock()
returns trigger as $$
begin
  if old.status = 'finalized' then
    raise exception 'This material list is finalized and permanently locked. Create a new list for any change.';
  end if;
  new.updated_at := now();
  return new;
end;
$$ language plpgsql;

drop trigger if exists enforce_material_list_lock_trigger on material_lists;
create trigger enforce_material_list_lock_trigger
  before update on material_lists
  for each row execute function enforce_material_list_lock();

-- ----------------------------------------------------------------------------
-- Shop invites - the list creator explicitly shares a FINALIZED list with
-- a specific shop owner, found the same way a project member is found -
-- by their real ADRITH account email, reusing find_user_by_email rather
-- than inventing a second lookup mechanism. (Table itself was moved up
-- above material_lists's policies - just its own policies live here.)
-- ----------------------------------------------------------------------------
drop policy if exists "project members can view invites on their lists" on material_list_shop_invites;
drop policy if exists "shop owners can view their own invites" on material_list_shop_invites;
drop policy if exists "list creator can invite shop owners to a finalized list" on material_list_shop_invites;

create policy "project members can view invites on their lists"
  on material_list_shop_invites for select
  to authenticated
  using (
    exists (
      select 1 from material_lists ml
      where ml.id = material_list_id and is_project_member(ml.project_id)
    )
  );

create policy "shop owners can view their own invites"
  on material_list_shop_invites for select
  to authenticated
  using (shop_owner_id = auth.uid());

create policy "list creator can invite shop owners to a finalized list"
  on material_list_shop_invites for insert
  to authenticated
  with check (
    invited_by = auth.uid()
    and exists (
      select 1 from material_lists ml
      where ml.id = material_list_id and ml.created_by = auth.uid() and ml.status = 'finalized'
    )
  );

-- ----------------------------------------------------------------------------
-- Quotations - a shop owner's own real quote against a list. Immutable
-- once submitted, same principle as sign_offs and checkpoint_evidence - a
-- real record of what was quoted and when, not something edited in
-- place. A revised quote is a new row, not an edit to the old one.
-- ----------------------------------------------------------------------------
create table if not exists material_list_quotations (
  id uuid primary key default gen_random_uuid(),
  material_list_id uuid not null references material_lists (id) on delete cascade,
  shop_owner_id uuid not null references profiles (id),
  quote_details text not null,
  created_at timestamptz not null default now()
);

alter table material_list_quotations enable row level security;

drop policy if exists "project members can view quotations on their lists" on material_list_quotations;
drop policy if exists "a shop owner can view their own submitted quotations" on material_list_quotations;
drop policy if exists "invited shop owners can submit a quotation" on material_list_quotations;

create policy "project members can view quotations on their lists"
  on material_list_quotations for select
  to authenticated
  using (
    exists (
      select 1 from material_lists ml
      where ml.id = material_list_id and is_project_member(ml.project_id)
    )
  );

create policy "a shop owner can view their own submitted quotations"
  on material_list_quotations for select
  to authenticated
  using (shop_owner_id = auth.uid());

create policy "invited shop owners can submit a quotation"
  on material_list_quotations for insert
  to authenticated
  with check (
    shop_owner_id = auth.uid()
    and is_invited_shop_owner_for_list(material_list_id)
  );

-- ----------------------------------------------------------------------------
-- Storage for source photos/plans, scoped by project like quantity-calc-files.
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('material-list-files', 'material-list-files', false, 15728640)
on conflict (id) do update set file_size_limit = 15728640;

drop policy if exists "members can view their project's material list files" on storage.objects;
drop policy if exists "members can upload material list files for their projects" on storage.objects;

create policy "members can view their project's material list files"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'material-list-files'
    and (is_project_member((storage.foldername(name))[1]::uuid) or current_user_is_admin())
  );

create policy "members can upload material list files for their projects"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'material-list-files'
    and is_project_member((storage.foldername(name))[1]::uuid)
  );

-- ----------------------------------------------------------------------------
-- Rate limit on AI analysis calls - same advisory-locked pattern already
-- proven for Ask Vastu. Tracks analysis
-- attempts (including clarifying-question round-trips), not finished
-- lists, since each round-trip is its own AI call and its own real cost.
-- ----------------------------------------------------------------------------
create table if not exists material_analysis_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  status text not null default 'pending' check (status in ('pending', 'done')),
  created_at timestamptz not null default now()
);

alter table material_analysis_attempts enable row level security;

drop policy if exists "users can view their own analysis attempts" on material_analysis_attempts;
drop policy if exists "users can log their own analysis attempts" on material_analysis_attempts;
drop policy if exists "users can complete their own pending analysis attempt" on material_analysis_attempts;
drop policy if exists "users can release their own pending analysis attempt" on material_analysis_attempts;

create policy "users can view their own analysis attempts"
  on material_analysis_attempts for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can log their own analysis attempts"
  on material_analysis_attempts for insert
  to authenticated
  with check (user_id = auth.uid());

-- SECURITY FIX: this table only ever had select/insert - no way to mark a
-- reservation done or release one that failed. Found while auditing after
-- the Isometric View removal: unlike isometric_generations (which got this
-- exact fix via a dedicated hardening patch), a failed AI call here
-- permanently cost the person one of their 20 daily attempts, for
-- something that was never their fault (a bad key, a network blip, an
-- Anthropic-side error). Same pattern now applied here: reserve as
-- 'pending' before the AI call, mark 'done' on success, delete (release)
-- on failure - a row that's gone no longer counts, no status filtering
-- needed in the limit check below.
create policy "users can complete their own pending analysis attempt"
  on material_analysis_attempts for update
  to authenticated
  using (user_id = auth.uid() and status = 'pending')
  with check (user_id = auth.uid());

create policy "users can release their own pending analysis attempt"
  on material_analysis_attempts for delete
  to authenticated
  using (user_id = auth.uid() and status = 'pending');

create or replace function enforce_material_analysis_limit()
returns trigger as $$
declare
  todays_count int;
begin
  perform pg_advisory_xact_lock(hashtext(new.user_id::text || ':material_analysis'));

  select count(*) into todays_count
  from material_analysis_attempts
  where user_id = new.user_id
    and created_at >= date_trunc('day', now());

  if todays_count >= 20 then
    raise exception 'Daily material analysis limit (20) already reached for today';
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_material_analysis_limit_trigger on material_analysis_attempts;
create trigger enforce_material_analysis_limit_trigger
  before insert on material_analysis_attempts
  for each row execute function enforce_material_analysis_limit();

-- ============================================================================
-- RCC QUANTITY CALCULATION — sits next to Civil & RCC Quality Control,
-- same real projects and stages, different purpose: material quantities
-- for procurement, not quality checkpoints. Entirely deterministic, same
-- principle as the Vastu Direction Checker and everything else in this
-- platform that can be exact by formula rather than by AI guessing -
-- doubly true here, since a wrong steel estimate someone mistakes for a
-- real design number is a genuine safety question, not just a cost one.
--
-- Deliberately NOT immutable like checkpoint_evidence/sign_offs - a
-- mismeasured footing gets re-entered and the same row updates, rather
-- than accumulating a confusing v1/v2/v3 history where it's unclear which
-- is current. Open to any project member to create/update, not restricted
-- to the designer - this is a working procurement tool, not a formal
-- sign-off record.
-- ============================================================================
create table if not exists quantity_calculations (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  user_id uuid not null references profiles (id),
  -- e.g. "footing", "pcc", "column", "brickwork" - matches a StageGroup key
  -- from lib/quantity/stage-config.ts, not a raw checklist_stages.stage_key
  -- (some groups intentionally combine two real stage_keys into one input).
  stage_group_key text not null,
  -- null for foundation groups (once per building); 0 = Ground, 1 = 1st, etc.
  -- for per-floor groups - mirrors checklist_stages.floor_number exactly.
  floor_number int,
  inputs jsonb not null,
  outputs jsonb not null,
  -- Optional, matching how Quality Control attaches a photo as reference -
  -- documentation of what was actually measured, not something any
  -- calculation depends on. The math never reads this column.
  photo_storage_path text,
  created_at timestamptz not null default now()
  -- Deliberately no unique(project_id, stage_group_key, floor_number) here
  -- - per instruction, this isn't a one-shot tool. Someone re-measuring,
  -- trying a different scenario, or just working the same stage again
  -- later gets a new row each time, not an overwrite of the last one.
  -- History, not a single current value.
);

alter table quantity_calculations enable row level security;

drop policy if exists "members can view quantity calculations on their projects" on quantity_calculations;
drop policy if exists "members can insert quantity calculations on their projects" on quantity_calculations;
drop policy if exists "members can update quantity calculations on their projects" on quantity_calculations;

create policy "members can view quantity calculations on their projects"
  on quantity_calculations for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "members can insert quantity calculations on their projects"
  on quantity_calculations for insert
  to authenticated
  with check (user_id = auth.uid() and is_project_member(project_id));

-- No update/delete policy, and no update trigger below either - each
-- calculation is now a real historical record the moment it's saved,
-- same immutability principle used for checkpoint_evidence and sign_offs.
-- A wrong entry gets corrected by saving a new one, not editing the old
-- one in place.

insert into storage.buckets (id, name, public, file_size_limit)
values ('quantity-calc-files', 'quantity-calc-files', false, 15728640)
on conflict (id) do update set file_size_limit = 15728640;

drop policy if exists "members can view their project's quantity calc files" on storage.objects;
drop policy if exists "members can upload quantity calc files for their projects" on storage.objects;

create policy "members can view their project's quantity calc files"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'quantity-calc-files'
    and (is_project_member((storage.foldername(name))[1]::uuid) or current_user_is_admin())
  );

create policy "members can upload quantity calc files for their projects"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'quantity-calc-files'
    and is_project_member((storage.foldername(name))[1]::uuid)
  );

-- ----------------------------------------------------------------------------
-- "Any doubts?" - a narrow, grounded Q&A step before results, same
-- discipline as Ask Vastu: answers measurement-methodology questions from
-- the same researched reference this tool's formulas already use, never
-- does arithmetic itself, and explicitly defers anything about structural
-- adequacy to a real engineer. Rate-limited for the same reason every
-- other AI-calling route here is - this one calls AI, the calculator
-- itself still doesn't.
-- ----------------------------------------------------------------------------
create table if not exists quantity_doubt_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  project_id uuid not null references projects (id) on delete cascade,
  stage_group_key text not null,
  question text not null,
  answer text not null,
  created_at timestamptz not null default now()
);

alter table quantity_doubt_messages enable row level security;

drop policy if exists "members can view their project's doubt messages" on quantity_doubt_messages;
drop policy if exists "members can insert doubt messages for their projects" on quantity_doubt_messages;

create policy "members can view their project's doubt messages"
  on quantity_doubt_messages for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "members can insert doubt messages for their projects"
  on quantity_doubt_messages for insert
  to authenticated
  with check (user_id = auth.uid() and is_project_member(project_id));

create or replace function enforce_quantity_doubt_limit()
returns trigger as $$
declare
  todays_count int;
begin
  perform pg_advisory_xact_lock(hashtext(new.user_id::text || ':quantity_doubt'));

  select count(*) into todays_count
  from quantity_doubt_messages
  where user_id = new.user_id
    and created_at >= date_trunc('day', now());

  if todays_count >= 40 then
    raise exception 'Daily question limit (40) already reached for this today';
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_quantity_doubt_limit_trigger on quantity_doubt_messages;
create trigger enforce_quantity_doubt_limit_trigger
  before insert on quantity_doubt_messages
  for each row execute function enforce_quantity_doubt_limit();

-- Same authority as sign-off, extended to day-to-day checkpoint status too
-- (Pass/Fail/Flag) — reflecting the later decision that only this
-- project's nominated designer finalizes anything, not just the final
-- stage sign-off. Everyone else on the project can still attach photos
-- freely (checkpoint_evidence, a separate table, untouched by this).
drop policy if exists "members can update checkpoint status in their projects" on checkpoints;
drop policy if exists "only the project's designer can update checkpoint status" on checkpoints;

create policy "only the project's designer can update checkpoint status"
  on checkpoints for update
  to authenticated
  using (
    current_user_is_project_designer((select project_id from checklist_stages where id = stage_id))
    or current_user_is_admin()
  )
  with check (
    current_user_is_project_designer((select project_id from checklist_stages where id = stage_id))
    or current_user_is_admin()
  );

-- ============================================================================
-- Vastu Consultation - questionnaire path (first slice; PDF/photo input is
-- a deliberate later addition, not built yet). Deliberately simple: this
-- path is entirely deterministic, no AI call
-- anywhere in it, so there's no paid-API budget to protect and no
-- reservation/pending-row dance needed. Just a plain record of what was
-- answered and what the deterministic engine computed from it.
-- ============================================================================
create table if not exists vastu_assessments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  -- Raw answers: [{room, bearingDegrees, source}, ...] - kept alongside the
  -- computed report so a future rule-engine update doesn't silently
  -- invalidate what someone already submitted.
  answers jsonb not null,
  report jsonb not null,
  created_at timestamptz not null default now()
);

alter table vastu_assessments enable row level security;

drop policy if exists "users can view their own vastu assessments" on vastu_assessments;
drop policy if exists "users can insert their own vastu assessments" on vastu_assessments;

create policy "users can view their own vastu assessments"
  on vastu_assessments for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can insert their own vastu assessments"
  on vastu_assessments for insert
  to authenticated
  with check (user_id = auth.uid());

-- ============================================================================
-- ASK VASTU — conversational base inside Vastu Consultation. Text questions
-- and optional photos in, grounded answers out. Unlike the Direction
-- Checker, this path DOES call AI - so it gets the same rate-limit
-- discipline every other AI-calling route in this platform has, not an
-- exception. Grounding data (room rules, zone themes, guidance content)
-- lives in lib/vastu/grounding.ts, built from lib/vastu/rules.ts,
-- lib/vastu/zones.ts, and lib/vastu/guidance-content.ts - the same
-- verified data the Direction Checker and the Guidance Library page both
-- already use, not a separate, hand-written knowledge source that could
-- drift out of sync with either.
-- ============================================================================
create table if not exists vastu_chat_conversations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  created_at timestamptz not null default now()
);

alter table vastu_chat_conversations enable row level security;

drop policy if exists "users can view their own vastu chat conversations" on vastu_chat_conversations;
drop policy if exists "users can insert their own vastu chat conversations" on vastu_chat_conversations;

create policy "users can view their own vastu chat conversations"
  on vastu_chat_conversations for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can insert their own vastu chat conversations"
  on vastu_chat_conversations for insert
  to authenticated
  with check (user_id = auth.uid());

create table if not exists vastu_chat_messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references vastu_chat_conversations (id) on delete cascade,
  -- Denormalized on purpose - lets the rate-limit trigger and the RLS
  -- policies below both work without a join back through conversations.
  user_id uuid not null references profiles (id),
  role text not null check (role in ('user', 'assistant')),
  content text not null,
  image_storage_path text,
  created_at timestamptz not null default now()
);

alter table vastu_chat_messages enable row level security;

drop policy if exists "users can view their own vastu chat messages" on vastu_chat_messages;
drop policy if exists "users can insert their own vastu chat messages" on vastu_chat_messages;

create policy "users can view their own vastu chat messages"
  on vastu_chat_messages for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can insert their own vastu chat messages"
  on vastu_chat_messages for insert
  to authenticated
  with check (user_id = auth.uid());

-- No update/delete policy - same immutability principle used everywhere
-- else in this platform. A conversation is a real record of what was
-- asked and answered; editing history after the fact isn't offered.

-- Rate limit: 40 USER messages/day (assistant replies don't count against
-- this - only the ones that actually trigger a paid AI call do). 40 is
-- deliberately generous, since a
-- single genuine back-and-forth conversation can easily run 6-10 messages
-- on its own and this is a much lighter per-call cost, not because abuse
-- matters less. Same advisory-lock pattern already proven for
-- checkpoint_evidence, for the same reason -
-- so two simultaneous requests can't both slip past the count check
-- before either commits.
create or replace function enforce_vastu_chat_message_limit()
returns trigger as $$
declare
  todays_count int;
begin
  if new.role != 'user' then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtext(new.user_id::text || ':vastu_chat'));

  select count(*) into todays_count
  from vastu_chat_messages
  where user_id = new.user_id
    and role = 'user'
    and created_at >= date_trunc('day', now());

  if todays_count >= 40 then
    raise exception 'Daily message limit (40) already reached for Ask Vastu today';
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_vastu_chat_message_limit_trigger on vastu_chat_messages;
create trigger enforce_vastu_chat_message_limit_trigger
  before insert on vastu_chat_messages
  for each row execute function enforce_vastu_chat_message_limit();

-- ----------------------------------------------------------------------------
-- Storage bucket for Ask Vastu photo uploads. Private, scoped per-user.
-- Path convention:
-- {user_id}/{conversation_id}/{uuid}.jpg
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('vastu-chat-files', 'vastu-chat-files', false, 15728640)
on conflict (id) do update set file_size_limit = 15728640;

drop policy if exists "users can view their own vastu chat files" on storage.objects;
drop policy if exists "users can upload their own vastu chat files" on storage.objects;

create policy "users can view their own vastu chat files"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'vastu-chat-files'
    and ((storage.foldername(name))[1]::uuid = auth.uid() or current_user_is_admin())
  );

create policy "users can upload their own vastu chat files"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'vastu-chat-files'
    and (storage.foldername(name))[1]::uuid = auth.uid()
  );

-- ============================================================================
-- PATCH — Multi-tenancy: ADRITH becomes a platform any firm, contractor,
-- or engineer can subscribe to, not an internal-only tool.
-- Run this once in the Supabase SQL Editor. Already folded into
-- schema.sql for a from-scratch build. Safe to run multiple times (every
-- statement is idempotent - if not exists / or replace / drop-then-create
-- policy - and the data migration is guarded on "no firms exist yet").
--
-- TESTED against a real local Postgres instance before this ever touched
-- the live database - a full mock of Supabase's auth.uid()/auth.jwt(),
-- two competing firms, cross-firm collaborators, and 24 assertions run
-- as the actual `authenticated` role (RLS genuinely enforced, not
-- bypassed by a superuser connection). Two real bugs were caught and
-- fixed this way before they ever reached production:
--
-- 1) An ordering bug in an earlier draft of this exact patch - a firms
--    policy referenced profiles.firm_id before that column existed yet
--    in statement order. Postgres doesn't validate this at review time;
--    it only surfaces when the statements actually run in sequence.
--
-- 2) A privilege-escalation gap: the two new profiles columns
--    (firm_id, is_firm_admin) were not covered by the existing
--    lock_privileged_profile_fields trigger that already protects
--    role/license_verified/is_platform_admin from being self-edited via
--    a raw update call. Confirmed exploitable in the test harness before
--    the fix (a regular user could set is_firm_admin = true on their own
--    row); confirmed blocked after.
--
-- What's confirmed working end to end: self-serve firm creation at
-- signup, joining an existing firm via a real invite (wrong-email
-- claims are silently rejected, not linked), the subscription gate on
-- project creation (a firm stuck on 'pending' cannot create projects),
-- cross-firm project/profile isolation, firm-admin firm-wide project
-- visibility, cross-firm collaborators still working exactly as before,
-- and every downstream tool (quantity_calculations tested directly,
-- the same is_project_member() pattern covers vastu/materials/civil-qc
-- identically) staying correctly scoped with no changes needed there.
-- ============================================================================

-- Extends the existing lock_privileged_profile_fields trigger to also
-- protect firm_id and is_firm_admin - without this, "users can update
-- their own profile" (using (id = auth.uid())) would let anyone grant
-- themselves firm-admin rights or move themselves into another firm's
-- id via a raw update call, the exact class of bug that trigger already
-- exists to prevent for role/license_verified/is_platform_admin.
--
-- The signup trigger (handle_new_user, below) legitimately needs to set
-- both fields once, at account creation. Rather than lean only on the
-- existing has_jwt_context heuristic (correct for the SQL-editor
-- bootstrap case, but not something this sandbox can verify against a
-- real Supabase project for the signup-trigger timing specifically), it
-- sets an explicit, transaction-local session flag right before doing
-- so. That flag is never reachable from a client request - it's only
-- ever set from inside this trigger's own function body, which end
-- users have no path to invoke directly.
create or replace function lock_privileged_profile_fields()
returns trigger as $$
declare
  requester_is_admin boolean;
  has_jwt_context boolean;
  is_signup_context boolean;
begin
  has_jwt_context := coalesce(auth.jwt(), '{}'::jsonb) != '{}'::jsonb;
  is_signup_context := coalesce(current_setting('adrith.signup_trigger_context', true), '') = 'true';

  select coalesce(is_platform_admin, false) into requester_is_admin
  from profiles where id = auth.uid();
  requester_is_admin := coalesce(requester_is_admin, false);

  if has_jwt_context and not requester_is_admin and not is_signup_context then
    new.role := old.role;
    new.is_platform_admin := old.is_platform_admin;
    new.license_verified := old.license_verified;
    new.firm_id := old.firm_id;
    new.is_firm_admin := old.is_firm_admin;
  end if;

  return new;
end;
$$ language plpgsql security definer;
-- (trigger itself, lock_privileged_profile_fields_trigger, already
-- exists from the base schema and points at this function by name - no
-- need to redefine it, `create or replace function` is enough.)

create table if not exists firms (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid not null references profiles (id),
  -- pending: signed up, not yet paying. active: full access. past_due /
  -- cancelled: access withdrawn. No payment processor is wired up yet
  -- (Razorpay is the India-market candidate) - until it is, an admin
  -- flips this manually. See stamp_project_firm_id() below for the actual
  -- enforcement point.
  subscription_status text not null default 'pending'
    check (subscription_status in ('pending', 'active', 'past_due', 'cancelled')),
  created_at timestamptz not null default now()
);

alter table firms enable row level security;

-- profiles.firm_id / is_firm_admin have to exist before any firms policy
-- can reference them below - added here, ahead of those policies.
alter table profiles add column if not exists firm_id uuid references firms (id);
alter table profiles add column if not exists is_firm_admin boolean not null default false;

create index if not exists idx_profiles_firm_id on profiles (firm_id);
create index if not exists idx_project_members_user_id on project_members (user_id);
create index if not exists idx_projects_created_by on projects (created_by);

create policy "firm members can view their own firm"
  on firms for select
  to authenticated
  using (id = (select firm_id from profiles where id = auth.uid()) or current_user_is_admin());

create policy "firm admins can update their own firm"
  on firms for update
  to authenticated
  using (
    exists (select 1 from profiles where id = auth.uid() and is_firm_admin and firm_id = firms.id)
  )
  with check (
    exists (select 1 from profiles where id = auth.uid() and is_firm_admin and firm_id = firms.id)
  );

create policy "admin can update any firm"
  on firms for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

-- Deliberately no insert policy here for regular users - firm creation
-- only ever happens inside handle_new_user() below (security definer,
-- runs as the function owner, bypasses RLS), never as a raw client
-- insert. That's what stops someone creating a firm row without also
-- correctly becoming its admin in the same atomic step.

create or replace function current_user_firm_id()
returns uuid as $$
  select firm_id from profiles where id = auth.uid();
$$ language sql security definer stable;

-- Used by the profiles policy below: does auth.uid() share at least one
-- project (as creator or member - the creator is never auto-added to
-- project_members, so both have to be checked) with the target user?
-- This is what keeps "show me my teammate's name on this project" working
-- for cross-firm collaborators once profiles stops being world-readable.
create or replace function shares_project_with(other_user_id uuid)
returns boolean as $$
  select exists (
    select 1 from projects p
    where
      (p.created_by = auth.uid() or exists (
        select 1 from project_members pm where pm.project_id = p.id and pm.user_id = auth.uid()
      ))
      and
      (p.created_by = other_user_id or exists (
        select 1 from project_members pm where pm.project_id = p.id and pm.user_id = other_user_id
      ))
  );
$$ language sql security definer stable;

-- Was "using (true)" - any signed-up user could read any other user's
-- name/role, harmless when everyone was Adrith staff, a real cross-firm
-- staff-directory leak once anyone can sign up. Narrowed to: yourself,
-- a platform admin, same firm, or someone you actually share a project
-- with (preserves the existing cross-firm-collaborator case untouched).
drop policy if exists "profiles are readable by any authenticated user" on profiles;
create policy "profiles are readable within firm or shared projects"
  on profiles for select
  to authenticated
  using (
    id = auth.uid()
    or current_user_is_admin()
    or (firm_id is not null and firm_id = current_user_firm_id())
    or shares_project_with(id)
  );

alter table projects add column if not exists firm_id uuid references firms (id);
create index if not exists idx_projects_firm_id on projects (firm_id);

-- Firm is stamped server-side from the creator's own profile, never taken
-- from client input (same principle as every other identity-bearing
-- column in this schema). Also the actual subscription gate: a firm that
-- hasn't been activated can't create new projects. This is the one choke
-- point every tool in the app sits behind, so nothing else needs its own
-- separate subscription check.
create or replace function stamp_project_firm_id()
returns trigger as $$
declare
  creator_firm_id uuid;
  creator_sub_status text;
begin
  select p.firm_id, f.subscription_status into creator_firm_id, creator_sub_status
  from profiles p
  left join firms f on f.id = p.firm_id
  where p.id = new.created_by;

  if creator_firm_id is null then
    raise exception 'You must belong to a firm before creating a project.';
  end if;

  if creator_sub_status is distinct from 'active' then
    raise exception 'Your firm''s subscription is not active yet. Contact support to activate it.';
  end if;

  new.firm_id := creator_firm_id;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists stamp_project_firm_id_trigger on projects;
create trigger stamp_project_firm_id_trigger
  before insert on projects
  for each row execute function stamp_project_firm_id();

-- Firm admins see every project their own firm owns, not only the ones
-- they personally happen to be a project_member on - preserves how a
-- small firm like Adrith already works today (the founder effectively
-- sees everything) rather than narrowing it as a side effect of this
-- change. Regular firm staff still only see what they're explicitly
-- added to, exactly as before.
drop policy if exists "members can view their projects" on projects;
create policy "members can view their projects"
  on projects for select
  to authenticated
  using (
    is_project_member(id)
    or created_by = auth.uid()
    or current_user_is_admin()
    or (
      firm_id = current_user_firm_id()
      and exists (select 1 from profiles where id = auth.uid() and is_firm_admin)
    )
  );

-- ----------------------------------------------------------------------------
-- FIRM INVITES - a firm admin invites a specific email to join their firm's
-- team. Mirrors material_list_shop_invites: no "join by typing a firm name"
-- path exists, since that would let anyone claim any firm.
-- ----------------------------------------------------------------------------
create table if not exists firm_invites (
  id uuid primary key default gen_random_uuid(),
  firm_id uuid not null references firms (id),
  invited_email text not null,
  invited_by uuid not null references profiles (id),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'revoked')),
  created_at timestamptz not null default now()
);

alter table firm_invites enable row level security;

create policy "firm admins can view invites for their firm"
  on firm_invites for select
  to authenticated
  using (
    exists (select 1 from profiles where id = auth.uid() and is_firm_admin and firm_id = firm_invites.firm_id)
    or current_user_is_admin()
  );

create policy "firm admins can create invites for their firm"
  on firm_invites for insert
  to authenticated
  with check (
    invited_by = auth.uid()
    and exists (select 1 from profiles where id = auth.uid() and is_firm_admin and firm_id = firm_invites.firm_id)
  );

create policy "firm admins can revoke invites for their firm"
  on firm_invites for update
  to authenticated
  using (
    exists (select 1 from profiles where id = auth.uid() and is_firm_admin and firm_id = firm_invites.firm_id)
  )
  with check (status = 'revoked');

-- ----------------------------------------------------------------------------
-- SELF-SERVE FIRM CREATION, extending handle_new_user()
-- Runs at the moment the auth.users row is inserted (signUp() time), not
-- at first confirmed login - so this doesn't depend on email confirmation
-- being done first. firm_action/firm_name/invite_id travel in the same
-- raw_user_meta_data the role/full_name/date_of_birth fields already use.
-- shop_owner accounts are deliberately skipped entirely - see the
-- shop_owner role's own design note elsewhere in this schema; they stay
-- firm-independent on purpose. Anything malformed (bad invite id, email
-- mismatch, missing firm name) degrades to "account created, no firm
-- yet" rather than failing signup outright - the app's own onboarding
-- screen is what catches and resolves that, not a trigger-level error.
-- ----------------------------------------------------------------------------
create or replace function handle_new_user()
returns trigger as $$
declare
  requested_role public.user_role;
  dob date;
  firm_action text;
  requested_firm_name text;
  requested_invite_id uuid;
  new_firm_id uuid;
  invite_record record;
begin
  requested_role := coalesce((new.raw_user_meta_data ->> 'role')::public.user_role, 'contractor');

  if requested_role = 'student' then
    dob := (new.raw_user_meta_data ->> 'date_of_birth')::date;
    if dob is null or dob > (current_date - interval '18 years')::date then
      raise exception 'Student accounts require confirming you are 18 or older.';
    end if;
  end if;

  insert into public.profiles (id, full_name, role)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'full_name', ''),
    requested_role
  );

  if requested_role != 'shop_owner' then
    firm_action := new.raw_user_meta_data ->> 'firm_action';

    -- Transaction-local (the `true` argument) - clears itself at commit,
    -- never leaks into any later, unrelated update on this connection.
    perform set_config('adrith.signup_trigger_context', 'true', true);

    if firm_action = 'create' then
      requested_firm_name := nullif(trim(new.raw_user_meta_data ->> 'firm_name'), '');
      if requested_firm_name is not null then
        insert into firms (name, created_by, subscription_status)
        values (requested_firm_name, new.id, 'pending')
        returning id into new_firm_id;

        update public.profiles set firm_id = new_firm_id, is_firm_admin = true where id = new.id;
      end if;

    elsif firm_action = 'join' then
      begin
        requested_invite_id := nullif(new.raw_user_meta_data ->> 'invite_id', '')::uuid;
      exception when others then
        requested_invite_id := null;
      end;

      if requested_invite_id is not null then
        select * into invite_record from firm_invites
        where id = requested_invite_id
          and status = 'pending'
          and lower(invited_email) = lower(new.email);

        if found then
          update public.profiles set firm_id = invite_record.firm_id, is_firm_admin = false where id = new.id;
          update firm_invites set status = 'accepted' where id = requested_invite_id;
        end if;
      end if;
    end if;
  end if;

  return new;
end;
$$ language plpgsql security definer set search_path = public;

-- ----------------------------------------------------------------------------
-- POST-SIGNUP RECOVERY: create_firm_for_self / accept_firm_invite_for_self
-- handle_new_user() only ever runs once, at signup. Since a bad/missing
-- firm_action there deliberately doesn't fail the signup (see the note
-- above handle_new_user), an account can genuinely end up with no firm -
-- these two give that person a way to fix it from inside the app
-- afterward, using the exact same logic and the same signup_trigger_context
-- bypass, rather than being permanently stuck with no way back in.
-- ----------------------------------------------------------------------------
create or replace function create_firm_for_self(new_firm_name text)
returns uuid as $$
declare
  caller_firm_id uuid;
  new_firm_id uuid;
begin
  select firm_id into caller_firm_id from profiles where id = auth.uid();
  if caller_firm_id is not null then
    raise exception 'You already belong to a firm.';
  end if;

  if new_firm_name is null or trim(new_firm_name) = '' then
    raise exception 'Firm name is required.';
  end if;

  insert into firms (name, created_by, subscription_status)
  values (trim(new_firm_name), auth.uid(), 'pending')
  returning id into new_firm_id;

  perform set_config('adrith.signup_trigger_context', 'true', true);
  update profiles set firm_id = new_firm_id, is_firm_admin = true where id = auth.uid();

  return new_firm_id;
end;
$$ language plpgsql security definer;

grant execute on function create_firm_for_self(text) to authenticated;

create or replace function accept_firm_invite_for_self(target_invite_id uuid)
returns uuid as $$
declare
  caller_firm_id uuid;
  caller_email text;
  invite_record record;
begin
  select firm_id into caller_firm_id from profiles where id = auth.uid();
  if caller_firm_id is not null then
    raise exception 'You already belong to a firm.';
  end if;

  select email into caller_email from auth.users where id = auth.uid();

  select * into invite_record from firm_invites
  where id = target_invite_id
    and status = 'pending'
    and lower(invited_email) = lower(caller_email);

  if not found then
    raise exception 'This invite is invalid, already used, or was sent to a different email address.';
  end if;

  perform set_config('adrith.signup_trigger_context', 'true', true);
  update profiles set firm_id = invite_record.firm_id, is_firm_admin = false where id = auth.uid();
  update firm_invites set status = 'accepted' where id = target_invite_id;

  return invite_record.firm_id;
end;
$$ language plpgsql security definer;

grant execute on function accept_firm_invite_for_self(uuid) to authenticated;

-- ----------------------------------------------------------------------------
-- DATA MIGRATION: existing Adrith data becomes the first firm.
-- Idempotent (guarded on "no firms exist yet") so it's safe if this file
-- is accidentally run twice. Excludes shop_owner profiles on purpose -
-- they were never Adrith staff and shouldn't be swept into the firm.
-- ----------------------------------------------------------------------------
do $$
declare
  adrith_firm_id uuid;
  first_admin_id uuid;
begin
  if not exists (select 1 from firms) then
    select id into first_admin_id from profiles where is_platform_admin = true order by created_at asc limit 1;
    if first_admin_id is null then
      select id into first_admin_id from profiles order by created_at asc limit 1;
    end if;

    if first_admin_id is not null then
      insert into firms (name, created_by, subscription_status)
      values ('Adrith Designs and Constructions', first_admin_id, 'active')
      returning id into adrith_firm_id;

      update profiles
      set firm_id = adrith_firm_id, is_firm_admin = (id = first_admin_id)
      where firm_id is null and role != 'shop_owner';

      update projects set firm_id = adrith_firm_id where firm_id is null;
    end if;
  end if;
end $$;

alter table projects alter column firm_id set not null;

-- ============================================================================
-- PATCH — tool-scoped project visibility.
-- Run this once in the Supabase SQL Editor. Already folded into schema.sql.
--
-- Reverses the earlier "one shared project, every tool gets its own
-- create button" decision - after actually using it, a project created
-- in one tool (e.g. Civil & RCC) showing up in every other tool's list
-- (Quantities, Plumbing Materials, Electrical Materials) turned out to
-- be the wrong call in practice. Now: a project created in one tool is
-- only ever listed in that same tool, in every direction, not just the
-- three newer tools that previously lacked their own create button.
--
-- created_in_tool is deliberately just an application-level list filter,
-- not a new RLS/security boundary - the existing membership-based RLS on
-- projects is completely unchanged, still the real access control. This
-- only changes which of the projects a user is ALREADY allowed to see
-- get listed in which tool's picker.
--
-- Existing projects (created_in_tool left null) are grandfathered to
-- keep showing up everywhere they already did - real client projects
-- with real saved work (quantity calculations, material lists) should
-- never suddenly vanish from a tool because of a rule made after the
-- fact. Only new projects, created after this patch runs, are strictly
-- confined to the one tool they were made in.
--
-- Safe to run against a live database: adds one nullable column, changes
-- no existing data, no RLS changes.
-- ============================================================================
alter table projects add column if not exists created_in_tool text;

-- ============================================================================
-- PATCH — Completed Projects: firm-internal cloud storage for drawings and
-- site photos, organized as folders (usually per-project, any name is
-- fine) each containing two sections. Replaces an earlier design built
-- around a platform-wide public showcase - confirmed directly that this
-- is internal storage instead, a genuinely different thing, not a
-- variation of that.
--
-- Hierarchy, confirmed directly: one folder per project, Drawings and
-- Site Photos as two sections inside each folder - not the other way
-- around.
--
-- Firm-internal only, confirmed directly - unlike the showcase design
-- this replaces, there is no platform-wide visibility here at all. Any
-- firm member can create folders and upload, confirmed directly - this
-- is shared team storage, not restricted to designer roles the way
-- upload authority works in the rest of this app.
--
-- No finalize/lock concept here, unlike material_lists or the showcase
-- design this replaces - "cloud storage" implies ongoing, editable
-- storage (add a revised drawing, add more site photos as work
-- progresses), not a curate-once-then-permanent-lock model. Any firm
-- member can also delete, matching how a shared team drive normally
-- works - this is an assumption, not something explicitly confirmed,
-- worth flagging plainly rather than guessing silently.
--
-- Checked for the same circular-RLS-reference class of bug already
-- caught once in this schema (material_lists / material_list_shop_invites):
-- project_folder_files' policies read project_folders, but
-- project_folders' own policies never read files back, so there's no
-- cycle here.
-- ============================================================================
create table if not exists project_folders (
  id uuid primary key default gen_random_uuid(),
  firm_id uuid not null references firms (id),
  created_by uuid not null references profiles (id),
  name text not null,
  -- Optional, and deliberately so - "any type of folders" means a folder
  -- never has to correspond to a project actually tracked stage-by-stage
  -- in this app.
  linked_project_id uuid references projects (id),
  created_at timestamptz not null default now()
);

alter table project_folders enable row level security;

drop policy if exists "firm members can view their own firm's folders" on project_folders;
drop policy if exists "firm members can create folders for their own firm" on project_folders;
drop policy if exists "firm members can delete their own firm's folders" on project_folders;
drop policy if exists "firm members can rename their own firm's folders" on project_folders;

create policy "firm members can view their own firm's folders"
  on project_folders for select
  to authenticated
  using (firm_id = current_user_firm_id() or current_user_is_admin());

create policy "firm members can create folders for their own firm"
  on project_folders for insert
  to authenticated
  with check (created_by = auth.uid());

create policy "firm members can delete their own firm's folders"
  on project_folders for delete
  to authenticated
  using (firm_id = current_user_firm_id() or current_user_is_admin());

create policy "firm members can rename their own firm's folders"
  on project_folders for update
  to authenticated
  using (firm_id = current_user_firm_id())
  with check (firm_id = current_user_firm_id());

-- Same "never trust the client for identity-bearing fields" principle
-- used everywhere else - firm_id is stamped from the creator's own
-- profile, not taken from client input, and gated on the same
-- active-subscription requirement every other creation path enforces.
create or replace function stamp_folder_firm_id()
returns trigger as $$
declare
  creator_firm_id uuid;
  creator_sub_status text;
begin
  select p.firm_id, f.subscription_status into creator_firm_id, creator_sub_status
  from profiles p
  left join firms f on f.id = p.firm_id
  where p.id = new.created_by;

  if creator_firm_id is null then
    raise exception 'You must belong to a firm to create a folder.';
  end if;

  if creator_sub_status is distinct from 'active' then
    raise exception 'Your firm''s subscription is not active yet.';
  end if;

  new.firm_id := creator_firm_id;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists stamp_folder_firm_id_trigger on project_folders;
create trigger stamp_folder_firm_id_trigger
  before insert on project_folders
  for each row execute function stamp_folder_firm_id();

-- ----------------------------------------------------------------------------
-- Files - drawings (pdf, and images of a drawing) and site photos
-- (images), distinguished by category. One table, not two, since access
-- rules are identical for both categories.
-- ----------------------------------------------------------------------------
create table if not exists project_folder_files (
  id uuid primary key default gen_random_uuid(),
  folder_id uuid not null references project_folders (id) on delete cascade,
  uploaded_by uuid not null references profiles (id),
  category text not null check (category in ('drawing', 'site_photo')),
  file_name text not null,
  storage_path text not null,
  file_type text not null check (file_type in ('pdf', 'image')),
  created_at timestamptz not null default now()
);

alter table project_folder_files enable row level security;

drop policy if exists "firm members can view files in their own firm's folders" on project_folder_files;
drop policy if exists "firm members can upload files to their own firm's folders" on project_folder_files;
drop policy if exists "firm members can delete files from their own firm's folders" on project_folder_files;

create policy "firm members can view files in their own firm's folders"
  on project_folder_files for select
  to authenticated
  using (
    exists (
      select 1 from project_folders f
      where f.id = folder_id and (f.firm_id = current_user_firm_id() or current_user_is_admin())
    )
  );

create policy "firm members can upload files to their own firm's folders"
  on project_folder_files for insert
  to authenticated
  with check (
    uploaded_by = auth.uid()
    and exists (
      select 1 from project_folders f where f.id = folder_id and f.firm_id = current_user_firm_id()
    )
  );

create policy "firm members can delete files from their own firm's folders"
  on project_folder_files for delete
  to authenticated
  using (
    exists (
      select 1 from project_folders f where f.id = folder_id and f.firm_id = current_user_firm_id()
    )
  );

create index if not exists idx_project_folder_files_folder_id on project_folder_files (folder_id);
create index if not exists idx_project_folders_firm_id on project_folders (firm_id);

-- ----------------------------------------------------------------------------
-- Storage
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('project-folder-files', 'project-folder-files', false, 15728640)
on conflict (id) do update set file_size_limit = 15728640;

drop policy if exists "firm members can view their own firm's stored files" on storage.objects;
drop policy if exists "firm members can upload to their own firm's folders" on storage.objects;
drop policy if exists "firm members can delete their own firm's stored files" on storage.objects;

create policy "firm members can view their own firm's stored files"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'project-folder-files'
    and exists (
      select 1 from project_folders f
      where f.id = (storage.foldername(storage.objects.name))[1]::uuid
        and (f.firm_id = current_user_firm_id() or current_user_is_admin())
    )
  );

create policy "firm members can upload to their own firm's folders"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'project-folder-files'
    and exists (
      select 1 from project_folders f
      where f.id = (storage.foldername(storage.objects.name))[1]::uuid and f.firm_id = current_user_firm_id()
    )
  );

create policy "firm members can delete their own firm's stored files"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'project-folder-files'
    and exists (
      select 1 from project_folders f
      where f.id = (storage.foldername(storage.objects.name))[1]::uuid and f.firm_id = current_user_firm_id()
    )
  );

-- ============================================================================
-- PATCH — Landscaping & Gardening: replaces the "Color & Flooring" SOON
-- placeholder in the dashboard entirely, not an addition alongside it.
--
-- Two parts, confirmed directly:
-- 1) A browsable plant/garden catalog (lib/landscaping/catalog-data.ts) -
--    static reference data with search, same pattern as Standard Heights.
--    No AI call needed for this part; the compiled research data IS the
--    answer, the same way Standard Heights doesn't need AI either.
-- 2) A selection + vendor-connection flow, confirmed directly to mirror
--    the Material Calculator's shop-owner pattern exactly: pick items,
--    finalize, invite a real vendor to quote, ADRITH never touches
--    money or inventory. Design consultation is out of scope for this
--    schema entirely - confirmed directly as a simple phone-number
--    redirect in the UI, not a feature with its own data model.
--
-- Reuses the shop_owner role rather than adding a new one - a nursery is
-- the same generic kind of external vendor as a plumbing/electrical
-- materials shop, no reason to introduce a second concept for it.
--
-- Applied the circular-RLS-reference fix from the start this time,
-- rather than discovering it the hard way again: landscaping_selections'
-- "invited vendor can view" policy uses a security-definer helper
-- function to check landscaping_vendor_invites, exactly the same fix
-- already proven for material_lists / material_list_shop_invites -
-- learned once, applied proactively here instead of re-finding the same
-- bug in a new table pair.
-- ============================================================================
create table if not exists landscaping_selections (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  created_by uuid not null references profiles (id),
  items jsonb not null default '[]'::jsonb,
  status text not null default 'draft' check (status in ('draft', 'finalized')),
  finalized_by uuid references profiles (id),
  finalized_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table landscaping_selections enable row level security;

create table if not exists landscaping_vendor_invites (
  id uuid primary key default gen_random_uuid(),
  selection_id uuid not null references landscaping_selections (id) on delete cascade,
  vendor_id uuid not null references profiles (id),
  invited_by uuid not null references profiles (id),
  created_at timestamptz not null default now(),
  unique (selection_id, vendor_id)
);

alter table landscaping_vendor_invites enable row level security;

-- Applying the fix proactively - see header note.
create or replace function is_invited_landscaping_vendor(target_selection_id uuid)
returns boolean as $$
  select exists (
    select 1 from landscaping_vendor_invites
    where selection_id = target_selection_id and vendor_id = auth.uid()
  );
$$ language sql security definer stable;

drop policy if exists "project members can view their landscaping selections" on landscaping_selections;
drop policy if exists "invited vendors can view selections shared with them" on landscaping_selections;
drop policy if exists "project members can create landscaping selections" on landscaping_selections;
drop policy if exists "creator can update their own draft selection" on landscaping_selections;

create policy "project members can view their landscaping selections"
  on landscaping_selections for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "invited vendors can view selections shared with them"
  on landscaping_selections for select
  to authenticated
  using (is_invited_landscaping_vendor(id));

create policy "project members can create landscaping selections"
  on landscaping_selections for insert
  to authenticated
  with check (created_by = auth.uid() and is_project_member(project_id));

create policy "creator can update their own draft selection"
  on landscaping_selections for update
  to authenticated
  using (created_by = auth.uid() and is_project_member(project_id))
  with check (created_by = auth.uid());

create or replace function enforce_landscaping_selection_lock()
returns trigger as $$
begin
  if old.status = 'finalized' then
    raise exception 'This selection is finalized and permanently locked. Create a new selection for any change.';
  end if;
  new.updated_at := now();
  return new;
end;
$$ language plpgsql;

drop trigger if exists enforce_landscaping_selection_lock_trigger on landscaping_selections;
create trigger enforce_landscaping_selection_lock_trigger
  before update on landscaping_selections
  for each row execute function enforce_landscaping_selection_lock();

drop policy if exists "project members can view invites on their selections" on landscaping_vendor_invites;
drop policy if exists "vendors can view their own invites" on landscaping_vendor_invites;
drop policy if exists "selection creator can invite a vendor to a finalized selection" on landscaping_vendor_invites;

create policy "project members can view invites on their selections"
  on landscaping_vendor_invites for select
  to authenticated
  using (
    exists (select 1 from landscaping_selections s where s.id = selection_id and is_project_member(s.project_id))
  );

create policy "vendors can view their own invites"
  on landscaping_vendor_invites for select
  to authenticated
  using (vendor_id = auth.uid());

create policy "selection creator can invite a vendor to a finalized selection"
  on landscaping_vendor_invites for insert
  to authenticated
  with check (
    invited_by = auth.uid()
    and exists (
      select 1 from landscaping_selections s
      where s.id = selection_id and s.created_by = auth.uid() and s.status = 'finalized'
    )
  );

-- ----------------------------------------------------------------------------
-- Quotations - immutable once submitted, same principle as
-- material_list_quotations: a real record of what was quoted and when.
-- ADRITH never calculates or verifies the vendor's price.
-- ----------------------------------------------------------------------------
create table if not exists landscaping_quotations (
  id uuid primary key default gen_random_uuid(),
  selection_id uuid not null references landscaping_selections (id) on delete cascade,
  vendor_id uuid not null references profiles (id),
  quote_details text not null,
  created_at timestamptz not null default now()
);

alter table landscaping_quotations enable row level security;

drop policy if exists "project members can view quotations on their selections" on landscaping_quotations;
drop policy if exists "a vendor can view their own submitted quotations" on landscaping_quotations;
drop policy if exists "invited vendors can submit a quotation" on landscaping_quotations;

create policy "project members can view quotations on their selections"
  on landscaping_quotations for select
  to authenticated
  using (
    exists (select 1 from landscaping_selections s where s.id = selection_id and is_project_member(s.project_id))
  );

create policy "a vendor can view their own submitted quotations"
  on landscaping_quotations for select
  to authenticated
  using (vendor_id = auth.uid());

create policy "invited vendors can submit a quotation"
  on landscaping_quotations for insert
  to authenticated
  with check (vendor_id = auth.uid() and is_invited_landscaping_vendor(selection_id));

create index if not exists idx_landscaping_selections_project_id on landscaping_selections (project_id);
create index if not exists idx_landscaping_vendor_invites_selection_id on landscaping_vendor_invites (selection_id);
create index if not exists idx_landscaping_quotations_selection_id on landscaping_quotations (selection_id);

-- ============================================================================
-- HOMECARE: RCC MATERIALS SUPPLY (first of four planned HomeCare bases -
-- Civil Material Supply, Finishing Material Supply, Construction Labour
-- Services, Finished House Services still to come)
--
-- Marketplace-commission model, but payment is admin-mediated for now:
-- the customer pays the full listed price straight to the platform owner
-- inside the app (once a gateway is wired in); the owner separately pays
-- whichever vendor fulfilled the order, outside the app. No vendor
-- accounts and no payment gateway yet - both deliberately deferred.
-- Vendor coordination happens by phone/WhatsApp, outside the app.
--
-- Status lifecycle for rcc_material_orders:
--   placed          - customer submitted the order, quantities as they typed them
--   adjusted        - admin confirmed with the vendor but changed a quantity;
--                     customer must explicitly review and approve before paying
--   awaiting_payment - ready to pay: reached directly from 'placed' if admin
--                      confirmed with no changes (nothing to approve), or from
--                      'adjusted' once the customer approves
--   paid            - marked by the admin for now (no gateway yet - real
--                      payment happens outside the app in the meantime, e.g.
--                      UPI/bank transfer, and gets recorded here manually)
--   complete        - delivered, closed out
--   cancelled       - stopped at any point
-- ============================================================================

create table rcc_materials (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  category text not null check (category in ('rcc_work', 'steel_work', 'brick_work', 'plastering')),
  unit text not null,
  customer_price numeric(10, 2) not null check (customer_price >= 0),
  vendor_payout numeric(10, 2) not null check (vendor_payout >= 0),
  is_active boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table rcc_materials enable row level security;

drop policy if exists "anyone logged in can view active materials" on rcc_materials;
drop policy if exists "only admin can add materials" on rcc_materials;
drop policy if exists "only admin can edit materials" on rcc_materials;
drop policy if exists "only admin can remove materials" on rcc_materials;

-- Admin sees inactive/retired materials too (to be able to re-enable them);
-- everyone else only ever sees what's currently orderable.
create policy "anyone logged in can view active materials"
  on rcc_materials for select
  to authenticated
  using (is_active or current_user_is_admin());

create policy "only admin can add materials"
  on rcc_materials for insert
  to authenticated
  with check (current_user_is_admin());

create policy "only admin can edit materials"
  on rcc_materials for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

create policy "only admin can remove materials"
  on rcc_materials for delete
  to authenticated
  using (current_user_is_admin());


create table rcc_material_orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  project_name text not null,
  delivery_address text not null,
  status text not null default 'placed' check (
    status in ('placed', 'adjusted', 'awaiting_payment', 'paid', 'complete', 'cancelled')
  ),
  admin_note text,
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  paid_at timestamptz,
  completed_at timestamptz
);

alter table rcc_material_orders enable row level security;

drop policy if exists "users can view their own orders" on rcc_material_orders;
drop policy if exists "users can create their own orders" on rcc_material_orders;
drop policy if exists "users can approve their own adjusted order" on rcc_material_orders;
drop policy if exists "only admin can update order status and notes" on rcc_material_orders;
drop policy if exists "only admin can cancel any order" on rcc_material_orders;

create policy "users can view their own orders"
  on rcc_material_orders for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can create their own orders"
  on rcc_material_orders for insert
  to authenticated
  with check (user_id = auth.uid() and status = 'placed');

-- The one thing a customer can do to their own order without being admin:
-- approve an adjustment so it becomes payable. Everything else about an
-- order's status is an admin action, via the broader policy right below.
create policy "users can approve their own adjusted order"
  on rcc_material_orders for update
  to authenticated
  using (user_id = auth.uid() and status = 'adjusted')
  with check (user_id = auth.uid() and status = 'awaiting_payment');

create policy "only admin can update order status and notes"
  on rcc_material_orders for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());


create table rcc_material_order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references rcc_material_orders (id) on delete cascade,
  material_id uuid not null references rcc_materials (id),
  material_name text not null,
  unit text not null,
  quantity_requested numeric(10, 2) not null check (quantity_requested > 0),
  quantity_confirmed numeric(10, 2),
  unit_customer_price numeric(10, 2) not null,
  unit_vendor_payout numeric(10, 2) not null
);

alter table rcc_material_order_items enable row level security;

drop policy if exists "users can view their own order items" on rcc_material_order_items;
drop policy if exists "users can add items to their own new order" on rcc_material_order_items;
drop policy if exists "only admin can adjust order item quantities" on rcc_material_order_items;

create policy "users can view their own order items"
  on rcc_material_order_items for select
  to authenticated
  using (
    exists (
      select 1 from rcc_material_orders o
      where o.id = order_id and (o.user_id = auth.uid() or current_user_is_admin())
    )
  );

create policy "users can add items to their own new order"
  on rcc_material_order_items for insert
  to authenticated
  with check (
    exists (select 1 from rcc_material_orders o where o.id = order_id and o.user_id = auth.uid() and o.status = 'placed')
  );

create policy "only admin can adjust order item quantities"
  on rcc_material_order_items for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

create index if not exists idx_rcc_material_orders_user_id on rcc_material_orders (user_id);
create index if not exists idx_rcc_material_order_items_order_id on rcc_material_order_items (order_id);

-- SECURITY FIX: the insert policy above only checks the order belongs to
-- the user and is still 'placed' - it never verified that
-- unit_customer_price/unit_vendor_payout/material_name/unit actually
-- match the real catalog row for material_id. Found during a follow-up
-- security review: a technical user could tamper with the client-side
-- insert to submit an arbitrarily low price, and unless the admin
-- manually cross-checked every line item's price during confirmation
-- (confirmAsIs/confirmWithChanges only touch quantity_confirmed, never
-- re-verify price), a manipulated order could reach payment at the
-- wrong price. This trigger makes that impossible: it looks up the
-- real, current catalog values by material_id and overwrites whatever
-- the client sent, on every insert, no exceptions.
create or replace function enforce_rcc_order_item_pricing()
returns trigger as $$
begin
  select name, unit, customer_price, vendor_payout
  into new.material_name, new.unit, new.unit_customer_price, new.unit_vendor_payout
  from rcc_materials
  where id = new.material_id;

  if not found then
    raise exception 'Material % does not exist or is no longer active', new.material_id;
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_rcc_order_item_pricing_trigger on rcc_material_order_items;
create trigger enforce_rcc_order_item_pricing_trigger
  before insert on rcc_material_order_items
  for each row execute function enforce_rcc_order_item_pricing();
create index if not exists idx_rcc_materials_category on rcc_materials (category);

-- ----------------------------------------------------------------------------
-- Seed data: the finalized material list. Prices below are placeholders,
-- not researched market rates - Abhinandan sets and maintains the real
-- customer_price / vendor_payout for every item via the admin catalog
-- page. Safe to re-run: on conflict does nothing, so re-running this after
-- prices have been edited in the app won't silently reset them.
-- ----------------------------------------------------------------------------
insert into rcc_materials (name, category, unit, customer_price, vendor_payout, sort_order) values
  ('Cement (OPC 53 Grade)', 'rcc_work', 'bag', 380, 360, 10),
  ('Sand (River/M-Sand)', 'rcc_work', 'cft', 65, 58, 20),
  ('Gelly (Aggregate 20mm)', 'rcc_work', 'cft', 55, 48, 30),
  ('TMT Steel 8mm', 'rcc_work', 'rod', 450, 420, 40),
  ('TMT Steel 10mm', 'rcc_work', 'rod', 700, 655, 41),
  ('TMT Steel 12mm', 'rcc_work', 'rod', 1000, 935, 42),
  ('TMT Steel 16mm', 'rcc_work', 'rod', 1780, 1665, 43),
  ('TMT Steel 20mm', 'rcc_work', 'rod', 2780, 2600, 44),
  ('TMT Steel 25mm', 'rcc_work', 'rod', 4340, 4060, 45),
  ('Binding Wire', 'rcc_work', 'kg', 75, 68, 50),
  ('Cover Blocks / Spacers', 'rcc_work', 'nos', 2, 1.6, 60),
  ('Chairs (Rebar Support)', 'rcc_work', 'nos', 8, 7, 70),
  ('Nails', 'rcc_work', 'kg', 90, 82, 80),
  ('Curing Compound', 'rcc_work', 'litre', 140, 125, 90),
  ('Concrete Admixture (Plasticizer)', 'rcc_work', 'litre', 180, 160, 100),
  ('Polythene Sheet', 'rcc_work', 'roll', 850, 770, 110),
  ('Shuttering Oil / De-bonding Compound', 'rcc_work', 'litre', 95, 85, 120),

  ('Burnt Bricks', 'brick_work', 'nos', 9, 8, 10),
  ('Cement Solid Blocks', 'brick_work', 'nos', 42, 38, 20),
  ('Cement Hollow Blocks', 'brick_work', 'nos', 38, 34, 30),
  ('Light-Weight Blocks (AAC)', 'brick_work', 'nos', 68, 62, 40),

  ('Chicken Mesh / Wire Mesh', 'plastering', 'roll', 950, 860, 10),
  ('Sponge Float', 'plastering', 'nos', 90, 80, 20),
  ('Corner Beads', 'plastering', 'nos', 35, 30, 30),
  ('Waterproofing Compound', 'plastering', 'litre', 210, 190, 40),
  ('Bonding Agent (SBR)', 'plastering', 'litre', 260, 235, 50)
on conflict (name) do nothing;

-- ============================================================================
-- HOMECARE: FINISHING MATERIAL SUPPLY (second of four planned HomeCare
-- bases). Same structure and RLS pattern as rcc_materials/rcc_material_
-- orders/rcc_material_order_items - separate tables rather than shared
-- ones, since the category sets and reporting needs are genuinely
-- different, not because the underlying logic differs. Same deferred-
-- payment, no-vendor-login, admin-mediated design as RCC Materials.
-- ============================================================================

create table finishing_materials (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  category text not null check (
    category in ('paints_finishes', 'doors_windows_wood_hardware', 'glass_glazing', 'tiles_flooring', 'stainless_steel', 'plumbing_electrical_fixtures')
  ),
  unit text not null,
  customer_price numeric(10, 2) not null check (customer_price >= 0),
  vendor_payout numeric(10, 2) not null check (vendor_payout >= 0),
  is_active boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table finishing_materials enable row level security;

drop policy if exists "anyone logged in can view active finishing materials" on finishing_materials;
drop policy if exists "only admin can add finishing materials" on finishing_materials;
drop policy if exists "only admin can edit finishing materials" on finishing_materials;
drop policy if exists "only admin can remove finishing materials" on finishing_materials;

create policy "anyone logged in can view active finishing materials"
  on finishing_materials for select
  to authenticated
  using (is_active or current_user_is_admin());

create policy "only admin can add finishing materials"
  on finishing_materials for insert
  to authenticated
  with check (current_user_is_admin());

create policy "only admin can edit finishing materials"
  on finishing_materials for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

create policy "only admin can remove finishing materials"
  on finishing_materials for delete
  to authenticated
  using (current_user_is_admin());


create table finishing_material_orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  project_name text not null,
  delivery_address text not null,
  status text not null default 'placed' check (
    status in ('placed', 'adjusted', 'awaiting_payment', 'paid', 'complete', 'cancelled')
  ),
  admin_note text,
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  paid_at timestamptz,
  completed_at timestamptz
);

alter table finishing_material_orders enable row level security;

drop policy if exists "users can view their own finishing orders" on finishing_material_orders;
drop policy if exists "users can create their own finishing orders" on finishing_material_orders;
drop policy if exists "users can approve their own adjusted finishing order" on finishing_material_orders;
drop policy if exists "only admin can update finishing order status and notes" on finishing_material_orders;

create policy "users can view their own finishing orders"
  on finishing_material_orders for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can create their own finishing orders"
  on finishing_material_orders for insert
  to authenticated
  with check (user_id = auth.uid() and status = 'placed');

create policy "users can approve their own adjusted finishing order"
  on finishing_material_orders for update
  to authenticated
  using (user_id = auth.uid() and status = 'adjusted')
  with check (user_id = auth.uid() and status = 'awaiting_payment');

create policy "only admin can update finishing order status and notes"
  on finishing_material_orders for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());


create table finishing_material_order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references finishing_material_orders (id) on delete cascade,
  material_id uuid not null references finishing_materials (id),
  material_name text not null,
  unit text not null,
  quantity_requested numeric(10, 2) not null check (quantity_requested > 0),
  quantity_confirmed numeric(10, 2),
  unit_customer_price numeric(10, 2) not null,
  unit_vendor_payout numeric(10, 2) not null
);

alter table finishing_material_order_items enable row level security;

drop policy if exists "users can view their own finishing order items" on finishing_material_order_items;
drop policy if exists "users can add items to their own new finishing order" on finishing_material_order_items;
drop policy if exists "only admin can adjust finishing order item quantities" on finishing_material_order_items;

create policy "users can view their own finishing order items"
  on finishing_material_order_items for select
  to authenticated
  using (
    exists (
      select 1 from finishing_material_orders o
      where o.id = order_id and (o.user_id = auth.uid() or current_user_is_admin())
    )
  );

create policy "users can add items to their own new finishing order"
  on finishing_material_order_items for insert
  to authenticated
  with check (
    exists (select 1 from finishing_material_orders o where o.id = order_id and o.user_id = auth.uid() and o.status = 'placed')
  );

create policy "only admin can adjust finishing order item quantities"
  on finishing_material_order_items for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

create index if not exists idx_finishing_material_orders_user_id on finishing_material_orders (user_id);
create index if not exists idx_finishing_material_order_items_order_id on finishing_material_order_items (order_id);

-- SECURITY FIX: same issue and same fix as rcc_material_order_items -
-- see the comment there for the full explanation. This table has the
-- identical gap since it was built from the same pattern.
create or replace function enforce_finishing_order_item_pricing()
returns trigger as $$
begin
  select name, unit, customer_price, vendor_payout
  into new.material_name, new.unit, new.unit_customer_price, new.unit_vendor_payout
  from finishing_materials
  where id = new.material_id;

  if not found then
    raise exception 'Material % does not exist or is no longer active', new.material_id;
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_finishing_order_item_pricing_trigger on finishing_material_order_items;
create trigger enforce_finishing_order_item_pricing_trigger
  before insert on finishing_material_order_items
  for each row execute function enforce_finishing_order_item_pricing();
create index if not exists idx_finishing_materials_category on finishing_materials (category);

-- ----------------------------------------------------------------------------
-- Seed data: the finalized Finishing Materials catalog. Prices are
-- placeholders, not researched market rates - set and maintained via the
-- admin catalog page, same as RCC Materials. Idempotent via the unique
-- constraint on name.
-- ----------------------------------------------------------------------------
insert into finishing_materials (name, category, unit, customer_price, vendor_payout, sort_order) values
  -- Paints & Finishes
  ('Asian Paints Tractor Emulsion', 'paints_finishes', 'litre', 210, 190, 10),
  ('Asian Paints Premium Emulsion', 'paints_finishes', 'litre', 280, 255, 20),
  ('Asian Paints Royale Luxury Emulsion', 'paints_finishes', 'litre', 420, 385, 30),
  ('Asian Paints Royale Matt Emulsion', 'paints_finishes', 'litre', 440, 400, 40),
  ('Asian Paints Ace Exterior Emulsion', 'paints_finishes', 'litre', 260, 235, 50),
  ('Asian Paints Apex Exterior Emulsion', 'paints_finishes', 'litre', 340, 310, 60),
  ('Asian Paints Apex Ultima Protek', 'paints_finishes', 'litre', 480, 440, 70),
  ('Asian Paints Trucare Wall Primer', 'paints_finishes', 'litre', 175, 158, 80),
  ('Asian Paints Trucare Wall Putty', 'paints_finishes', 'kg', 42, 38, 90),
  ('Asian Paints Apcolite Premium Enamel', 'paints_finishes', 'litre', 380, 345, 100),
  ('Berger Bison Acrylic Emulsion', 'paints_finishes', 'litre', 195, 176, 110),
  ('Berger Rangoli Total Care Emulsion', 'paints_finishes', 'litre', 260, 235, 120),
  ('Berger Silk Luxury Emulsion', 'paints_finishes', 'litre', 400, 365, 130),
  ('Berger WeatherCoat Long Life', 'paints_finishes', 'litre', 320, 292, 140),
  ('Berger WeatherCoat All Guard', 'paints_finishes', 'litre', 360, 328, 150),
  ('Berger Wall Putty', 'paints_finishes', 'kg', 40, 36, 160),
  ('Berger Dampstop Advanced', 'paints_finishes', 'litre', 290, 264, 170),

  -- Doors, Windows, Wood & Hardware
  ('Teak Wood - 4"x2.5" Section', 'doors_windows_wood_hardware', 'cft', 3400, 3150, 10),
  ('Teak Wood - 5"x2.5" Section', 'doors_windows_wood_hardware', 'cft', 3400, 3150, 20),
  ('Sal Wood - 4"x2.5" Section', 'doors_windows_wood_hardware', 'cft', 1450, 1330, 30),
  ('Sal Wood - 5"x2.5" Section', 'doors_windows_wood_hardware', 'cft', 1450, 1330, 40),
  ('Meranti Wood - 4"x2.5" Section', 'doors_windows_wood_hardware', 'cft', 1100, 1010, 50),
  ('Flush Door Shutter (32mm)', 'doors_windows_wood_hardware', 'nos', 2800, 2560, 60),
  ('Panel Door Shutter (35mm)', 'doors_windows_wood_hardware', 'nos', 4200, 3850, 70),
  ('Butt Hinges (4 inch)', 'doors_windows_wood_hardware', 'nos', 55, 48, 80),
  ('Mortise Lock Set', 'doors_windows_wood_hardware', 'nos', 950, 870, 90),
  ('Door Handle (Main Door)', 'doors_windows_wood_hardware', 'nos', 650, 590, 100),
  ('Tower Bolt', 'doors_windows_wood_hardware', 'nos', 85, 75, 110),
  ('Door Closer (Hydraulic)', 'doors_windows_wood_hardware', 'nos', 1200, 1100, 120),
  ('Kick Plate', 'doors_windows_wood_hardware', 'nos', 220, 195, 130),
  ('Casement Window Friction Hinge', 'doors_windows_wood_hardware', 'nos', 180, 160, 140),
  ('Window Sash Lock', 'doors_windows_wood_hardware', 'nos', 140, 125, 150),

  -- Glass & Glazing
  ('Plain Float Glass (5mm)', 'glass_glazing', 'sqft', 90, 80, 10),
  ('Sun Ban Solar Control Glass', 'glass_glazing', 'sqft', 220, 200, 20),
  ('Laminated Glass', 'glass_glazing', 'sqft', 260, 235, 30),
  ('DGU (Double Glazed Unit)', 'glass_glazing', 'sqft', 480, 440, 40),
  ('Toughened Glass (10mm)', 'glass_glazing', 'sqft', 210, 190, 50),
  ('Glazing Beads', 'glass_glazing', 'rft', 25, 22, 60),
  ('Silicone Sealant', 'glass_glazing', 'nos', 320, 290, 70),
  ('Glass Clamps / Patch Fittings', 'glass_glazing', 'nos', 180, 160, 80),

  -- Tiles & Flooring
  ('Ceramic Floor Tile', 'tiles_flooring', 'sqft', 45, 40, 10),
  ('Vitrified Floor Tile', 'tiles_flooring', 'sqft', 75, 68, 20),
  ('Wall Tile', 'tiles_flooring', 'sqft', 55, 49, 30),
  ('Tile Adhesive', 'tiles_flooring', 'kg', 18, 16, 40),
  ('Cement Grout', 'tiles_flooring', 'kg', 35, 31, 50),
  ('Epoxy Grout', 'tiles_flooring', 'kg', 120, 108, 60),
  ('Tile Spacers', 'tiles_flooring', 'nos', 2, 1.6, 70),
  ('Tile Leveling Clips', 'tiles_flooring', 'nos', 4, 3.4, 80),
  ('Natural Stone Sealer', 'tiles_flooring', 'litre', 380, 345, 90),

  -- Stainless Steel
  ('SS Railing Pipe (2 inch)', 'stainless_steel', 'rft', 320, 290, 10),
  ('SS Balusters', 'stainless_steel', 'nos', 450, 410, 20),
  ('SS Sheet (304 Grade)', 'stainless_steel', 'sqft', 280, 255, 30),
  ('SS Welding Rod', 'stainless_steel', 'kg', 850, 780, 40),

  -- Plumbing & Electrical Fixtures
  ('Wash Basin', 'plumbing_electrical_fixtures', 'nos', 2200, 2000, 10),
  ('Water Closet (WC)', 'plumbing_electrical_fixtures', 'nos', 5500, 5050, 20),
  ('Health Faucet', 'plumbing_electrical_fixtures', 'nos', 650, 590, 30),
  ('Shower Set', 'plumbing_electrical_fixtures', 'nos', 3200, 2950, 40),
  ('CP Angle Valve', 'plumbing_electrical_fixtures', 'nos', 320, 290, 50),
  ('CP Bib Cock', 'plumbing_electrical_fixtures', 'nos', 380, 345, 60),
  ('Modular Switch', 'plumbing_electrical_fixtures', 'nos', 45, 40, 70),
  ('Modular Socket', 'plumbing_electrical_fixtures', 'nos', 65, 58, 80),
  ('MCB', 'plumbing_electrical_fixtures', 'nos', 180, 162, 90),
  ('Distribution Board (8-way)', 'plumbing_electrical_fixtures', 'nos', 1400, 1280, 100),
  ('LED Light Fixture', 'plumbing_electrical_fixtures', 'nos', 850, 775, 110),
  ('Ceiling Fan', 'plumbing_electrical_fixtures', 'nos', 2400, 2200, 120)
on conflict (name) do nothing;

-- ============================================================================
-- HOMECARE: FINISHED HOUSE SERVICES (third and final planned HomeCare base
-- - Construction Labour Services was dropped from the roadmap entirely).
--
-- Genuinely simpler data shape than either materials base: no catalog, no
-- fixed pricing, no line items. Every request gets its own one-off quote
-- after Abhinandan actually looks at what's needed, so this is one table,
-- not three - there's no "order + line items" structure because there's
-- nothing to itemize.
--
-- Status lifecycle:
--   enquired         - customer described the issue, no price yet
--   quoted           - admin reviewed and set a price (and optionally a
--                      schedule) - customer hasn't agreed yet
--   awaiting_payment - customer approved the quote (this one action both
--                      confirms and unlocks payment - no separate approve-
--                      then-pay split, unlike materials' adjustment flow)
--   paid             - marked by the admin for now, no gateway yet, same
--                      as both materials bases
--   complete         - closed out with a text completion report (no
--                      photos - explicitly decided against)
--   cancelled        - stopped at any point (declined quote, etc.)
-- ============================================================================

create table finished_house_service_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  service_type text not null check (
    service_type in ('plumbing', 'electrical', 'waterproofing', 'painting', 'masonry_plaster', 'carpentry', 'pest_control', 'deep_cleaning')
  ),
  description text not null,
  property_address text not null,
  status text not null default 'enquired' check (
    status in ('enquired', 'quoted', 'awaiting_payment', 'paid', 'complete', 'cancelled')
  ),
  quoted_price numeric(10, 2),
  scheduled_date timestamptz,
  admin_note text,
  completion_report text,
  created_at timestamptz not null default now(),
  quoted_at timestamptz,
  paid_at timestamptz,
  completed_at timestamptz
);

alter table finished_house_service_requests enable row level security;

drop policy if exists "users can view their own service requests" on finished_house_service_requests;
drop policy if exists "users can create their own service requests" on finished_house_service_requests;
drop policy if exists "users can approve their own quoted service request" on finished_house_service_requests;
drop policy if exists "only admin can quote and update service requests" on finished_house_service_requests;

create policy "users can view their own service requests"
  on finished_house_service_requests for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can create their own service requests"
  on finished_house_service_requests for insert
  to authenticated
  with check (
    user_id = auth.uid() and status = 'enquired'
    and quoted_price is null and scheduled_date is null and admin_note is null and completion_report is null
  );

-- The one thing a customer can do without being admin: approve a quote,
-- which both confirms the work and reveals payment - no separate steps.
create policy "users can approve their own quoted service request"
  on finished_house_service_requests for update
  to authenticated
  using (user_id = auth.uid() and status = 'quoted')
  with check (user_id = auth.uid() and status = 'awaiting_payment');

create policy "only admin can quote and update service requests"
  on finished_house_service_requests for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());

create index if not exists idx_finished_house_service_requests_user_id on finished_house_service_requests (user_id);

-- ============================================================================
-- ADRITH DESIGN STUDIO - a pure enquiry-and-delivery platform, not a
-- generative tool. The app creates nothing here: a user books one of four
-- independent categories (Concept Plan, 3D Designs, Civil Execution
-- Drawings, Finishing Execution Drawings), Abhinandan or the Adrith team
-- does the real design work entirely outside the app, then uploads the
-- finished PDFs/images against that booking. Open to any subscribed user,
-- not scoped to Adrith's own clients only.
--
-- Pricing deliberately not modeled yet - the pattern hasn't been decided.
-- No payment flow in this version; add once pricing is settled.
-- ============================================================================

create table design_studio_bookings (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  category text not null check (
    category in ('concept_plan', 'three_d_designs', 'civil_execution_drawings', 'finishing_execution_drawings')
  ),
  -- Category-specific structured fields (plot size, floors, style, etc. -
  -- each category has a genuinely different field set, so this is JSONB
  -- rather than a wide table of mostly-null columns). description stays
  -- as a general free-text "anything else" note, no longer the only
  -- thing collected at booking time.
  details jsonb not null default '{}'::jsonb,
  description text not null,
  status text not null default 'booked' check (status in ('booked', 'in_progress', 'delivered', 'cancelled')),
  admin_note text,
  created_at timestamptz not null default now(),
  delivered_at timestamptz
);

alter table design_studio_bookings enable row level security;

drop policy if exists "users can view their own design studio bookings" on design_studio_bookings;
drop policy if exists "users can create their own design studio bookings" on design_studio_bookings;
drop policy if exists "only admin can update design studio bookings" on design_studio_bookings;

create policy "users can view their own design studio bookings"
  on design_studio_bookings for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can create their own design studio bookings"
  on design_studio_bookings for insert
  to authenticated
  with check (user_id = auth.uid() and status = 'booked');

create policy "only admin can update design studio bookings"
  on design_studio_bookings for update
  to authenticated
  using (current_user_is_admin())
  with check (current_user_is_admin());


create table design_studio_deliverables (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references design_studio_bookings (id) on delete cascade,
  storage_path text not null,
  file_name text not null,
  uploaded_at timestamptz not null default now()
);

alter table design_studio_deliverables enable row level security;

drop policy if exists "users can view deliverables for their own bookings" on design_studio_deliverables;
drop policy if exists "only admin can add deliverables" on design_studio_deliverables;

create policy "users can view deliverables for their own bookings"
  on design_studio_deliverables for select
  to authenticated
  using (
    exists (
      select 1 from design_studio_bookings b
      where b.id = booking_id and (b.user_id = auth.uid() or current_user_is_admin())
    )
  );

create policy "only admin can add deliverables"
  on design_studio_deliverables for insert
  to authenticated
  with check (current_user_is_admin());

create index if not exists idx_design_studio_bookings_user_id on design_studio_bookings (user_id);
create index if not exists idx_design_studio_deliverables_booking_id on design_studio_deliverables (booking_id);

-- ----------------------------------------------------------------------------
-- Storage bucket for the finished deliverable files. Private - access goes
-- through the same booking-ownership check as the table itself, not a
-- guessable public URL. Path convention: {booking_id}/{uuid}.{ext}
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('design-studio-files', 'design-studio-files', false, 15728640, array['application/pdf', 'image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set file_size_limit = 15728640, allowed_mime_types = array['application/pdf', 'image/jpeg', 'image/png', 'image/webp'];

drop policy if exists "booking owner or admin can view design studio files" on storage.objects;
drop policy if exists "only admin can upload design studio files" on storage.objects;

create policy "booking owner or admin can view design studio files"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'design-studio-files'
    and (
      exists (
        select 1 from design_studio_bookings b
        where b.id::text = (storage.foldername(name))[1] and b.user_id = auth.uid()
      )
      or current_user_is_admin()
    )
  );

create policy "only admin can upload design studio files"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'design-studio-files' and current_user_is_admin());


-- ============================================================================
-- NRI TRUST REPORTS - a new top-level tool. Reads existing project data
-- (checklist_stages, checkpoints, checkpoint_evidence - all already built
-- for Civil & RCC) and has Claude generate a clear, honest, client-facing
-- progress narrative from it. No new construction-tracking data is
-- created here - this is purely a translation/reporting layer on top of
-- what Civil & RCC already records.
--
-- Deliberately on-demand for v1, not an automated weekly schedule - that
-- needs background job infrastructure (a real, separate undertaking).
-- Any project member can generate a report for their own project, not
-- just the admin - the whole point is a client (an NRI or anyone else)
-- checking in on their own schedule, not waiting for Abhinandan to send
-- one.
-- ============================================================================

create table trust_reports (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  generated_by uuid not null references profiles (id),
  status text not null default 'pending' check (status in ('pending', 'done')),
  report_text text,
  created_at timestamptz not null default now()
);

alter table trust_reports enable row level security;

drop policy if exists "project members can view trust reports" on trust_reports;
drop policy if exists "project members can generate trust reports" on trust_reports;

create policy "project members can view trust reports"
  on trust_reports for select
  to authenticated
  using (is_project_member(project_id) or current_user_is_admin());

create policy "project members can generate trust reports"
  on trust_reports for insert
  to authenticated
  with check (generated_by = auth.uid() and is_project_member(project_id) and status = 'pending' and report_text is null);

drop policy if exists "generating user can complete or release their own pending report" on trust_reports;
create policy "generating user can complete or release their own pending report"
  on trust_reports for update
  to authenticated
  using (generated_by = auth.uid() and status = 'pending')
  with check (generated_by = auth.uid());

drop policy if exists "generating user can release their own pending report" on trust_reports;
create policy "generating user can release their own pending report"
  on trust_reports for delete
  to authenticated
  using (generated_by = auth.uid() and status = 'pending');

create index if not exists idx_trust_reports_project_id on trust_reports (project_id);

-- ----------------------------------------------------------------------------
-- Rate limit: same advisory-locked pattern already proven for Ask Vastu
-- and the material-analysis routes. Scoped per project, not per user -
-- multiple project members generating reports for the SAME project
-- should share one daily limit, since they're all asking about the same
-- underlying construction data, which doesn't change meaningfully more
-- than once a day anyway.
-- ----------------------------------------------------------------------------
create or replace function enforce_trust_report_limit()
returns trigger as $$
declare
  todays_count int;
begin
  perform pg_advisory_xact_lock(hashtext(new.project_id::text || ':trust_report'));

  select count(*) into todays_count
  from trust_reports
  where project_id = new.project_id
    and created_at >= date_trunc('day', now());

  if todays_count >= 2 then
    raise exception 'A trust report was already generated for this project today - construction status will not have changed enough for another one yet';
  end if;

  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists enforce_trust_report_limit_trigger on trust_reports;
create trigger enforce_trust_report_limit_trigger
  before insert on trust_reports
  for each row execute function enforce_trust_report_limit();

-- ============================================================================
-- PUBLIC SHARE LINKS - shared infrastructure for "anyone with this link can
-- view this, no account needed." Used by both Trust Reports and Completed
-- Projects. The link table itself is never readable by anon directly - all
-- anonymous access goes through security-definer functions that check the
-- token first and return only what that specific token unlocks. Revoking
-- a link is just setting revoked_at; the function checks that on every call.
-- ============================================================================

create table public_share_links (
  id uuid primary key default gen_random_uuid(),
  resource_type text not null check (resource_type in ('trust_reports', 'completed_project_folder')),
  resource_id uuid not null,
  token text not null unique default replace(encode(gen_random_bytes(24), 'base64'), '/', '_'),
  created_by uuid not null references profiles (id),
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);

alter table public_share_links enable row level security;

drop policy if exists "creator or admin can view their share links" on public_share_links;
drop policy if exists "authorized users can create share links" on public_share_links;
drop policy if exists "creator or admin can revoke share links" on public_share_links;

create policy "creator or admin can view their share links"
  on public_share_links for select
  to authenticated
  using (created_by = auth.uid() or current_user_is_admin());

-- The insert itself still checks real access to the underlying resource -
-- creating a link for a trust_reports project you're not a member of, or
-- a folder your firm doesn't own, is blocked here, not just at read time.
create policy "authorized users can create share links"
  on public_share_links for insert
  to authenticated
  with check (
    created_by = auth.uid()
    and (
      (resource_type = 'trust_reports' and is_project_member(resource_id))
      or (resource_type = 'completed_project_folder' and exists (
        select 1 from project_folders f where f.id = resource_id and f.firm_id = current_user_firm_id()
      ))
      or current_user_is_admin()
    )
  );

create policy "creator or admin can revoke share links"
  on public_share_links for update
  to authenticated
  using (created_by = auth.uid() or current_user_is_admin())
  with check (created_by = auth.uid() or current_user_is_admin());

create index if not exists idx_public_share_links_token on public_share_links (token);

-- ----------------------------------------------------------------------------
-- Trust Reports sharing: pure text/database data, so this can be fully
-- self-contained in SQL - no file access needed, so no new secret key
-- needed either. security definer means this function runs with elevated
-- privilege for its own internal lookup, same technique already used by
-- is_project_member() and every other helper function in this schema -
-- anon is granted execute on the function itself, never on the underlying
-- tables directly.
-- ----------------------------------------------------------------------------
create or replace function get_shared_trust_reports(share_token text)
returns table(project_name text, project_location text, report_text text, generated_at timestamptz) as $$
  select p.name, p.location, tr.report_text, tr.created_at
  from public_share_links psl
  join projects p on p.id = psl.resource_id
  join trust_reports tr on tr.project_id = psl.resource_id and tr.status = 'done'
  where psl.token = share_token
    and psl.resource_type = 'trust_reports'
    and psl.revoked_at is null
  order by tr.created_at desc;
$$ language sql security definer stable;

grant execute on function get_shared_trust_reports(text) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- Completed Projects sharing: file metadata can be looked up the same way,
-- but the actual files still need a signed URL to view, which is a Storage
-- API operation, not something a SQL function can do - that part is
-- handled server-side in the app (see app/api/share/completed-project/
-- [token]/route.ts), using the service role key specifically because RLS
-- has no clean way to gate "a signed URL request carrying a token" the way
-- it can gate a plain table SELECT. This function only returns metadata
-- (names, categories) - never the actual file bytes or a working URL.
-- ----------------------------------------------------------------------------
create or replace function get_shared_completed_project_files(share_token text)
returns table(folder_name text, file_id uuid, file_name text, category text, file_type text, storage_path text) as $$
  select f.name, pff.id, pff.file_name, pff.category, pff.file_type, pff.storage_path
  from public_share_links psl
  join project_folders f on f.id = psl.resource_id
  join project_folder_files pff on pff.folder_id = psl.resource_id
  where psl.token = share_token
    and psl.resource_type = 'completed_project_folder'
    and psl.revoked_at is null
  order by pff.created_at;
$$ language sql security definer stable;

grant execute on function get_shared_completed_project_files(text) to anon, authenticated;

-- ============================================================================
-- SECURITY REVIEW #4 (folded from patch-security-review-4.sql).
-- NOTE: patch-trust-reports-lockdown.sql is deliberately NOT folded in - it must
-- only be applied after SUPABASE_SERVICE_ROLE_KEY exists in Netlify.
-- ============================================================================
-- ============================================================================
-- PATCH — Security review #4 (2026-09). Run once in the Supabase SQL Editor.
-- Already folded into schema.sql for a from-scratch build. Safe to re-run:
-- every statement is guarded, and nothing here can fail on pre-existing
-- data (duplicates are cleaned first; size limits are NOT VALID so they
-- only govern new writes).
--
-- Every fix below was proven against a real PostgreSQL instance loaded with
-- this project's actual schema, using live exploit attempts impersonating
-- real roles the way PostgREST does - not just code review.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 0. PREREQUISITE GUARD. This patch builds on tables and functions from earlier
-- patches (public sharing, trust reports, HomeCare, Design Studio). If any is
-- missing from the live database, stop HERE - before a single change is made -
-- with a message that says exactly what to run first, instead of failing halfway
-- with "function does not exist".
-- ----------------------------------------------------------------------------
do $$
declare missing_tables text; missing_funcs text;
begin
  select string_agg(t, ', ') into missing_tables
  from unnest(array['rcc_material_orders','rcc_material_order_items','finishing_material_orders','finishing_material_order_items',
                    'finished_house_service_requests','design_studio_bookings','trust_reports','public_share_links',
                    'material_analysis_attempts','firms']) t
  where to_regclass('public.' || t) is null;

  select string_agg(f, ', ') into missing_funcs
  from unnest(array['get_shared_trust_reports(text)','get_shared_completed_project_files(text)',
                    'create_default_stages_and_checkpoints(uuid,text,integer)','current_user_is_admin()','is_project_member(uuid)']) f
  where to_regprocedure('public.' || f) is null;

  if missing_tables is not null or missing_funcs is not null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - earlier patches are missing. Missing tables: %. Missing functions: %. Run those earlier patch files first (most likely patch-public-sharing.sql and patch-trust-reports.sql), then run this one again.',
      coalesce(missing_tables, 'none'), coalesce(missing_funcs, 'none');
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- 1. ANONYMOUS ACCESS TO SECURITY DEFINER FUNCTIONS.
-- Postgres grants EXECUTE on every new function to PUBLIC by default, and
-- Supabase also grants it to anon - so every SECURITY DEFINER function (which
-- runs with the owner's privileges, bypassing RLS by design) was callable by
-- an anonymous visitor through the REST API. Confirmed by exploit: an
-- anonymous visitor could look up any person's name/role/license status by
-- email (find_user_by_email), and could create checklist stages inside
-- someone else's project (finalize_project_setup - see #4).
-- Fix: revoke from PUBLIC and anon on every non-trigger definer function,
-- keep signed-in access, then grant anon back ONLY the two share-link
-- functions that exist to serve logged-out viewers.
-- (Trigger functions are left alone: they cannot be called through the API,
-- and auth-signup triggers run as a different internal role.)
-- ----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f' and p.prosecdef
      and p.prorettype <> 'trigger'::regtype
  loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
end $$;

grant execute on function get_shared_trust_reports(text) to anon;
grant execute on function get_shared_completed_project_files(text) to anon;

-- Internal helper only - the app never calls it directly (only other
-- definer functions do, and those run as the owner, so they keep working).
revoke execute on function create_default_stages_and_checkpoints(uuid, text, integer) from authenticated;

-- Future functions shouldn't be anonymously callable by default either.
alter default privileges in schema public revoke execute on functions from public, anon;

-- ----------------------------------------------------------------------------
-- 2. ANONYMOUS ACCESS TO TABLES. RLS was the only gate; a single policy
-- accidentally written without "to authenticated" would have applied to
-- anon too. Nothing anonymous-reachable queries tables directly (login,
-- signup, password reset use the Auth API; share pages use the two
-- functions above), so anon gets no table privileges at all - a second,
-- independent wall behind RLS.
-- ----------------------------------------------------------------------------
revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;
alter default privileges in schema public revoke all on tables from anon;
alter default privileges in schema public revoke all on sequences from anon;

-- ----------------------------------------------------------------------------
-- 3. search_path PINNING. A SECURITY DEFINER function without a fixed
-- search_path resolves unqualified names through the CALLER's search path,
-- the classic definer-hijack pattern (and Supabase's own linter warning:
-- 32 of 33 functions had none). Pinned dynamically, so this also covers any
-- definer function added in future patches that forgot to set one.
-- ----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')
  loop
    execute format('alter function %s set search_path = public, pg_temp', r.sig);
  end loop;
end $$;

-- ----------------------------------------------------------------------------
-- 4. finalize_project_setup HAD NO AUTHORIZATION CHECK. Confirmed by exploit:
-- an anonymous visitor and an unrelated signed-in stranger each called it on
-- another user's project and it created 12 checklist stages inside it (and
-- for projects with a pending start stage it could flip start_stage_pending).
-- Now: caller must be a member of the project, its creator, or a platform
-- admin. The project-creation flow (creator right after creating) still works.
-- ----------------------------------------------------------------------------
create or replace function finalize_project_setup(target_project_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  requested_key text;
  requested_floors int;
begin
  if auth.uid() is null or not (
       is_project_member(target_project_id)
       or current_user_is_admin()
       or exists (select 1 from projects where id = target_project_id and created_by = auth.uid())
     ) then
    raise exception 'Only a member of this project can finish setting it up.';
  end if;

  select requested_start_stage_key, requested_floor_count
    into requested_key, requested_floors
  from projects where id = target_project_id;

  if requested_key is null or requested_key = 'layout' then
    perform create_default_stages_and_checkpoints(target_project_id, 'layout', coalesce(requested_floors, 0));
    return;
  end if;

  if current_user_is_project_designer(target_project_id) or current_user_is_admin() then
    perform create_default_stages_and_checkpoints(target_project_id, requested_key, coalesce(requested_floors, 0));
  else
    update projects set start_stage_pending = true where id = target_project_id;
  end if;
end;
$$;

grant execute on function finalize_project_setup(uuid) to authenticated, service_role;
revoke execute on function finalize_project_setup(uuid) from public, anon;

-- ----------------------------------------------------------------------------
-- 5. PRICE / FIELD TAMPERING ON APPROVAL. The customer-approval UPDATE
-- policies restrict which rows and which resulting STATUS - but RLS cannot
-- restrict which COLUMNS change. Confirmed by exploit: a customer approving a
-- ₹5,000 service quote rewrote it to ₹1 and wrote their own "discount
-- approved by owner" admin note; on material orders a customer changed the
-- delivery address, forged an admin note, and set paid_at during approval.
-- Now a customer (any signed-in non-admin) may change the status column and
-- nothing else. Admin, service role and SQL-editor edits are unaffected.
-- Compares whole rows minus status, so any column added later is protected
-- automatically.
-- ----------------------------------------------------------------------------
create or replace function enforce_customer_status_only_update()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is not null and not current_user_is_admin() then
    if (to_jsonb(new) - 'status') is distinct from (to_jsonb(old) - 'status') then
      raise exception 'Only the status can be changed here - prices, addresses, notes and dates are set by the Adrith team';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_customer_status_only_trigger on rcc_material_orders;
create trigger enforce_customer_status_only_trigger
  before update on rcc_material_orders
  for each row execute function enforce_customer_status_only_update();

drop trigger if exists enforce_customer_status_only_trigger on finishing_material_orders;
create trigger enforce_customer_status_only_trigger
  before update on finishing_material_orders
  for each row execute function enforce_customer_status_only_update();

drop trigger if exists enforce_customer_status_only_trigger on finished_house_service_requests;
create trigger enforce_customer_status_only_trigger
  before update on finished_house_service_requests
  for each row execute function enforce_customer_status_only_update();

-- ----------------------------------------------------------------------------
-- 6. DUPLICATE LINE ITEMS. Nothing stopped one order carrying thousands of
-- copies of the same material row (confirmed by exploit). One row per
-- material per order; any pre-existing duplicates are removed first (keeping
-- the earliest) so this can't fail on old data.
-- ----------------------------------------------------------------------------
delete from rcc_material_order_items a using rcc_material_order_items b
  where a.order_id = b.order_id and a.material_id = b.material_id and a.ctid > b.ctid;
create unique index if not exists uq_rcc_order_items_order_material
  on rcc_material_order_items (order_id, material_id);

delete from finishing_material_order_items a using finishing_material_order_items b
  where a.order_id = b.order_id and a.material_id = b.material_id and a.ctid > b.ctid;
create unique index if not exists uq_finishing_order_items_order_material
  on finishing_material_order_items (order_id, material_id);

-- ----------------------------------------------------------------------------
-- 7. ADMIN-INBOX SPAM. Any registered user could file unlimited orders,
-- requests and bookings straight into the admin's inbox (confirmed: 200 orders
-- in one call). Daily caps per user, same advisory-locked pattern as every
-- other rate limit here. Platform admin and service-role/SQL-editor writes
-- are exempt. Generous for real use: a person placing 15 material orders in
-- a day is not a customer, it's a script.
-- ----------------------------------------------------------------------------
create or replace function enforce_daily_insert_cap()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  cap int := tg_argv[0]::int;
  col text := tg_argv[1];
  who uuid;
  n int;
begin
  if auth.uid() is null or current_user_is_admin() then
    return new;
  end if;
  who := (to_jsonb(new) ->> col)::uuid;
  perform pg_advisory_xact_lock(hashtext(who::text || ':cap:' || tg_table_name));
  execute format('select count(*) from %I where %I = $1 and created_at >= date_trunc(''day'', now())', tg_table_name, col)
    into n using who;
  if n >= cap then
    raise exception 'Daily limit reached (% per day) - please try again tomorrow', cap;
  end if;
  return new;
end;
$$;

drop trigger if exists daily_cap_trigger on rcc_material_orders;
create trigger daily_cap_trigger before insert on rcc_material_orders
  for each row execute function enforce_daily_insert_cap(15, user_id);
drop trigger if exists daily_cap_trigger on finishing_material_orders;
create trigger daily_cap_trigger before insert on finishing_material_orders
  for each row execute function enforce_daily_insert_cap(15, user_id);
drop trigger if exists daily_cap_trigger on finished_house_service_requests;
create trigger daily_cap_trigger before insert on finished_house_service_requests
  for each row execute function enforce_daily_insert_cap(10, user_id);
drop trigger if exists daily_cap_trigger on design_studio_bookings;
create trigger daily_cap_trigger before insert on design_studio_bookings
  for each row execute function enforce_daily_insert_cap(10, user_id);
drop trigger if exists daily_cap_trigger on public_share_links;
create trigger daily_cap_trigger before insert on public_share_links
  for each row execute function enforce_daily_insert_cap(20, created_by);

-- ----------------------------------------------------------------------------
-- 8. UNBOUNDED TEXT. A signed-in user could store multi-megabyte text in
-- any free-text field straight through the API (confirmed: a 6MB request
-- description) - a cheap way to exhaust a small database. NOT VALID means
-- these govern every new and updated row but can never break the patch over
-- old data.
-- ----------------------------------------------------------------------------
alter table rcc_material_orders drop constraint if exists rcc_orders_text_limits;
alter table rcc_material_orders add constraint rcc_orders_text_limits
  check (char_length(project_name) <= 200 and char_length(delivery_address) <= 1000 and char_length(coalesce(admin_note, '')) <= 2000) not valid;

alter table finishing_material_orders drop constraint if exists finishing_orders_text_limits;
alter table finishing_material_orders add constraint finishing_orders_text_limits
  check (char_length(project_name) <= 200 and char_length(delivery_address) <= 1000 and char_length(coalesce(admin_note, '')) <= 2000) not valid;

alter table finished_house_service_requests drop constraint if exists service_requests_text_limits;
alter table finished_house_service_requests add constraint service_requests_text_limits
  check (char_length(description) <= 4000 and char_length(property_address) <= 1000
         and char_length(coalesce(admin_note, '')) <= 2000 and char_length(coalesce(completion_report, '')) <= 4000) not valid;

alter table design_studio_bookings drop constraint if exists design_bookings_text_limits;
alter table design_studio_bookings add constraint design_bookings_text_limits
  check (char_length(description) <= 4000 and char_length(coalesce(admin_note, '')) <= 2000 and octet_length(details::text) <= 6000) not valid;

alter table trust_reports drop constraint if exists trust_reports_text_limit;
alter table trust_reports add constraint trust_reports_text_limit
  check (report_text is null or char_length(report_text) <= 8000) not valid;

-- ----------------------------------------------------------------------------
-- 9. SHARE-LINK HYGIENE. (a) One active link per creator per resource -
-- double-clicking "Create Share Link" made duplicates that also broke the UI
-- lookup (extras are revoked, oldest kept, so this can't fail on old data).
-- (b) New tokens are URL-safe (the old alphabet included '+'), and no longer
-- depend on the pgcrypto extension: two random UUIDs = 244 random bits.
-- ----------------------------------------------------------------------------
update public_share_links l set revoked_at = now()
where l.revoked_at is null and exists (
  select 1 from public_share_links o
  where o.resource_type = l.resource_type and o.resource_id = l.resource_id
    and o.created_by = l.created_by and o.revoked_at is null
    and (o.created_at, o.id) < (l.created_at, l.id)
);
create unique index if not exists uq_share_one_active_per_creator
  on public_share_links (resource_type, resource_id, created_by) where revoked_at is null;

alter table public_share_links alter column token set default
  translate(encode(decode(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'hex'), 'base64'), '+/=', '-_');

-- ----------------------------------------------------------------------------
-- 10. STORAGE: file-type allow-lists (size limits already existed). Evidence
-- photos are always re-encoded to JPEG in the browser before upload; Ask
-- Vastu accepts exactly the types its own validator allows. UPDATE on
-- storage.buckets is permitted (only DELETE is blocked by Supabase).
-- ----------------------------------------------------------------------------
update storage.buckets set allowed_mime_types = array['image/jpeg'] where id = 'checkpoint-evidence';
update storage.buckets set allowed_mime_types = array['image/jpeg', 'image/jpg', 'image/png', 'image/webp', 'application/pdf'] where id = 'vastu-chat-files';


-- ----------------------------------------------------------------------------
-- 11. SHARE LINKS: AUTHORIZATION WAS CHECKED AT INSERT, NEVER AGAIN. The insert
-- policy verifies you belong to the project / firm you are linking - but the
-- update policy only asked "are you the creator?". Confirmed by exploit: a user
-- created a legitimate link to their own project, repointed it (resource_id) at
-- another user's private project, and an anonymous visitor then read that
-- project's reports through the link; the token itself could also be replaced
-- with a chosen value. A link can now only be REVOKED (null -> a timestamp) and
-- never re-enabled; its target, type, owner and token are frozen.
-- ----------------------------------------------------------------------------
create or replace function enforce_share_link_revoke_only()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is not null then
    if (to_jsonb(new) - 'revoked_at') is distinct from (to_jsonb(old) - 'revoked_at') then
      raise exception 'A share link can only be revoked - its target and token can never be changed';
    end if;
    if old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at then
      raise exception 'A revoked share link cannot be re-enabled - create a new one';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists share_link_revoke_only_trigger on public_share_links;
create trigger share_link_revoke_only_trigger
  before update on public_share_links
  for each row execute function enforce_share_link_revoke_only();

-- ----------------------------------------------------------------------------
-- 12. FIRMS: A FIRM ADMIN COULD ACTIVATE THEIR OWN SUBSCRIPTION. The policy that
-- lets a firm admin update their firm (meant for renaming) never limited which
-- columns. Confirmed by exploit: a firm admin set their own firm's
-- subscription_status from 'pending' to 'active' - skipping payment entirely.
-- Now only the name can change through the API for anyone but the platform
-- admin. (Nothing in the app writes to firms at all; verified by search.)
-- ----------------------------------------------------------------------------
create or replace function enforce_firm_name_only_update()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is not null and not current_user_is_admin() then
    if (to_jsonb(new) - 'name') is distinct from (to_jsonb(old) - 'name') then
      raise exception 'Only the firm name can be changed here - subscription status is managed by the Adrith team';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists firm_name_only_trigger on firms;
create trigger firm_name_only_trigger
  before update on firms
  for each row execute function enforce_firm_name_only_update();

-- ----------------------------------------------------------------------------
-- 13. AI-COST CAPS COULD BE BACKDATED. Every AI rate limit counts rows by
-- created_at >= today. A reservation row is user-updatable while pending, so a
-- user could rewrite created_at into the past and stop it counting. Confirmed by
-- exploit: at the 20/day cap, rewriting created_at let 10 more analyses through.
-- Ownership and timestamp columns on both AI ledgers are now frozen for anyone
-- going through the API. (Service role and SQL-editor edits are unaffected.)
-- The remaining hole in this area - a user deleting their own pending
-- reservation mid-call to free the slot - can only be closed by moving
-- release/complete server-side: see patch-trust-reports-lockdown.sql.
-- ----------------------------------------------------------------------------
create or replace function enforce_immutable_columns()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare col text;
begin
  if auth.uid() is not null then
    foreach col in array tg_argv loop
      if (to_jsonb(new) -> col) is distinct from (to_jsonb(old) -> col) then
        raise exception 'The % of this record cannot be changed', col;
      end if;
    end loop;
  end if;
  return new;
end;
$$;

drop trigger if exists immutable_columns_trigger on material_analysis_attempts;
create trigger immutable_columns_trigger
  before update on material_analysis_attempts
  for each row execute function enforce_immutable_columns('user_id', 'created_at');

drop trigger if exists immutable_columns_trigger on trust_reports;
create trigger immutable_columns_trigger
  before update on trust_reports
  for each row execute function enforce_immutable_columns('project_id', 'generated_by', 'created_at');

-- The functions above are new and SECURITY INVOKER (no elevated rights), so they
-- need no grant changes; the definer-function passes earlier in this patch
-- already ran, and nothing here creates a definer function.

-- Patch complete.


-- ============================================================================
-- PATCH — Security review #5 (2026-10). Run once in the Supabase SQL Editor.
-- Already folded into schema.sql for a from-scratch build. Safe to re-run:
-- every statement is guarded, and nothing here can fail on pre-existing data
-- (size limits are NOT VALID so they only govern new writes).
--
-- Every fix below was proven against a real PostgreSQL instance loaded with
-- this project's actual schema, using live exploit attempts impersonating real
-- roles the way PostgREST does - not just code review.
--
-- IMPORTANT: deploy the matching app code (same commit) right after running
-- this. Section 3 hides vendor payout columns from customers, so the older
-- app version, which asked every user for those columns, would error until
-- the new code is live.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 0. PREREQUISITE GUARD - stop before changing anything if an earlier patch
-- is missing.
-- ----------------------------------------------------------------------------
do $$
declare missing_tables text; missing_funcs text;
begin
  select string_agg(t, ', ') into missing_tables
  from unnest(array['rcc_materials','finishing_materials','rcc_material_order_items','finishing_material_order_items',
                    'project_folders','project_folder_files','checkpoints','checklist_stages','sign_offs','vastu_assessments',
                    'vastu_chat_conversations','vastu_chat_messages','landscaping_selections','material_lists',
                    'quantity_calculations','quantity_doubt_messages','public_share_links','firm_invites','projects','profiles']) t
  where to_regclass('public.' || t) is null;

  select string_agg(f, ', ') into missing_funcs
  from unnest(array['enforce_daily_insert_cap()','enforce_immutable_columns()','current_user_is_admin()','is_project_member(uuid)',
                    'current_user_is_project_designer(uuid)','find_user_by_email(text)','get_shared_completed_project_files(text)']) f
  where to_regprocedure('public.' || f) is null;

  if missing_tables is not null or missing_funcs is not null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - earlier patches are missing. Missing tables: %. Missing functions: %. Run patch-security-review-4.sql and the earlier feature patches first, then run this one again.',
      coalesce(missing_tables, 'none'), coalesce(missing_funcs, 'none');
  end if;
end $$;


-- ----------------------------------------------------------------------------
-- 1. SIGN-OFFS. The canonical schema dropped the original "any project member
-- can sign off" policy and its designer-only replacement was never created, so
-- the database itself had no sign-off rule at all (the app only hid the button
-- from non-designers). Re-create it, and add the checks the UI relied on but the
-- database never enforced: a stage can only be signed off while it is open, and
-- only after every checkpoint on it has been judged. Without this, a designer
-- calling the API directly could approve a LOCKED later stage and skip the
-- inspections in between.
-- ----------------------------------------------------------------------------
drop policy if exists "project members can sign off as themselves" on sign_offs;
drop policy if exists "only the project's designer can sign off" on sign_offs;

create policy "only the project's designer can sign off"
  on sign_offs for insert
  to authenticated
  with check (
    user_id = auth.uid()
    and current_user_is_project_designer((select cs.project_id from checklist_stages cs where cs.id = stage_id))
  );

create or replace function enforce_signoff_preconditions()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare stage_state text;
begin
  select status::text into stage_state from checklist_stages where id = new.stage_id;
  if stage_state is null then
    raise exception 'This stage does not exist.';
  end if;
  if stage_state not in ('in_progress', 'submitted') then
    raise exception 'This stage is % and cannot be signed off right now.', stage_state;
  end if;
  if exists (select 1 from checkpoints where stage_id = new.stage_id and status = 'pending') then
    raise exception 'Every checkpoint on this stage must be judged before it can be signed off.';
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_signoff_preconditions_trigger on sign_offs;
create trigger enforce_signoff_preconditions_trigger
  before insert on sign_offs
  for each row execute function enforce_signoff_preconditions();

-- A checkpoint is part of the inspection record: only its pass/fail/flag status
-- may change, and not once its stage is signed off (or still locked).
create or replace function enforce_checkpoint_integrity()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare stage_state text;
begin
  if auth.uid() is null then
    return new;
  end if;
  if new.stage_id is distinct from old.stage_id
     or new.description is distinct from old.description
     or new.standard_reference is distinct from old.standard_reference
     or new.order_index is distinct from old.order_index then
    raise exception 'Only a checkpoint''s status can be changed.';
  end if;
  if new.status is distinct from old.status then
    select status::text into stage_state from checklist_stages where id = old.stage_id;
    if stage_state in ('approved', 'locked', 'not_tracked') then
      raise exception 'This stage is %, so its checkpoints can no longer be changed.', stage_state;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_checkpoint_integrity_trigger on checkpoints;
create trigger enforce_checkpoint_integrity_trigger
  before update on checkpoints
  for each row execute function enforce_checkpoint_integrity();


-- ----------------------------------------------------------------------------
-- 2. fee_exempt could be switched ON by anyone at project creation (only
-- UPDATE was locked). Force it off on insert unless the actor is an admin.
-- ----------------------------------------------------------------------------
create or replace function lock_fee_exempt_on_insert()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null and not current_user_is_admin() then
    new.fee_exempt := false;
  end if;
  return new;
end;
$$;

drop trigger if exists lock_fee_exempt_on_insert_trigger on projects;
create trigger lock_fee_exempt_on_insert_trigger
  before insert on projects
  for each row execute function lock_fee_exempt_on_insert();


-- ----------------------------------------------------------------------------
-- 3. VENDOR PAYOUT CONFIDENTIALITY. What you pay vendors (your margin) was
-- readable by every logged-in user straight from the API, and the customer
-- order pages even sent it to the browser. Customers can no longer read the
-- payout columns at all; admins read them through a function that checks
-- admin-ness. Saving prices and placing orders is unchanged (the order-item
-- trigger fills the payout snapshot server-side).
-- NOTE: any column you add to these four tables later must be granted to
-- authenticated explicitly (grant select (new_col) on table to authenticated).
-- ----------------------------------------------------------------------------
do $$
declare t text; cols text;
begin
  foreach t in array array['rcc_materials','finishing_materials','rcc_material_order_items','finishing_material_order_items'] loop
    execute format('revoke select on public.%I from authenticated, anon', t);
    select string_agg(quote_ident(column_name), ', ' order by ordinal_position) into cols
    from information_schema.columns
    where table_schema = 'public' and table_name = t and column_name not in ('vendor_payout', 'unit_vendor_payout');
    execute format('grant select (%s) on public.%I to authenticated', cols, t);
  end loop;
end $$;

create or replace function admin_material_payouts(kind text)
returns table (id uuid, vendor_payout numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not current_user_is_admin() then
    raise exception 'Admins only.';
  end if;
  if kind = 'rcc' then
    return query select m.id, m.vendor_payout from rcc_materials m;
  elsif kind = 'finishing' then
    return query select m.id, m.vendor_payout from finishing_materials m;
  else
    raise exception 'Unknown catalog.';
  end if;
end;
$$;

revoke all on function admin_material_payouts(text) from public, anon;
grant execute on function admin_material_payouts(text) to authenticated;


-- ----------------------------------------------------------------------------
-- 4. CROSS-TENANT FILE POINTER. A firm member could add a file record to their
-- own folder whose storage_path pointed into ANOTHER firm's folder; sharing
-- their folder publicly would then have signed a download link for the other
-- firm's file. Records must now point inside their own folder, and the public
-- share function ignores any record that doesn't.
-- ----------------------------------------------------------------------------
alter table project_folder_files drop constraint if exists project_folder_files_path_in_folder;
alter table project_folder_files
  add constraint project_folder_files_path_in_folder
  check (storage_path like folder_id::text || '/%' and storage_path not like '%/../%') not valid;

create or replace function get_shared_completed_project_files(share_token text)
returns table (folder_name text, file_id uuid, file_name text, category text, file_type text, storage_path text)
language sql stable security definer set search_path = public, pg_temp as $$
  select f.name, pff.id, pff.file_name, pff.category, pff.file_type, pff.storage_path
  from public_share_links psl
  join project_folders f on f.id = psl.resource_id
  join project_folder_files pff on pff.folder_id = psl.resource_id
  where psl.token = share_token
    and psl.resource_type = 'completed_project_folder'
    and psl.revoked_at is null
    and pff.storage_path like psl.resource_id::text || '/%'
    and pff.storage_path not like '%/../%'
  order by pff.created_at;
$$;

-- A folder's owner, firm and creation time are fixed at creation; its link to a
-- project must point at a project of the same firm (or one the actor belongs to).
drop trigger if exists immutable_columns_trigger on project_folders;
create trigger immutable_columns_trigger
  before update on project_folders
  for each row execute function enforce_immutable_columns('created_by', 'firm_id', 'created_at');

create or replace function validate_folder_link()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.linked_project_id is null then
    return new;
  end if;
  if tg_op = 'UPDATE' and new.linked_project_id is not distinct from old.linked_project_id then
    return new;
  end if;
  if auth.uid() is null or current_user_is_admin() then
    return new;
  end if;
  if not exists (
    select 1 from projects p
    where p.id = new.linked_project_id
      and (p.firm_id = new.firm_id or is_project_member(p.id) or p.created_by = auth.uid())
  ) then
    raise exception 'A folder can only be linked to one of your own firm''s projects.';
  end if;
  return new;
end;
$$;

drop trigger if exists validate_folder_link_trigger on project_folders;
create trigger validate_folder_link_trigger
  before insert or update on project_folders
  for each row execute function validate_folder_link();


-- ----------------------------------------------------------------------------
-- 5. FIND-USER-BY-EMAIL ENUMERATION. Any logged-in user could look up unlimited
-- email addresses and learn whether each is registered, plus name, role and
-- licence status. Now capped per user per day (the legitimate use is adding a
-- teammate to a project, which needs a handful of lookups).
-- ----------------------------------------------------------------------------
create table if not exists email_lookup_log (
  id bigint generated always as identity primary key,
  user_id uuid not null,
  created_at timestamptz not null default now()
);
alter table email_lookup_log enable row level security;
revoke all on email_lookup_log from anon, authenticated;
create index if not exists idx_email_lookup_log_user_day on email_lookup_log (user_id, created_at);

create or replace function find_user_by_email(lookup_email text)
returns table (id uuid, full_name text, role user_role, license_verified boolean)
language plpgsql volatile security definer set search_path = public, pg_temp as $$
declare caller uuid := auth.uid(); n int;
begin
  if caller is null then
    raise exception 'Not signed in.';
  end if;
  perform pg_advisory_xact_lock(hashtext(caller::text || ':email_lookup'));
  select count(*) into n from email_lookup_log where user_id = caller and created_at >= date_trunc('day', now());
  if n >= 30 then
    raise exception 'Daily lookup limit reached - please try again tomorrow.';
  end if;
  insert into email_lookup_log (user_id) values (caller);
  delete from email_lookup_log where created_at < now() - interval '7 days';

  return query
    select p.id, p.full_name, p.role, p.license_verified
    from profiles p
    join auth.users u on u.id = p.id
    where lower(u.email) = lower(lookup_email)
    limit 1;
end;
$$;

revoke all on function find_user_by_email(text) from public, anon;
grant execute on function find_user_by_email(text) to authenticated;


-- ----------------------------------------------------------------------------
-- 6. UNBOUNDED WRITES. Any signed-up user could insert megabytes per row and
-- hundreds of rows per day into these tables straight through the API (storage
-- cost / database bloat). Size limits are generous - well above anything the app
-- writes - and NOT VALID, so existing rows are never touched; daily row caps
-- reuse the same trigger as the HomeCare tables (admins exempt).
-- ----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select * from (values
    ('profiles',                  'sz_full_name',      'length(full_name) <= 120'),
    ('profiles',                  'sz_license_number', 'length(license_number) <= 60'),
    ('projects',                  'sz_name_location',  'length(name) <= 150 and length(location) <= 250'),
    ('firms',                     'sz_name',           'length(name) <= 150'),
    ('firm_invites',              'sz_email',          'length(invited_email) <= 254'),
    ('project_folders',           'sz_name',           'length(name) <= 150'),
    ('project_folder_files',      'sz_names',          'length(file_name) <= 255 and length(storage_path) <= 400'),
    ('vastu_assessments',         'sz_payload',        'octet_length(answers::text) <= 100000 and octet_length(report::text) <= 200000'),
    ('vastu_chat_messages',       'sz_content',        'length(content) <= 20000 and length(image_storage_path) <= 400'),
    ('landscaping_selections',    'sz_items',          'octet_length(items::text) <= 200000'),
    ('material_lists',            'sz_items',          'octet_length(items::text) <= 400000 and length(source_description) <= 5000 and length(source_storage_path) <= 400'),
    ('quantity_calculations',     'sz_payload',        'octet_length(inputs::text) <= 200000 and octet_length(outputs::text) <= 200000 and length(photo_storage_path) <= 400'),
    ('quantity_doubt_messages',   'sz_content',        'length(question) <= 4000 and length(answer) <= 20000 and length(stage_group_key) <= 100'),
    ('landscaping_quotations',    'sz_quote',          'length(quote_details) <= 10000'),
    ('material_list_quotations',  'sz_quote',          'length(quote_details) <= 10000'),
    ('checkpoint_evidence',       'sz_payload',        'octet_length(device_metadata::text) <= 10000 and length(storage_path) <= 400 and length(ai_precheck_note) <= 5000'),
    ('trust_reports',             'sz_report',         'length(report_text) <= 100000'),
    ('sign_offs',                 'sz_confirmation',   'length(confirmation_text) <= 2000')
  ) as v(tbl, cname, expr)
  loop
    if to_regclass('public.' || r.tbl) is not null then
      execute format('alter table public.%I drop constraint if exists %I', r.tbl, r.cname);
      execute format('alter table public.%I add constraint %I check (%s) not valid', r.tbl, r.cname, r.expr);
    end if;
  end loop;
end $$;

do $$
declare r record;
begin
  for r in select * from (values
    ('vastu_assessments',          30,  'user_id'),
    ('vastu_chat_conversations',   30,  'user_id'),
    ('projects',                   20,  'created_by'),
    ('project_folders',            30,  'created_by'),
    ('project_folder_files',       300, 'uploaded_by'),
    ('landscaping_selections',     30,  'created_by'),
    ('material_lists',             60,  'created_by'),
    ('quantity_calculations',      100, 'user_id'),
    ('material_list_quotations',   50,  'shop_owner_id'),
    ('landscaping_quotations',     50,  'vendor_id'),
    ('firm_invites',               30,  'invited_by'),
    ('landscaping_vendor_invites', 50,  'invited_by'),
    ('material_list_shop_invites', 50,  'invited_by')
  ) as v(tbl, cap, col)
  loop
    if to_regclass('public.' || r.tbl) is not null then
      execute format('drop trigger if exists daily_cap_trigger on public.%I', r.tbl);
      execute format('create trigger daily_cap_trigger before insert on public.%I for each row execute function enforce_daily_insert_cap(%L, %L)', r.tbl, r.cap::text, r.col);
    end if;
  end loop;
end $$;


-- ----------------------------------------------------------------------------
-- 7. FORGEABLE AI VERDICT. record_ai_precheck() was callable by any project
-- member with any text, so someone could plant a fake "AI says this photo
-- looks fine" note on evidence (the designer sees that note when judging).
-- The verdict is now written only by the server (service role), once per photo,
-- through a function no signed-in user can call.
-- ----------------------------------------------------------------------------
create or replace function record_ai_precheck_server(target_evidence_id uuid, new_status text, note text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new_status not in ('done', 'failed') then
    raise exception 'Invalid status.';
  end if;
  update checkpoint_evidence
  set ai_precheck_status = new_status, ai_precheck_note = left(note, 1000)
  where id = target_evidence_id and ai_precheck_status = 'pending';
end;
$$;

revoke all on function record_ai_precheck_server(uuid, text, text) from public, anon, authenticated;
grant execute on function record_ai_precheck_server(uuid, text, text) to service_role;
revoke all on function record_ai_precheck(uuid, text, text) from public, anon, authenticated;


-- ============================================================================
-- CONSTRUCTION ASSISTANT - a plain AI chatbot for architecture & construction
-- questions. Text only (no photos). Run once in the Supabase SQL Editor; safe
-- to re-run. Already folded into schema.sql for a from-scratch build.
--
-- Cost control is part of the design, because every answer is a paid AI call:
--   * 12 questions per user per day (database-enforced, not just the UI)
--   * 200 questions per day across ALL users - a hard ceiling on the bill
--   * questions limited to 2,000 characters, answers to 8,000
--   * the server (not the browser) writes the AI's answers, so nobody can
--     plant fake "assistant" messages or fill the table with junk
-- To change a limit, edit the two numbers in enforce_construction_chat_limit()
-- below and run the file again.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.current_user_is_admin()') is null
     or to_regprocedure('public.enforce_daily_insert_cap()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-4.sql and patch-security-review-5.sql first, then run this file again.';
  end if;
end $$;

create table if not exists construction_chat_conversations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles (id),
  created_at timestamptz not null default now()
);

alter table construction_chat_conversations enable row level security;

drop policy if exists "users can view their own construction chats" on construction_chat_conversations;
drop policy if exists "users can start their own construction chats" on construction_chat_conversations;

create policy "users can view their own construction chats"
  on construction_chat_conversations for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

create policy "users can start their own construction chats"
  on construction_chat_conversations for insert
  to authenticated
  with check (user_id = auth.uid());

create table if not exists construction_chat_messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references construction_chat_conversations (id) on delete cascade,
  user_id uuid not null references profiles (id),
  role text not null check (role in ('user', 'assistant')),
  content text not null,
  created_at timestamptz not null default now(),
  constraint construction_chat_content_len check (
    (role = 'user' and length(content) between 1 and 2000)
    or (role = 'assistant' and length(content) between 1 and 8000)
  )
);

alter table construction_chat_messages enable row level security;

drop policy if exists "users can view their own construction chat messages" on construction_chat_messages;
drop policy if exists "users can ask in their own construction chats" on construction_chat_messages;

create policy "users can view their own construction chat messages"
  on construction_chat_messages for select
  to authenticated
  using (user_id = auth.uid() or current_user_is_admin());

-- Signed-in users may only add QUESTIONS, and only to their own conversation.
-- Answers are written by the server with its service key (which bypasses this).
create policy "users can ask in their own construction chats"
  on construction_chat_messages for insert
  to authenticated
  with check (
    role = 'user'
    and user_id = auth.uid()
    and exists (
      select 1 from construction_chat_conversations c
      where c.id = conversation_id and c.user_id = auth.uid()
    )
  );
-- No update/delete policy for users: a conversation is a record, not editable.

create index if not exists idx_construction_chat_messages_convo on construction_chat_messages (conversation_id, created_at);
create index if not exists idx_construction_chat_messages_day on construction_chat_messages (created_at) where role = 'user';

create or replace function enforce_construction_chat_limit()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  per_user_cap constant int := 12;     -- questions per user per day
  global_cap   constant int := 200;    -- questions per day, everyone combined
  mine int;
  everyone int;
begin
  if new.role <> 'user' then
    return new;
  end if;

  -- One lock for the whole feature, so two simultaneous questions can't both
  -- slip under the global ceiling before either is counted.
  perform pg_advisory_xact_lock(hashtext('construction_chat_global'));

  select count(*) into mine from construction_chat_messages
    where user_id = new.user_id and role = 'user' and created_at >= date_trunc('day', now());
  if mine >= per_user_cap then
    raise exception 'Daily message limit (%) reached for the Construction Assistant - please try again tomorrow.', per_user_cap;
  end if;

  select count(*) into everyone from construction_chat_messages
    where role = 'user' and created_at >= date_trunc('day', now());
  if everyone >= global_cap then
    raise exception 'The Construction Assistant has reached its free daily capacity - please try again tomorrow.';
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_construction_chat_limit_trigger on construction_chat_messages;
create trigger enforce_construction_chat_limit_trigger
  before insert on construction_chat_messages
  for each row execute function enforce_construction_chat_limit();

drop trigger if exists daily_cap_trigger on construction_chat_conversations;
create trigger daily_cap_trigger
  before insert on construction_chat_conversations
  for each row execute function enforce_daily_insert_cap('20', 'user_id');


-- ============================================================================
-- PATCH — Security review #6 (2026-10). Run once in the Supabase SQL Editor.
-- Already folded into schema.sql for a from-scratch build. Safe to re-run.
-- Proven against a real PostgreSQL instance loaded with this project's schema,
-- using live exploit attempts that impersonate real roles.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.admin_material_payouts(text)') is null
     or to_regprocedure('public.enforce_signoff_preconditions()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-5.sql first, then run this file again.';
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- 1. Signed-in users hold TRUNCATE / TRIGGER / REFERENCES on every table.
-- Row-level security does NOT govern TRUNCATE, so on any path that could run raw
-- SQL a user could empty a whole table. The app never needs these rights, so
-- remove them now and for every table created later.
-- ----------------------------------------------------------------------------
do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('revoke truncate, trigger, references on public.%I from anon, authenticated', t);
  end loop;
end $$;

alter default privileges in schema public revoke truncate, trigger, references on tables from anon, authenticated;

-- ----------------------------------------------------------------------------
-- 2. Evidence photos could be added to a stage AFTER it was signed off (or while
-- it was still locked), quietly padding the inspection record. Photos are only
-- accepted while the stage is open.
-- ----------------------------------------------------------------------------
create or replace function enforce_evidence_stage_open()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare stage_state text;
begin
  select cs.status::text into stage_state
  from checkpoints cp join checklist_stages cs on cs.id = cp.stage_id
  where cp.id = new.checkpoint_id;
  if stage_state in ('approved', 'locked', 'not_tracked') then
    raise exception 'This stage is %, so new photos can no longer be added to it.', stage_state;
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_evidence_stage_open_trigger on checkpoint_evidence;
create trigger enforce_evidence_stage_open_trigger
  before insert on checkpoint_evidence
  for each row execute function enforce_evidence_stage_open();

-- ===== Security review #7 (folded in) =====
-- 1. A single order could hold unlimited item rows. Cap at 100 per order,
--    and bound the quantity of any one line.
create or replace function public.enforce_order_item_count()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  execute format('select count(*) from public.%I where order_id = $1', tg_table_name)
    into n using new.order_id;
  if n >= 100 then
    raise exception 'An order can hold at most 100 items.';
  end if;
  return new;
end $$;
revoke all on function public.enforce_order_item_count() from public, anon, authenticated;

drop trigger if exists order_item_count_trigger on public.rcc_material_order_items;
create trigger order_item_count_trigger before insert on public.rcc_material_order_items
  for each row execute function public.enforce_order_item_count();
drop trigger if exists order_item_count_trigger on public.finishing_material_order_items;
create trigger order_item_count_trigger before insert on public.finishing_material_order_items
  for each row execute function public.enforce_order_item_count();

do $$
declare t text;
begin
  foreach t in array array['rcc_material_order_items','finishing_material_order_items'] loop
    if not exists (select 1 from pg_constraint where conname = t || '_qty_max' and conrelid = ('public.'||t)::regclass) then
      execute format('alter table public.%I add constraint %I check (quantity_requested <= 1000000) not valid', t, t || '_qty_max');
    end if;
  end loop;
end $$;

-- 2. Free-text columns users can write had no size limit.
do $$
declare r record;
begin
  for r in select * from (values
    ('rcc_material_order_items','material_name'),('rcc_material_order_items','unit'),
    ('finishing_material_order_items','material_name'),('finishing_material_order_items','unit'),
    ('material_lists','trade'),('material_lists','room_type'),('material_lists','source_type'),
    ('project_folder_files','category'),('project_folder_files','file_type'),
    ('projects','requested_start_stage_key'),('projects','created_in_tool'),
    ('quantity_calculations','stage_group_key'),
    ('public_share_links','resource_type'),('public_share_links','token'),
    ('design_studio_bookings','category'),('finished_house_service_requests','service_type')
  ) v(tbl, col) loop
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name=r.tbl and column_name=r.col)
       and not exists (select 1 from pg_constraint where conname = r.tbl || '_' || r.col || '_len' and conrelid = ('public.'||r.tbl)::regclass) then
      execute format('alter table public.%I add constraint %I check (length(%I) <= 200) not valid', r.tbl, r.tbl || '_' || r.col || '_len', r.col);
    end if;
  end loop;
end $$;

-- 3. Share-link tokens must be server-generated, never chosen by the client.
create or replace function public.force_share_token()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  new.token := translate(encode(decode(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'hex'), 'base64'), '+/=', '-_');
  return new;
end $$;
revoke all on function public.force_share_token() from public, anon, authenticated;

drop trigger if exists force_share_token_trigger on public.public_share_links;
create trigger force_share_token_trigger before insert on public.public_share_links
  for each row execute function public.force_share_token();

-- ===== Security review #8 + removal of Completed Projects (folded in) =====

-- ----------------------------------------------------------------------------
-- 1. Remove the Completed Projects tool completely.
-- ----------------------------------------------------------------------------

-- 1a. Share links: only Trust Reports can be shared now.
delete from public.public_share_links where resource_type = 'completed_project_folder';

do $$
declare c record;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.public_share_links'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%completed_project_folder%' loop
    execute format('alter table public.public_share_links drop constraint %I', c.conname);
  end loop;
  if not exists (select 1 from pg_constraint where conname = 'public_share_links_trust_only'
                 and conrelid = 'public.public_share_links'::regclass) then
    alter table public.public_share_links
      add constraint public_share_links_trust_only check (resource_type = 'trust_reports');
  end if;
end $$;

drop policy if exists "authorized users can create share links" on public.public_share_links;
create policy "authorized users can create share links"
  on public.public_share_links for insert to authenticated
  with check (
    created_by = auth.uid()
    and resource_type = 'trust_reports'
    and (is_project_member(resource_id) or current_user_is_admin())
  );

-- 1b. Storage policies, public function, helper functions, tables.
drop policy if exists "firm members can upload to their own firm's folders" on storage.objects;
drop policy if exists "firm members can view their own firm's stored files" on storage.objects;
drop policy if exists "firm members can delete their own firm's stored files" on storage.objects;

do $$
begin
  if to_regprocedure('public.get_shared_completed_project_files(text)') is not null then
    revoke all on function public.get_shared_completed_project_files(text) from public, anon, authenticated;
    drop function public.get_shared_completed_project_files(text);
  end if;
end $$;

drop table if exists public.project_folder_files cascade;
drop table if exists public.project_folders cascade;

drop function if exists public.validate_folder_link();
drop function if exists public.stamp_folder_firm_id();

-- 1c. Remove the storage bucket if it is empty. If it still holds files the
-- database refuses; the bucket then has no access policy at all (nobody can
-- reach it) and can be deleted from the Supabase dashboard.
do $$
begin
  delete from storage.buckets where id = 'project-folder-files';
exception when others then
  raise notice 'Bucket project-folder-files still holds files - delete it from Storage in the Supabase dashboard. It is already unreachable for every user.';
end $$;

-- ----------------------------------------------------------------------------
-- 2. Ask Vastu: a user could add a message to SOMEONE ELSE'S conversation, and
--    could write fake "assistant" replies. Users may now only add their own
--    'user' messages to their own conversations; the server writes replies.
-- ----------------------------------------------------------------------------
drop policy if exists "users can insert their own vastu chat messages" on public.vastu_chat_messages;
create policy "users can insert their own vastu chat messages"
  on public.vastu_chat_messages for insert to authenticated
  with check (
    user_id = auth.uid()
    and role = 'user'
    and exists (
      select 1 from public.vastu_chat_conversations c
      where c.id = conversation_id and c.user_id = auth.uid()
    )
    and (image_storage_path is null or image_storage_path like auth.uid()::text || '/%')
  );

-- ----------------------------------------------------------------------------
-- 3. Quantities "doubt" answers: any project member could write a fake AI answer
--    that teammates then read as real advice. Only the server writes them now.
-- ----------------------------------------------------------------------------
drop policy if exists "members can insert doubt messages for their projects" on public.quantity_doubt_messages;

-- ===== Security review #9 (folded in) =====

-- ----------------------------------------------------------------------------
-- 1. Users could choose their own "created at" when saving a record. That let
--    them (a) get around EVERY daily limit by saving rows dated in the past,
--    (b) backdate photo evidence and sign-offs, and (c) save a fake "AI check
--    passed" result on a photo. The database now decides these values itself
--    for everything a signed-in user inserts. (Admins and the server are exempt.)
-- ----------------------------------------------------------------------------
create or replace function public.force_server_columns()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  j jsonb := to_jsonb(new);
  patch jsonb := '{}'::jsonb;
  k text;
begin
  if auth.uid() is null or public.current_user_is_admin() then
    return new;
  end if;

  foreach k in array array['created_at', 'uploaded_at', 'signed_at'] loop
    if j ? k then patch := patch || jsonb_build_object(k, now()); end if;
  end loop;

  foreach k in array array['quoted_at', 'confirmed_at', 'paid_at', 'completed_at', 'delivered_at', 'finalized_at', 'finalized_by', 'admin_note'] loop
    if j ? k then patch := patch || jsonb_build_object(k, null); end if;
  end loop;

  if tg_table_name = 'checkpoint_evidence' then
    patch := patch || jsonb_build_object('ai_precheck_status', 'pending', 'ai_precheck_note', null);
  end if;

  new := jsonb_populate_record(new, patch);
  return new;
end $$;
revoke all on function public.force_server_columns() from public, anon, authenticated;

do $$
declare t record;
begin
  for t in
    select c.table_name
    from information_schema.columns c
    join information_schema.tables tb on tb.table_schema = c.table_schema and tb.table_name = c.table_name
    where c.table_schema = 'public' and tb.table_type = 'BASE TABLE'
      and c.column_name in ('created_at', 'uploaded_at', 'signed_at')
    group by c.table_name
  loop
    execute format('drop trigger if exists force_server_columns_trigger on public.%I', t.table_name);
    execute format('create trigger force_server_columns_trigger before insert on public.%I for each row execute function public.force_server_columns()', t.table_name);
  end loop;
end $$;

-- ----------------------------------------------------------------------------
-- 2. "Finalized by" and "finalized at" on material lists and landscaping
--    selections could be written by the user (naming someone else, any date).
--    They are now stamped by the database at the moment of finalizing.
-- ----------------------------------------------------------------------------
create or replace function public.enforce_material_list_lock()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  if old.status = 'finalized' then
    raise exception 'This material list is finalized and permanently locked. Create a new list for any change.';
  end if;
  if auth.uid() is not null then
    if new.status = 'finalized' then
      new.finalized_by := auth.uid();
      new.finalized_at := now();
    else
      new.finalized_by := old.finalized_by;
      new.finalized_at := old.finalized_at;
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

create or replace function public.enforce_landscaping_selection_lock()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  if old.status = 'finalized' then
    raise exception 'This selection is finalized and permanently locked. Create a new selection for any change.';
  end if;
  if auth.uid() is not null then
    if new.status = 'finalized' then
      new.finalized_by := auth.uid();
      new.finalized_at := now();
    else
      new.finalized_by := old.finalized_by;
      new.finalized_at := old.finalized_at;
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- ----------------------------------------------------------------------------
-- 3. Two storage buckets accepted ANY file type (web pages, scripts, SVG).
--    They now accept only photos and PDFs, like the other buckets.
-- ----------------------------------------------------------------------------
do $$
begin
  update storage.buckets
     set allowed_mime_types = array['image/jpeg','image/jpg','image/png','image/webp','application/pdf']
   where id = 'material-list-files';
  update storage.buckets
     set allowed_mime_types = array['image/jpeg','image/jpg','image/png','image/webp','image/gif','image/heic','image/heif','application/pdf']
   where id = 'quantity-calc-files';
exception when others then
  raise notice 'Could not change bucket file types from SQL - set them in Supabase > Storage > the bucket > Edit bucket > Allowed MIME types.';
end $$;

-- ===== Patch 10 (folded in): RCC Quantity Calculation tool removed =====

-- 1. The two storage policies that let project members see / upload calculation photos.
drop policy if exists "members can view their project's quantity calc files" on storage.objects;
drop policy if exists "members can upload quantity calc files for their projects" on storage.objects;

-- 2. The tables (their policies and triggers go with them).
drop table if exists public.quantity_doubt_messages cascade;
drop table if exists public.quantity_calculations cascade;

-- 3. The daily-limit function that only the doubt table used.
drop function if exists public.enforce_quantity_doubt_limit();

-- 4. The file bucket. If it still holds files, Supabase refuses to delete it from SQL:
--    then delete it by hand in Supabase > Storage > quantity-calc-files > Delete bucket.
do $$
begin
  delete from storage.buckets where id = 'quantity-calc-files';
exception when others then
  raise notice 'Bucket quantity-calc-files could not be deleted from SQL - delete it in Supabase > Storage (it still holds files).';
end $$;

-- 5. Projects that were created inside the Quantities tool are no longer listed by any tool.
--    They are harmless and are left untouched. This only tells you how many there are.
do $$
declare n int;
begin
  select count(*) into n from public.projects where created_in_tool = 'quantities';
  raise notice '% project(s) were created in the Quantities tool. They are kept but no longer shown anywhere.', n;
end $$;

-- ===== Security review #10 (folded in) =====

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
