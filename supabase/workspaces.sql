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

begin;
create table if not exists public.event_sources (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200),
  content text not null check (char_length(content) between 1 and 100000),
  kind text not null check (kind in ('text','link','image','document')),
  reference_url text not null default '' check (reference_url = '' or reference_url ~ '^https://'),
  published boolean not null default false,
  created_at timestamptz not null default now()
);
create table if not exists public.event_source_chunks (
  id bigint generated always as identity primary key,
  source_id uuid not null references public.event_sources(id) on delete cascade,
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  body text not null,
  search tsvector generated always as (to_tsvector('english', body)) stored
);
create index if not exists source_chunks_search on public.event_source_chunks using gin(search);
create index if not exists source_chunks_workspace on public.event_source_chunks(workspace_id);
create index if not exists event_sources_workspace on public.event_sources(workspace_id);
alter table public.event_sources enable row level security;
alter table public.event_source_chunks enable row level security;
revoke all on public.event_sources, public.event_source_chunks from public, anon, authenticated;
alter table public.event_questions add column if not exists answer_kind text not null default 'host';
alter table public.event_questions add column if not exists citations jsonb not null default '[]'::jsonb;

create or replace function public.quibly_knowledge(p_action text, p_workspace_id uuid, p_payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  source public.event_sources%rowtype;
  title_text text;
  content_text text;
  type_text text;
  url_text text;
  published_flag boolean;
  result jsonb;
  pos integer;
begin
  -- Lock the event to serialize source edits and question answering within it.
  perform 1 from public.event_workspaces w where w.id = p_workspace_id
    and public.event_is_host(w.id, auth.uid()) for update;
  if not found then
    raise exception 'Only event hosts can manage knowledge sources.' using errcode = '42501';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'Expected a JSON object.' using errcode = '22023';
  end if;
  if p_action = 'authorize_import' then return jsonb_build_object('ok', true); end if;
  if p_action = 'list' then
    select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'content', s.content,
      'kind', s.kind, 'url', s.reference_url, 'published', s.published, 'createdAt', s.created_at)
      order by s.created_at desc), '[]'::jsonb) into result from public.event_sources s where s.workspace_id = p_workspace_id;
    return jsonb_build_object('sources', result);
  end if;
  if p_action not in ('add','update','delete') then
    raise exception 'Unknown knowledge action.' using errcode = '22023';
  end if;
  if p_action <> 'add' then
    select * into source from public.event_sources where id = (p_payload->>'sourceId')::uuid and workspace_id = p_workspace_id;
    if not found then
      raise exception 'Source not found in this workspace.' using errcode = '22023';
    end if;
  end if;
  if p_action = 'delete' then
    delete from public.event_sources where id = source.id;
    return jsonb_build_object('ok', true);
  end if;
  title_text := btrim(coalesce(p_payload->>'title', source.title, ''));
  content_text := btrim(coalesce(p_payload->>'content', source.content, ''));
  type_text := coalesce(p_payload->>'kind', source.kind, '');
  url_text := coalesce(p_payload->>'url', source.reference_url, '');
  published_flag := case when p_action = 'add' then false else coalesce((p_payload->>'published')::boolean, source.published) end;
  if char_length(title_text) not between 1 and 200 or char_length(content_text) not between 1 and 100000
    or type_text not in ('text','link','image','document') or (url_text <> '' and url_text !~ '^https://') then
    raise exception 'Provide a title, supported source type, and up to 100,000 characters of readable text.' using errcode = '22023';
  end if;
  if p_action = 'add' then
    if (select count(*) from public.event_sources where workspace_id = p_workspace_id) >= 60 then
      raise exception 'This event has reached its limit of 60 sources. Remove an old source first.' using errcode = '22023';
    end if;
    insert into public.event_sources(workspace_id,title,content,kind,reference_url)
      values(p_workspace_id,title_text,content_text,type_text,url_text) returning * into source;
  else
    update public.event_sources set title=title_text, content=content_text, published=published_flag
      where id = source.id returning * into source;
  end if;
  delete from public.event_source_chunks where source_id = source.id;
  -- Overlapping, bounded text passages keep facts together while making retrieval local.
  if source.published then
    pos := 1;
    while pos <= char_length(source.content) loop
      insert into public.event_source_chunks(source_id,workspace_id,body)
        values(source.id, p_workspace_id, substring(source.content from pos for 1200));
      pos := pos + 1000;
    end loop;
  end if;
  return jsonb_build_object('source', jsonb_build_object('id',source.id,'title',source.title,'content',source.content,
    'kind',source.kind,'url',source.reference_url,'published',source.published,'createdAt',source.created_at));
