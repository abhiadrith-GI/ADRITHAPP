-- ============================================================================
-- PATCH 10 - Remove the RCC Quantity Calculation tool completely (2026-12).
-- Run once in the Supabase SQL Editor. Already folded into schema.sql for a
-- from-scratch build. Safe to re-run.
--
-- WARNING: this permanently deletes every saved quantity calculation and every
-- "Any doubts?" question and answer. Nothing else in the app uses them.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.force_server_columns()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-7, 8 and 9 first, then run this file again.';
  end if;
end $$;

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
