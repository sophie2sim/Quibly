-- Apply AFTER workspaces.sql, cohosts.sql, knowledge.sql, and automatic_answers.sql.
-- Adds semantic embeddings to the existing event_source_chunks table.
-- Model: Supabase Edge Runtime gte-small (384 dimensions).
begin;

create extension if not exists vector with schema extensions;

alter table public.event_source_chunks
  add column if not exists embedding extensions.vector(384);

create index if not exists event_source_chunks_embedding_hnsw
  on public.event_source_chunks using hnsw (embedding extensions.vector_cosine_ops)
  where embedding is not null;

-- Return the actual question text only to a workspace member who owns the question,
-- or to a host. This prevents the browser from embedding arbitrary private questions.
create or replace function public.quibly_get_question_text(p_workspace_id uuid, p_question_id uuid)
returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  q public.event_questions%rowtype;
begin
  if auth.uid() is null or not exists (
    select 1 from public.event_members m
    where m.workspace_id = p_workspace_id and m.user_id = auth.uid()
  ) then
    raise exception 'Workspace unavailable.' using errcode = '42501';
  end if;
  select * into q from public.event_questions
    where id = p_question_id and workspace_id = p_workspace_id;
  if not found or (q.user_id <> auth.uid() and not public.event_is_host(p_workspace_id, auth.uid())) then
    raise exception 'Question unavailable.' using errcode = '42501';
  end if;
  return q.question;
end;
$$;

