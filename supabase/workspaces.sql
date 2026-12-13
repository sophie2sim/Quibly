-- Event workspace backend. Run this entire file in the Supabase SQL Editor.
-- Safe to rerun. Local Python data and the older reply_rules table are untouched.
begin;

create table if not exists public.event_workspaces (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 100),
  description text not null default '' check (char_length(description) <= 1000),
  invite_code text not null unique default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10)),
  created_at timestamptz not null default now()
);
create table if not exists public.event_members (
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (workspace_id, user_id)
);
create index if not exists event_members_user on public.event_members(user_id);
create table if not exists public.event_topics (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  question_key text not null,
  question text not null check (char_length(question) between 1 and 500),
  answer text not null default '' check (char_length(answer) <= 5000),
  unique (workspace_id, question_key)
);
create table if not exists public.event_questions (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  topic_id uuid not null references public.event_topics(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  author text not null,
  question text not null check (char_length(question) between 1 and 500),
  answer text not null default '' check (char_length(answer) <= 5000),
  created_at timestamptz not null default now(),
  answered_at timestamptz
);
create index if not exists event_questions_workspace on public.event_questions(workspace_id, created_at);
create index if not exists event_questions_topic on public.event_questions(topic_id);

-- No browser table access. The RPC below is the only client-facing entry point;
-- every operation checks auth.uid(), membership, and owner privileges server-side.
alter table public.event_workspaces enable row level security;
alter table public.event_members enable row level security;
alter table public.event_topics enable row level security;
alter table public.event_questions enable row level security;
revoke all on public.event_workspaces, public.event_members, public.event_topics, public.event_questions from anon, authenticated;

alter table public.event_members add column if not exists is_cohost boolean not null default false;
create or replace function public.event_is_host(p_workspace uuid, p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from public.event_workspaces w
    join public.event_members m on m.workspace_id = w.id and m.user_id = p_user
    where w.id = p_workspace and (w.owner_id = p_user or m.is_cohost));
$$;
revoke all on function public.event_is_host(uuid, uuid) from public, anon, authenticated;

create or replace function public.event_workspace_view(p_workspace uuid, p_user uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', w.id, 'ownerId', w.owner_id, 'name', w.name, 'description', w.description,
    'code', case when public.event_is_host(w.id, p_user) then w.invite_code else null end,
    'isOwner', w.owner_id = p_user,
    'isHost', public.event_is_host(w.id, p_user),
    'role', case when w.owner_id = p_user then 'owner' when public.event_is_host(w.id, p_user) then 'cohost' else 'member' end,
    'members', case when w.owner_id = p_user then coalesce((
      select jsonb_agg(jsonb_build_object('id', m.user_id, 'email', u.email,
        'role', case when m.user_id = w.owner_id then 'owner' when m.is_cohost then 'cohost' else 'member' end) order by u.email)
      from public.event_members m join auth.users u on u.id = m.user_id where m.workspace_id = w.id
    ), '[]'::jsonb) else '[]'::jsonb end,
    'memberCount', (select count(*) from public.event_members m where m.workspace_id = w.id),
    'faqs', coalesce((
      select jsonb_agg(jsonb_build_object('id', f.id, 'question', f.question, 'answer', f.answer, 'count', f.ask_count) order by f.ask_count desc, f.id)
      from (
        select t.id, t.question, t.answer, count(*) as ask_count
        from public.event_topics t join public.event_questions q on q.topic_id = t.id
        where t.workspace_id = w.id and t.answer <> ''
        group by t.id having count(*) >= 8 and count(distinct q.user_id) >= 2
      ) f
    ), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(
        jsonb_build_object('id', q.id, 'topicId', q.topic_id, 'text', q.question,
          'author', q.author, 'answer', q.answer, 'createdAt', q.created_at, 'answeredAt', q.answered_at)
        || case when public.event_is_host(w.id, p_user) then jsonb_build_object('suggestion', t.answer) else '{}'::jsonb end
        order by q.created_at, q.id)
      from public.event_questions q join public.event_topics t on t.id = q.topic_id
      where q.workspace_id = w.id and (public.event_is_host(w.id, p_user) or q.user_id = p_user)
    ), '[]'::jsonb)
  ) from public.event_workspaces w where w.id = p_workspace
    and exists (select 1 from public.event_members m where m.workspace_id = w.id and m.user_id = p_user);
$$;
-- The projection helper cannot be called with an impersonated user ID.
revoke all on function public.event_workspace_view(uuid, uuid) from public, anon, authenticated;

