-- Apply after workspace_ai.sql. No source deletion, re-indexing, or chat reset.
begin;
create or replace function public.event_evidence_text(p_text text)
returns text language sql immutable set search_path='' as $$
  select btrim(regexp_replace(replace(coalesce(p_text,''),chr(160),' '),'[[:space:]]+',' ','g'));
$$;
revoke all on function public.event_evidence_text(text) from public,anon,authenticated;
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
create or replace function public.quibly_short_answer_context(p_workspace_id uuid,p_question_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare q public.event_questions%rowtype; approved text;
begin
  perform public.quibly_get_question_text(p_workspace_id,p_question_id);
  select * into q from public.event_questions where id=p_question_id and workspace_id=p_workspace_id;
  select answer into approved from public.event_topics where id=q.topic_id;
  return jsonb_build_object('answerMode',(select answer_mode from public.event_workspaces where id=p_workspace_id),'sourceStatus',jsonb_build_object(
      'published',(select count(*) from public.event_sources where workspace_id=p_workspace_id and published),
      'drafts',(select count(*) from public.event_sources where workspace_id=p_workspace_id and not published),
      'passages',(select count(*) from public.event_source_chunks c join public.event_sources s on s.id=c.source_id where c.workspace_id=p_workspace_id and s.published),
      'indexed',(select count(*) from public.event_source_chunks c join public.event_sources s on s.id=c.source_id where c.workspace_id=p_workspace_id and s.published and c.embedding is not null)),
    'userId',auth.uid(),'question',q.question,'answer',q.answer,
    'savedAnswer',coalesce(approved,''),'finished',q.answer<>'' and (q.answer_kind='host' or q.answer_language is not null));
end;
$$;
create or replace function public.quibly_save_short_answer(p_workspace_id uuid,p_question_id uuid,p_user uuid,
  p_answer text,p_language text,p_evidence jsonb,p_expected_answer text,p_saved_answer text)
returns boolean language plpgsql security definer set search_path='' as $$
declare q public.event_questions%rowtype; item jsonb; passage record; approved text;
  v_citations jsonb:='[]'::jsonb; used_saved boolean:=false; answer_limit integer;
begin
  perform 1 from public.event_workspaces w where w.id=p_workspace_id and exists(
    select 1 from public.event_members m where m.workspace_id=w.id and m.user_id=p_user) for update;
  if not found then raise exception 'Workspace unavailable.' using errcode='42501';end if;
  select * into q from public.event_questions where id=p_question_id and workspace_id=p_workspace_id;
  if not found or (q.user_id<>p_user and not public.event_is_host(p_workspace_id,p_user)) then
    raise exception 'Question unavailable.' using errcode='42501';end if;
  -- Do not overwrite a host reply or another completed request while inference ran.
  if q.answer is distinct from p_expected_answer or (q.answer<>'' and (q.answer_kind='host' or q.answer_language is not null)) then return false;end if;
  select case when w.answer_mode='conversational' then 1000 else 400 end into answer_limit from public.event_workspaces w where w.id=p_workspace_id;
  if p_answer is null or char_length(btrim(p_answer)) not between 1 and answer_limit or p_language is null
    or p_language<>all(array['en','es','fr','de','it','pt','zh-Hans','zh-Hant','ja','ko','hi','ar','id','ms','ta','th','vi'])
    or jsonb_typeof(p_evidence) is distinct from 'array' or jsonb_array_length(p_evidence) not between 1 and 8 then
    raise exception 'Invalid answer.' using errcode='22023';end if;
  for item in select value from jsonb_array_elements(p_evidence) loop
    if char_length(coalesce(item->>'quote',''))<3 then return false;end if;
    if item->>'id'='saved' then
      select answer into approved from public.event_topics where id=q.topic_id and workspace_id=p_workspace_id;
      if approved='' or approved is distinct from p_saved_answer or strpos(public.event_evidence_text(approved),public.event_evidence_text(item->>'quote'))=0 then return false;end if;
      used_saved:=true;
    else
      select c.body,s.id,s.title,s.reference_url into passage from public.event_source_chunks c
        join public.event_sources s on s.id=c.source_id and s.workspace_id=c.workspace_id
        where c.id=(item->>'id')::bigint and c.workspace_id=p_workspace_id and s.published;
      -- Recheck publication and exact evidence after the model returns.
      if not found or strpos(public.event_evidence_text(passage.body),public.event_evidence_text(item->>'quote'))=0 then return false;end if;
      if not v_citations @> jsonb_build_array(jsonb_build_object('id',passage.id)) then
        v_citations:=v_citations||jsonb_build_array(jsonb_build_object('id',passage.id,'title',passage.title,'url',passage.reference_url));
      end if;
    end if;
  end loop;
  update public.event_questions set answer=btrim(p_answer),answered_at=now() where id=q.id;
  -- Set metadata separately, after the existing answer-update trigger runs.
  update public.event_questions set answer_language=p_language,citations=v_citations,
    answer_kind=case when jsonb_array_length(v_citations)>0 then 'source' when used_saved then 'saved' else 'source' end where id=q.id;
  return true;
end;
$$;
commit;