-- Host-only batch of published passages that still need embeddings.
create or replace function public.quibly_embedding_batch(p_workspace_id uuid, p_limit integer default 20)
returns table(chunk_id bigint, body text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not public.event_is_host(p_workspace_id, auth.uid()) then
    raise exception 'Only event hosts can prepare knowledge.' using errcode = '42501';
  end if;
  return query
    select c.id, c.body
    from public.event_source_chunks c
    join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id
    where c.workspace_id = p_workspace_id and s.published and c.embedding is null
    order by c.id
    limit least(greatest(coalesce(p_limit, 20), 1), 20);
end;
$$;

-- Store one embedding. The caller must be a host of the chunk's workspace.
create or replace function public.quibly_store_embedding(p_chunk_id bigint, p_embedding text)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  target_workspace uuid;
begin
  select c.workspace_id into target_workspace
  from public.event_source_chunks c
  join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id
  where c.id = p_chunk_id and s.published;
  if target_workspace is null or auth.uid() is null or not public.event_is_host(target_workspace, auth.uid()) then
    raise exception 'Only hosts can prepare this passage.' using errcode = '42501';
  end if;
  update public.event_source_chunks
    set embedding = p_embedding::extensions.vector(384)
    where id = p_chunk_id;
  return found;
end;
$$;

create or replace function public.quibly_embedding_status(p_workspace_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  total_count integer;
  ready_count integer;
begin
  if auth.uid() is null or not public.event_is_host(p_workspace_id, auth.uid()) then
    raise exception 'Only event hosts can view preparation status.' using errcode = '42501';
  end if;
  select count(*), count(*) filter (where c.embedding is not null)
    into total_count, ready_count
  from public.event_source_chunks c
  join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id
  where c.workspace_id = p_workspace_id and s.published;
  return jsonb_build_object('total', total_count, 'ready', ready_count, 'pending', total_count-ready_count);
end;
$$;

-- Hybrid retrieval: vector similarity + PostgreSQL full-text search, fused with RRF.
-- Workspace membership and publication are checked inside the database function.
create or replace function public.quibly_semantic_candidates(
  p_workspace_id uuid,
  p_question_id uuid,
  p_embedding text,
  p_match_count integer default 8
)
returns table(
  chunk_id bigint,
  body text,
  source_id uuid,
  title text,
  reference_url text,
  semantic_similarity real,
  keyword_rank bigint,
  hybrid_score double precision
)
language plpgsql stable security definer set search_path = '' as $$
declare
  question_text text;
  query_vector extensions.vector(384);
begin
  question_text := public.quibly_get_question_text(p_workspace_id, p_question_id);
  query_vector := p_embedding::extensions.vector(384);
  return query
    with eligible as (
      select c.id, c.body, c.source_id, s.title, s.reference_url, c.embedding, c.search
      from public.event_source_chunks c
      join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id
      where c.workspace_id = p_workspace_id and s.published
    ),
    semantic as (
      select e.id, (1 - (e.embedding operator(extensions.<=>) query_vector))::real as similarity,
        row_number() over (order by e.embedding operator(extensions.<=>) query_vector, e.id) as rank_no
      from eligible e
      where e.embedding is not null
      order by e.embedding operator(extensions.<=>) query_vector, e.id
      limit 20
    ),
    keyword as (
      select e.id,
        row_number() over (order by ts_rank_cd(e.search, plainto_tsquery('english', question_text)) desc, e.id) as rank_no
      from eligible e
      where numnode(plainto_tsquery('english', question_text)) > 0
        and e.search @@ plainto_tsquery('english', question_text)
      order by ts_rank_cd(e.search, plainto_tsquery('english', question_text)) desc, e.id
      limit 20
    ),
    fused as (
      select coalesce(s.id, k.id) as id,
        s.similarity,
        k.rank_no as keyword_rank,
        coalesce(1.0 / (60 + s.rank_no), 0.0) + coalesce(1.0 / (60 + k.rank_no), 0.0) as score
      from semantic s full outer join keyword k on k.id = s.id
    )
    , matched as (
      select e.id, e.body, e.source_id, e.title, e.reference_url,
        coalesce(f.similarity,0)::real as similarity, f.keyword_rank, f.score::double precision as score
      from fused f join eligible e on e.id=f.id
      order by f.score desc,f.similarity desc nulls last,e.id
      limit case when exists(select 1 from eligible where embedding is null) then 4 else 8 end
    ), unprepared as (
      select e.*,row_number() over(partition by e.source_id order by e.id) as source_position
      from eligible e where e.embedding is null and not exists(select 1 from matched m where m.id=e.id)
    ), candidates as (
      select m.id,m.body,m.source_id,m.title,m.reference_url,m.similarity,m.keyword_rank,m.score from matched m
      union all
      select u.id,u.body,u.source_id,u.title,u.reference_url,0::real,null::bigint,0::double precision
      from (select * from unprepared order by source_position,id limit 8) u
    )
    select c.id,c.body,c.source_id,c.title,c.reference_url,c.similarity,c.keyword_rank,c.score
    from candidates c order by c.score desc,c.similarity desc,c.id
    limit least(greatest(coalesce(p_match_count,8),1),8);
end;
$$;

-- Remove the previous version, which trusted a caller-supplied similarity score.
drop function if exists public.quibly_apply_semantic_answer(uuid, uuid, bigint, real);

-- Verify the actual similarity inside the database before applying an answer.
create or replace function public.quibly_apply_semantic_answer(
  p_workspace_id uuid,
  p_question_id uuid,
  p_chunk_id bigint,
  p_embedding text
)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  q public.event_questions%rowtype;
  passage record;
  query_vector extensions.vector(384);
  actual_similarity real;
begin
  select * into q from public.event_questions
    where id = p_question_id and workspace_id = p_workspace_id;

  if not found or auth.uid() is null or
    (q.user_id <> auth.uid() and not public.event_is_host(p_workspace_id, auth.uid())) then
    raise exception 'Question unavailable.' using errcode = '42501';
  end if;

  if q.answer <> '' then return false; end if;

  query_vector := p_embedding::extensions.vector(384);

  select c.body, s.id, s.title, s.reference_url,
    (1 - (c.embedding operator(extensions.<=>) query_vector))::real as similarity
  into passage
  from public.event_source_chunks c
  join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id
  where c.id = p_chunk_id
    and c.workspace_id = p_workspace_id
    and s.published
    and c.embedding is not null;

  if not found then return false; end if;

  actual_similarity := passage.similarity;

  if actual_similarity < 0.60 then return false; end if;

  update public.event_questions
  set answer = passage.body,
      answer_kind = 'source',
      answered_at = now(),
      citations = jsonb_build_array(jsonb_build_object(
        'id', passage.id, 'title', passage.title, 'url', passage.reference_url
      ))
  where id = p_question_id and workspace_id = p_workspace_id and answer = '';

  return found;
end;
$$;

-- Preserve the source classification when the semantic-search RPC applies a cited passage.
create or replace function public.event_source_answer()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  result jsonb;
begin
  if TG_OP = 'UPDATE' and new.answer is distinct from old.answer then
    if new.answer_kind = 'source' and jsonb_typeof(new.citations) = 'array'
       and jsonb_array_length(new.citations) > 0 then
      return new;
    end if;
    new.answer_kind := 'host';
    new.citations := '[]'::jsonb;
    return new;
  end if;
  if new.answer <> '' then return new; end if;
  result := public.event_best_answer(new.workspace_id, new.question);
  if result is not null then
    new.answer := result->>'answer';
    new.answer_kind := result->>'answerKind';
    new.answered_at := now();
    new.citations := result->'citations';
  end if;
  return new;
end;
$$;

revoke all on function public.quibly_get_question_text(uuid, uuid) from public, anon;
revoke all on function public.quibly_embedding_batch(uuid, integer) from public, anon;
revoke all on function public.quibly_store_embedding(bigint, text) from public, anon;
revoke all on function public.quibly_embedding_status(uuid) from public, anon;
revoke all on function public.quibly_semantic_candidates(uuid, uuid, text, integer) from public, anon;
revoke all on function public.quibly_apply_semantic_answer(uuid, uuid, bigint, text) from public, anon;grant execute on function public.quibly_get_question_text(uuid, uuid) to authenticated;
grant execute on function public.quibly_embedding_batch(uuid, integer) to authenticated;
grant execute on function public.quibly_store_embedding(bigint, text) to authenticated;
grant execute on function public.quibly_embedding_status(uuid) to authenticated;
grant execute on function public.quibly_semantic_candidates(uuid, uuid, text, integer) to authenticated;
grant execute on function public.quibly_apply_semantic_answer(uuid, uuid, bigint, text) to authenticated;
commit;
