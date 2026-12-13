-- Run AFTER semantic_search.sql. Preserves historical replies and all source text.
begin;
create or replace function public.event_evidence_text(p_text text)
returns text language sql immutable set search_path='' as $$
  select btrim(regexp_replace(replace(coalesce(p_text,''),chr(160),' '),'[[:space:]]+',' ','g'));
$$;
revoke all on function public.event_evidence_text(text) from public,anon,authenticated;
alter table public.event_questions add column if not exists answer_language text;
alter table public.event_source_chunks add column if not exists embedding_revision text not null default 'original';

-- Source search is now followed by grounded, concise answer generation.
-- Do not let the old trigger write a full passage before that step happens.
create or replace function public.event_best_answer(p_workspace uuid,p_question text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare approved text;
begin
  select answer into approved from public.event_topics where workspace_id=p_workspace
    and question_key=btrim(regexp_replace(lower(p_question),'[^[:alnum:]_]+',' ','g')) and answer<>'' limit 1;
  if found then return jsonb_build_object('answer',approved,'answerKind','saved','citations','[]'::jsonb);end if;
  return null;
end;
$$;
revoke all on function public.event_best_answer(uuid,text) from public,anon,authenticated;

create or replace function public.quibly_short_answer_context(p_workspace_id uuid,p_question_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare q public.event_questions%rowtype; approved text;
begin
  perform public.quibly_get_question_text(p_workspace_id,p_question_id);
  select * into q from public.event_questions where id=p_question_id and workspace_id=p_workspace_id;
  select answer into approved from public.event_topics where id=q.topic_id;
  return jsonb_build_object('sourceStatus',jsonb_build_object(
      'published',(select count(*) from public.event_sources where workspace_id=p_workspace_id and published),
      'drafts',(select count(*) from public.event_sources where workspace_id=p_workspace_id and not published),
      'passages',(select count(*) from public.event_source_chunks c join public.event_sources s on s.id=c.source_id where c.workspace_id=p_workspace_id and s.published),
      'indexed',(select count(*) from public.event_source_chunks c join public.event_sources s on s.id=c.source_id where c.workspace_id=p_workspace_id and s.published and c.embedding is not null)),
    'userId',auth.uid(),'question',q.question,'answer',q.answer,
    'savedAnswer',coalesce(approved,''),'finished',q.answer<>'' and (q.answer_kind='host' or q.answer_language is not null));
end;
$$;
revoke all on function public.quibly_short_answer_context(uuid,uuid) from public,anon;
grant execute on function public.quibly_short_answer_context(uuid,uuid) to authenticated;

-- This RPC is server-only. Browsers cannot submit AI-written answers directly.
create or replace function public.quibly_save_short_answer(p_workspace_id uuid,p_question_id uuid,p_user uuid,
  p_answer text,p_language text,p_evidence jsonb,p_expected_answer text,p_saved_answer text)
returns boolean language plpgsql security definer set search_path='' as $$
declare q public.event_questions%rowtype; item jsonb; passage record; approved text;
  v_citations jsonb:='[]'::jsonb; used_saved boolean:=false;
begin
  perform 1 from public.event_workspaces w where w.id=p_workspace_id and exists(
    select 1 from public.event_members m where m.workspace_id=w.id and m.user_id=p_user) for update;
  if not found then raise exception 'Workspace unavailable.' using errcode='42501';end if;
  select * into q from public.event_questions where id=p_question_id and workspace_id=p_workspace_id;
  if not found or (q.user_id<>p_user and not public.event_is_host(p_workspace_id,p_user)) then
    raise exception 'Question unavailable.' using errcode='42501';end if;
  -- Do not overwrite a host reply or another completed request while inference ran.
  if q.answer is distinct from p_expected_answer or (q.answer<>'' and (q.answer_kind='host' or q.answer_language is not null)) then return false;end if;
  if p_answer is null or char_length(btrim(p_answer)) not between 1 and 400 or p_language is null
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
revoke all on function public.quibly_save_short_answer(uuid,uuid,uuid,text,text,jsonb,text,text) from public,anon,authenticated;
grant execute on function public.quibly_save_short_answer(uuid,uuid,uuid,text,text,jsonb,text,text) to service_role;

-- Turn off the old client RPC that saves entire passages. This prevents older
-- tabs from continuing to create long replies after upgrading the backend.
revoke execute on function public.quibly_apply_semantic_answer(uuid,uuid,bigint,text) from authenticated;

create or replace function public.quibly_embedding_batch(p_workspace_id uuid,p_limit integer default 20)
returns table(chunk_id bigint,body text) language plpgsql stable security definer set search_path='' as $$
begin
  if auth.uid() is null or not public.event_is_host(p_workspace_id,auth.uid()) then
    raise exception 'Only event hosts can prepare knowledge.' using errcode='42501';end if;
  return query select c.id,c.body from public.event_source_chunks c
    join public.event_sources s on s.id=c.source_id and s.workspace_id=c.workspace_id
    where c.workspace_id=p_workspace_id and s.published and (c.embedding is null or c.embedding_revision<>'english-v1')
    order by c.id limit least(greatest(coalesce(p_limit,3),1),3);
end;
$$;
create or replace function public.quibly_store_embedding(p_chunk_id bigint,p_embedding text)
returns boolean language plpgsql security definer set search_path='' as $$
declare target_workspace uuid;
begin
  select c.workspace_id into target_workspace from public.event_source_chunks c
    join public.event_sources s on s.id=c.source_id and s.workspace_id=c.workspace_id where c.id=p_chunk_id and s.published;
  if target_workspace is null or auth.uid() is null or not public.event_is_host(target_workspace,auth.uid()) then
    raise exception 'Only hosts can prepare this passage.' using errcode='42501';end if;
  update public.event_source_chunks set embedding=p_embedding::extensions.vector(384),embedding_revision='english-v1' where id=p_chunk_id;
  return found;
end;
$$;
-- Re-index old passages once, without deleting sources or touching chat history.
update public.event_source_chunks set embedding=null where embedding_revision<>'english-v1' and embedding is not null;
commit;
