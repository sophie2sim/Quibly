-- Run in Supabase SQL Editor to enable owner-only workspace editing.
begin;
create or replace function public.quibly_edit_workspace(p_workspace_id uuid, p_name text, p_description text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  caller uuid := auth.uid();
  title text := btrim(coalesce(p_name, ''));
  details text := btrim(coalesce(p_description, ''));
  updated_id uuid;
begin
  if caller is null then
    raise exception 'Sign in required.' using errcode = '42501';
  end if;
  if char_length(title) not between 1 and 100 or char_length(details) > 1000 then
    raise exception 'Enter an event name (up to 100 characters) and description (up to 1000).' using errcode = '22023';
  end if;
  update public.event_workspaces set name = title, description = details
    where id = p_workspace_id and owner_id = caller returning id into updated_id;
  if updated_id is null then
    raise exception 'Only the event owner can edit this workspace.' using errcode = '42501';
  end if;
  return jsonb_build_object('workspace', public.event_workspace_view(updated_id, caller));
end;
$$;
revoke all on function public.quibly_edit_workspace(uuid, text, text) from public, anon;
grant execute on function public.quibly_edit_workspace(uuid, text, text) to authenticated;
commit;