end;
$$;
revoke all on function public.quibly_knowledge(text, uuid, jsonb) from public, anon;
grant execute on function public.quibly_knowledge(text, uuid, jsonb) to authenticated;

create or replace function public.event_source_answer()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  hit record;
  query tsquery;
begin
  if TG_OP = 'UPDATE' then
    new.answer_kind := 'host'; new.citations := '[]'::jsonb; return new;
  end if;
  query := plainto_tsquery('english', new.question);
  if numnode(query) = 0 then return new; end if;
  select c.body, s.id, s.title, s.reference_url into hit
    from public.event_source_chunks c join public.event_sources s on s.id = c.source_id
    where c.workspace_id = new.workspace_id and s.workspace_id = new.workspace_id and s.published and c.search @@ query
    order by ts_rank_cd(c.search, query) desc, c.id limit 1;
  if found then
    new.answer := hit.body;
    new.answer_kind := 'source';
    new.answered_at := now();
    new.citations := jsonb_build_array(jsonb_build_object('id',hit.id,'title',hit.title,'url',hit.reference_url));
  end if;
  return new;
end;
$$;
revoke all on function public.event_source_answer() from public, anon, authenticated;
drop trigger if exists event_question_source_answer on public.event_questions;
create trigger event_question_source_answer before insert or update of answer on public.event_questions for each row execute function public.event_source_answer();
commit;

begin;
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
    'knowledgeCount', (select count(*) from public.event_sources s where s.workspace_id=w.id and s.published),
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
          'author', q.author, 'answer', q.answer, 'answerKind', q.answer_kind, 'citations', q.citations, 'createdAt', q.created_at, 'answeredAt', q.answered_at)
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

commit;

