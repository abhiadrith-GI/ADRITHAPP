-- ============================================================================
-- PATCH - Security review #9 (2026-12). Run once in the Supabase SQL Editor.
-- Already folded into schema.sql for a from-scratch build. Safe to re-run.
-- Proven against a real PostgreSQL instance loaded with this project's schema.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.enforce_order_item_count()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-7.sql and patch-security-review-8.sql first, then run this file again.';
  end if;
end $$;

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
