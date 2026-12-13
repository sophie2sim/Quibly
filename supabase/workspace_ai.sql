-- Run after concise_answers.sql. Existing workspaces keep concise replies.
begin;
alter table public.event_workspaces add column if not exists answer_mode text not null default 'concise'
  check(answer_mode in ('concise','conversational'));
create table if not exists public.event_ai_usage (
  workspace_id uuid not null references public.event_workspaces(id) on delete cascade,
  month date not null,
  requests integer not null default 0 check(requests>=0),
  primary key(workspace_id,month)
);
alter table public.event_ai_usage enable row level security;
revoke all on public.event_ai_usage from public,anon,authenticated;

create or replace function public.quibly_answer_settings(p_workspace_id uuid,p_mode text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare mode text; used integer; current_month date:=date_trunc('month',now() at time zone 'UTC')::date;
begin
  if not public.event_is_host(p_workspace_id,auth.uid()) then
    raise exception 'Only event hosts can change answer settings.' using errcode='42501';end if;
  select w.answer_mode into mode from public.event_workspaces w where w.id=p_workspace_id for update;
  if p_mode is not null then
    if p_mode not in ('concise','conversational') then raise exception 'Unknown answer mode.' using errcode='22023';end if;
    update public.event_workspaces set answer_mode=p_mode where id=p_workspace_id;
    mode:=p_mode;
  end if;
  select requests into used from public.event_ai_usage where workspace_id=p_workspace_id and month=current_month;
  return jsonb_build_object('mode',mode,'used',coalesce(used,0));
end;
$$;
revoke all on function public.quibly_answer_settings(uuid,text) from public,anon;
grant execute on function public.quibly_answer_settings(uuid,text) to authenticated;

-- Reserve an attempt BEFORE external inference. Only the server can supply the
-- organization-configured limit; a host or attendee cannot raise it in a request.
create or replace function public.quibly_reserve_ai_request(p_workspace_id uuid,p_question_id uuid,p_user uuid,p_limit integer)
returns boolean language plpgsql security definer set search_path='' as $$
declare current_month date:=date_trunc('month',now() at time zone 'UTC')::date; mode text; result integer;
begin
  select w.answer_mode into mode from public.event_workspaces w where w.id=p_workspace_id
    and exists(select 1 from public.event_members m where m.workspace_id=w.id and m.user_id=p_user) for update;
  if not found or not exists(select 1 from public.event_questions q where q.id=p_question_id and q.workspace_id=p_workspace_id
    and (q.user_id=p_user or public.event_is_host(p_workspace_id,p_user))) then
    raise exception 'Question unavailable.' using errcode='42501';end if;
  if mode<>'conversational' or p_limit is null or p_limit not between 1 and 100000 then return false;end if;
  if exists(select 1 from public.event_questions q where q.id=p_question_id and q.answer<>'' and
    (q.answer_kind='host' or q.answer_language is not null)) then return false;end if;
  insert into public.event_ai_usage(workspace_id,month,requests) values(p_workspace_id,current_month,1)
    on conflict(workspace_id,month) do update set requests=public.event_ai_usage.requests+1
      where public.event_ai_usage.requests<p_limit returning requests into result;
  return found;
end;
$$;
revoke all on function public.quibly_reserve_ai_request(uuid,uuid,uuid,integer) from public,anon,authenticated;
grant execute on function public.quibly_reserve_ai_request(uuid,uuid,uuid,integer) to service_role;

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