create or replace function public.quickreply_workspaces(p_action text, p_payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  caller uuid := auth.uid();
  event public.event_workspaces%rowtype;
  q public.event_questions%rowtype;
  topic uuid;
  body text;
  title text;
  details text;
  v_question_key text;
  result jsonb;
begin
  if caller is null then
    raise exception 'Sign in required.' using errcode = '42501';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'Expected a JSON object.' using errcode = '22023';
  end if;
  if p_action = 'list' then
    select coalesce(jsonb_agg(public.event_workspace_view(w.id, caller) order by w.created_at, w.id), '[]'::jsonb)
      into result from public.event_workspaces w
      join public.event_members m on m.workspace_id = w.id and m.user_id = caller;
    return jsonb_build_object('workspaces', result);
  elsif p_action = 'create' then
    title := btrim(coalesce(p_payload->>'name', ''));
    details := btrim(coalesce(p_payload->>'description', ''));
    if char_length(title) not between 1 and 100 or char_length(details) > 1000 then
      raise exception 'Enter an event name (up to 100 characters) and description (up to 1000).' using errcode = '22023';
    end if;
    insert into public.event_workspaces(owner_id, name, description) values(caller, title, details) returning * into event;
    insert into public.event_members(workspace_id, user_id) values(event.id, caller);
  elsif p_action = 'join' then
    select * into event from public.event_workspaces
      where invite_code = upper(btrim(coalesce(p_payload->>'code', ''))) for update;
    if not found then
      raise exception 'No event found with that invite code.' using errcode = '22023';
    end if;
    insert into public.event_members(workspace_id, user_id) values(event.id, caller) on conflict do nothing;
  elsif p_action in ('ask', 'answer') then
    -- Lock the event to serialize topic creation and answer updates for this event.
    select w.* into event from public.event_workspaces w
      where w.id = (p_payload->>'workspaceId')::uuid
      and exists (select 1 from public.event_members m where m.workspace_id = w.id and m.user_id = caller)
      for update;
    if not found then
      raise exception 'Workspace unavailable. Join with an invite code first.' using errcode = '42501';
    end if;
    if p_action = 'ask' then
      body := btrim(coalesce(p_payload->>'text', ''));
      v_question_key := btrim(regexp_replace(lower(body), '[^[:alnum:]_]+', ' ', 'g'));
      if char_length(body) not between 1 and 500 or v_question_key = '' then
        raise exception 'Enter a question containing words, up to 500 characters.' using errcode = '22023';
      end if;
      insert into public.event_topics(workspace_id, question_key, question) values(event.id, v_question_key, body)
        on conflict (workspace_id, question_key) do update set question_key = excluded.question_key returning id into topic;
      insert into public.event_questions(workspace_id, topic_id, user_id, author, question)
        values(event.id, topic, caller, coalesce(auth.jwt()->>'email', 'Attendee'), body);
    else
      if not public.event_is_host(event.id, caller) then
        raise exception 'Only hosts can approve answers.' using errcode = '42501';
      end if;
      body := btrim(coalesce(p_payload->>'answer', ''));
      if char_length(body) not between 1 and 5000 then
        raise exception 'Enter an answer of up to 5000 characters.' using errcode = '22023';
      end if;
      select * into q from public.event_questions
        where id = (p_payload->>'questionId')::uuid and workspace_id = event.id;
      if not found then
        raise exception 'Question not found.' using errcode = '22023';
      end if;
      update public.event_questions set answer = body, answered_at = now() where id = q.id;
      update public.event_topics set answer = body where id = q.topic_id;
    end if;
  else
    raise exception 'Unknown workspace action.' using errcode = '22023';
  end if;
  return jsonb_build_object('workspace', public.event_workspace_view(event.id, caller));
end;
$$;
revoke all on function public.quickreply_workspaces(text, jsonb) from public, anon;
grant execute on function public.quickreply_workspaces(text, jsonb) to authenticated;
commit;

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
    where id = p_workspace_id and public.event_is_host(id, caller) returning id into updated_id;
  if updated_id is null then
    raise exception 'Only hosts can edit this workspace.' using errcode = '42501';
  end if;
  return jsonb_build_object('workspace', public.event_workspace_view(updated_id, caller));
end;
$$;
revoke all on function public.quibly_edit_workspace(uuid, text, text) from public, anon;
grant execute on function public.quibly_edit_workspace(uuid, text, text) to authenticated;
commit;

begin;
create or replace function public.quibly_set_cohost(p_workspace_id uuid, p_user_id uuid, p_is_cohost boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  caller uuid := auth.uid();
  event public.event_workspaces%rowtype;
begin
  if caller is null then
    raise exception 'Sign in required.' using errcode = '42501';
  end if;
  select * into event from public.event_workspaces where id = p_workspace_id and owner_id = caller for update;
  if not found then
    raise exception 'Only the creator can manage co-hosts.' using errcode = '42501';
  end if;
  if p_user_id = event.owner_id or p_is_cohost is null then
    raise exception 'Choose another workspace member and a valid co-host role.' using errcode = '22023';
  end if;
  update public.event_members set is_cohost = p_is_cohost where workspace_id = event.id and user_id = p_user_id;
  if not found then
    raise exception 'That person must join this workspace first.' using errcode = '22023';
  end if;
  return jsonb_build_object('workspace', public.event_workspace_view(event.id, caller));
end;
$$;
revoke all on function public.quibly_set_cohost(uuid, uuid, boolean) from public, anon;
grant execute on function public.quibly_set_cohost(uuid, uuid, boolean) to authenticated;
commit;