-- Apply after knowledge.sql. Improves automatic matching and retries waiting questions.
begin;
create or replace function public.event_answer_terms(p_text text)
returns text[] language sql immutable set search_path = '' as $$
  with input as (select regexp_replace(lower(coalesce(p_text,'')), 'sign[ -]+up', 'signup', 'g') as value),
  words as (select parts[1] as word from input, regexp_matches(value, '[a-z]+|[0-9]+', 'g') as token(parts)),
  canonical as (
    select case word
      when 'address' then 'place'
      when 'addresses' then 'place'
      when 'advanced' then 'competitive'
      when 'attendee' then 'player'
      when 'attendees' then 'player'
      when 'begin' then 'time'
      when 'beginning' then 'time'
      when 'begins' then 'time'
      when 'birdie' then 'shuttle'
      when 'birdies' then 'shuttle'
      when 'cap' then 'capacity'
      when 'capacity' then 'capacity'
      when 'capped' then 'capacity'
      when 'charge' then 'fee'
      when 'charges' then 'fee'
      when 'close' then 'deadline'
      when 'closes' then 'deadline'
      when 'closing' then 'deadline'
      when 'competition' then 'competitive'
      when 'compete' then 'competitive'
      when 'competes' then 'competitive'
      when 'competing' then 'competitive'
      when 'competitive' then 'competitive'
      when 'cost' then 'fee'
      when 'costs' then 'fee'
      when 'cutoff' then 'deadline'
      when 'date' then 'time'
      when 'dates' then 'time'
      when 'day' then 'time'
      when 'days' then 'time'
      when 'deadline' then 'deadline'
      when 'deadlines' then 'deadline'
      when 'double' then 'double'
      when 'doubles' then 'double'
      when 'due' then 'deadline'
      when 'elite' then 'competitive'
      when 'end' then 'time'
      when 'ending' then 'time'
      when 'ends' then 'time'
      when 'enroll' then 'registration'
      when 'entry' then 'registration'
      when 'fee' then 'fee'
      when 'fees' then 'fee'
      when 'finish' then 'time'
      when 'finishes' then 'time'
      when 'footwear' then 'footwear'
      when 'held' then 'place'
      when 'limit' then 'capacity'
      when 'limited' then 'capacity'
      when 'limits' then 'capacity'
      when 'located' then 'place'
      when 'location' then 'place'
      when 'locations' then 'place'
      when 'max' then 'capacity'
      when 'maximum' then 'capacity'
      when 'money' then 'fee'
      when 'open' then 'time'
      when 'opening' then 'time'
      when 'opens' then 'time'
      when 'pair' then 'double'
      when 'pairs' then 'double'
      when 'participant' then 'player'
      when 'participants' then 'player'
      when 'partner' then 'double'
      when 'partners' then 'double'
      when 'pay' then 'fee'
      when 'payment' then 'fee'
      when 'payments' then 'fee'
      when 'people' then 'player'
      when 'person' then 'player'
      when 'persons' then 'player'
      when 'player' then 'player'
      when 'players' then 'player'
      when 'price' then 'fee'
      when 'prices' then 'fee'
      when 'racket' then 'racket'
      when 'rackets' then 'racket'
      when 'racquet' then 'racket'
      when 'racquets' then 'racket'
      when 'register' then 'registration'
      when 'registered' then 'registration'
      when 'registering' then 'registration'
      when 'registration' then 'registration'
      when 'schedule' then 'time'
      when 'schedules' then 'time'
      when 'shoe' then 'footwear'
      when 'shoes' then 'footwear'
      when 'shuttle' then 'shuttle'
      when 'shuttlecock' then 'shuttle'
      when 'shuttlecocks' then 'shuttle'
      when 'shuttles' then 'shuttle'
      when 'signup' then 'registration'
      when 'sneaker' then 'footwear'
      when 'sneakers' then 'footwear'
      when 'sole' then 'footwear'
      when 'soles' then 'footwear'
      when 'start' then 'time'
      when 'starting' then 'time'
      when 'starts' then 'time'
      when 'time' then 'time'
      when 'times' then 'time'
      when 'venue' then 'place'
      when 'venues' then 'place'
      when 'when' then 'time'
      when 'where' then 'place'
      else case when char_length(word)>4 and right(word,1)='s' then left(word,-1) else word end end as term
    from words where word <> all(array['many','much','a','an','the','is','are','was','were','be','been','being','do','does','did','can','could','would','should','will','may','might','what','how','who','which','i','we','you','it','its','this','that','these','those','to','of','for','in','on','at','and','or','my','your','our','please','tell','me','about','from','there','any','some','information','info','details','detail','actual','exactly','exact','let','know','need','needs','required','want','wondering','happen','happens','take','takes','allowed','allow','permitted','available','play','played','playing','use','used','using','bring','brought','provide','provided','wear','wearing','worn','event','events','tournament','tournaments'])
  ), features as (
    select 'time' as term from input where value ~ '\d{1,2}(:\d{2})?\s*(a\.?m\.?|p\.?m\.?)'
    union all
    select 'time' as term from input where value ~ '\y(monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december)\y'
    union all
    select 'place' as term from input where value ~ '\y(road|rd|street|st|avenue|ave|boulevard|blvd|academy|hall|room|lot|gym|center|centre)\y'
    union all
    select 'fee' as term from input where value ~ '[$£€]\s*\d'
    union all
    select 'capacity' as term from input where value ~ 'how many' and value ~ '\y(players?|people|participants?|pairs?)\y'
    union all
    select 'fee' as term from input where value ~ 'how much'
  )
  select coalesce(array_agg(distinct term order by term), '{}'::text[]) from (select term from canonical union all select term from features) combined;
