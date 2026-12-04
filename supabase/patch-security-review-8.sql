-- ============================================================================
-- PATCH - Security review #8 + removal of the Completed Projects tool (2026-12).
-- Run once in the Supabase SQL Editor, AFTER the new app version is live on
-- Netlify (see the notes with this file). Safe to re-run.
--
-- WARNING: section 1 permanently deletes the Completed Projects folder and file
-- records. The actual files in Storage are not touched by SQL - delete the
-- "project-folder-files" bucket in the Supabase dashboard (Storage) to remove them.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.enforce_order_item_count()') is null then
    raise exception 'STOPPED BEFORE CHANGING ANYTHING - run patch-security-review-7.sql first, then run this file again.';
  end if;
end $$;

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
