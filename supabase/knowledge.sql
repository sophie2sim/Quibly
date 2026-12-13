-- Apply after workspaces.sql/cohosts.sql. Preserves existing events and chat.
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