$$;
revoke all on function public.event_answer_terms(text) from public, anon, authenticated;

alter table public.event_source_chunks add column if not exists keywords text[] generated always as (public.event_answer_terms(body)) stored;
update public.event_source_chunks set body=body;
create index if not exists source_chunk_keywords on public.event_source_chunks using gin(keywords);

create or replace function public.event_best_answer(p_workspace uuid, p_question text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  hit record;
  needed text[];
  exact_key text := btrim(regexp_replace(lower(p_question), '[^[:alnum:]_]+', ' ', 'g'));
begin
  select answer into hit from public.event_topics where workspace_id=p_workspace and question_key=exact_key and answer<>'' limit 1;
  if found then return jsonb_build_object('answer',hit.answer,'answerKind','saved','citations','[]'::jsonb); end if;
  needed := public.event_answer_terms(p_question);
  if cardinality(needed)=0 then return null; end if;
  select c.body,s.id,s.title,s.reference_url into hit
    from public.event_source_chunks c join public.event_sources s on s.id=c.source_id
    where c.workspace_id=p_workspace and s.workspace_id=p_workspace and s.published and c.keywords @> needed
      and (not ('time'=any(needed)) or c.body ~* '\d{1,2}(:\d{2})?\s*(a\.?m\.?|p\.?m\.?)|\y(monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december|noon|midnight)\y')
      and (not ('place'=any(needed)) or c.body ~* '\y(venue|location|address|road|rd|street|st|avenue|ave|boulevard|blvd|academy|hall|room|lot|gym|center|centre)\y')
    order by case when 'time'=any(needed) and not ('deadline'=any(needed)) and 'deadline'=any(c.keywords) then 1 else 0 end,
      cardinality(c.keywords), char_length(c.body), c.id limit 1;
  if found then
    return jsonb_build_object('answer',hit.body,'answerKind','source','citations',jsonb_build_array(jsonb_build_object('id',hit.id,'title',hit.title,'url',hit.reference_url)));
  end if;
  select answer into hit from public.event_topics where workspace_id=p_workspace and answer<>'' and public.event_answer_terms(question)=needed order by id limit 1;
  if found then return jsonb_build_object('answer',hit.answer,'answerKind','saved','citations','[]'::jsonb); end if;
  return null;
end;
$$;
revoke all on function public.event_best_answer(uuid,text) from public, anon, authenticated;

create or replace function public.event_source_answer()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  result jsonb;
begin
  if TG_OP='UPDATE' and new.answer is distinct from old.answer then
    new.answer_kind:='host';new.citations:='[]'::jsonb;return new;
  end if;
  if new.answer<>'' then return new; end if;
  result:=public.event_best_answer(new.workspace_id,new.question);
  if result is not null then
    new.answer:=result->>'answer';new.answer_kind:=result->>'answerKind';
    new.answered_at:=now();new.citations:=result->'citations';
  end if;
  return new;
end;
$$;
revoke all on function public.event_source_answer() from public, anon, authenticated;

create or replace function public.quibly_knowledge(p_action text, p_workspace_id uuid, p_payload jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  source public.event_sources%rowtype;
  title_text text;
  content_text text;
  type_text text;
  url_text text;
  published_flag boolean;
  result jsonb;
  pos integer;
begin
  -- Lock the event to serialize source edits and question answering within it.
  perform 1 from public.event_workspaces w where w.id = p_workspace_id
    and public.event_is_host(w.id, auth.uid()) for update;
  if not found then
    raise exception 'Only event hosts can manage knowledge sources.' using errcode = '42501';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'Expected a JSON object.' using errcode = '22023';
  end if;
  if p_action = 'authorize_import' then return jsonb_build_object('ok', true); end if;
  if p_action = 'list' then
    select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title, 'content', s.content,
      'kind', s.kind, 'url', s.reference_url, 'published', s.published, 'createdAt', s.created_at)
      order by s.created_at desc), '[]'::jsonb) into result from public.event_sources s where s.workspace_id = p_workspace_id;
    return jsonb_build_object('sources', result);
  end if;
  if p_action not in ('add','update','delete') then
    raise exception 'Unknown knowledge action.' using errcode = '22023';
  end if;
  if p_action <> 'add' then
    select * into source from public.event_sources where id = (p_payload->>'sourceId')::uuid and workspace_id = p_workspace_id;
    if not found then
      raise exception 'Source not found in this workspace.' using errcode = '22023';
    end if;
  end if;
  if p_action = 'delete' then
    delete from public.event_sources where id = source.id;
    return jsonb_build_object('ok', true);
  end if;
  title_text := btrim(coalesce(p_payload->>'title', source.title, ''));
  content_text := btrim(coalesce(p_payload->>'content', source.content, ''));
  type_text := coalesce(p_payload->>'kind', source.kind, '');
  url_text := coalesce(p_payload->>'url', source.reference_url, '');
  published_flag := case when p_action = 'add' then false else coalesce((p_payload->>'published')::boolean, source.published) end;
  if char_length(title_text) not between 1 and 200 or char_length(content_text) not between 1 and 100000
    or type_text not in ('text','link','image','document') or (url_text <> '' and url_text !~ '^https://') then
    raise exception 'Provide a title, supported source type, and up to 100,000 characters of readable text.' using errcode = '22023';
  end if;
  if p_action = 'add' then
    if (select count(*) from public.event_sources where workspace_id = p_workspace_id) >= 60 then
      raise exception 'This event has reached its limit of 60 sources. Remove an old source first.' using errcode = '22023';
    end if;
    insert into public.event_sources(workspace_id,title,content,kind,reference_url)
      values(p_workspace_id,title_text,content_text,type_text,url_text) returning * into source;
  else
    update public.event_sources set title=title_text, content=content_text, published=published_flag
      where id = source.id returning * into source;
  end if;
  delete from public.event_source_chunks where source_id = source.id;
  -- Overlapping, bounded text passages keep facts together while making retrieval local.
  if source.published then
    pos := 1;
    while pos <= char_length(source.content) loop
      insert into public.event_source_chunks(source_id,workspace_id,body)
        values(source.id, p_workspace_id, substring(source.content from pos for 1200));
      pos := pos + 1000;
    end loop;
  end if;
  if source.published then
    update public.event_questions set answer=answer where workspace_id=p_workspace_id and answer='';
  end if;
  return jsonb_build_object('source', jsonb_build_object('id',source.id,'title',source.title,'content',source.content,
    'kind',source.kind,'url',source.reference_url,'published',source.published,'createdAt',source.created_at));
end;
$$;
revoke all on function public.quibly_knowledge(text, uuid, jsonb) from public, anon;
grant execute on function public.quibly_knowledge(text, uuid, jsonb) to authenticated;



create or replace function public.event_retry_approved_answer()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.answer<>'' and new.answer is distinct from old.answer then
    update public.event_questions set answer=answer where workspace_id=new.workspace_id and topic_id=new.id and answer='';
  end if;
  return new;
end;
$$;
revoke all on function public.event_retry_approved_answer() from public, anon, authenticated;
drop trigger if exists event_topic_retry_approved on public.event_topics;
create trigger event_topic_retry_approved after update of answer on public.event_topics for each row execute function public.event_retry_approved_answer();
-- Retry only unanswered questions; do not rewrite historical replies.
update public.event_questions set answer=answer where answer='';
commit;
