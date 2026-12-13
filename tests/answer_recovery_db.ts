import {PGlite} from 'npm:@electric-sql/pglite@0.3.14';
import {vector} from 'npm:@electric-sql/pglite@0.3.14/vector';
const db=new PGlite({extensions:{vector}});const root=new URL('../',import.meta.url);
// Fixture: retrieval function before the recovery upgrade.
const legacyCandidates="create or replace function public.quibly_semantic_candidates(\n  p_workspace_id uuid,\n  p_question_id uuid,\n  p_embedding text,\n  p_match_count integer default 8\n)\nreturns table(\n  chunk_id bigint,\n  body text,\n  source_id uuid,\n  title text,\n  reference_url text,\n  semantic_similarity real,\n  keyword_rank bigint,\n  hybrid_score double precision\n)\nlanguage plpgsql stable security definer set search_path = '' as $$\ndeclare\n  question_text text;\n  query_vector extensions.vector(384);\nbegin\n  question_text := public.quibly_get_question_text(p_workspace_id, p_question_id);\n  query_vector := p_embedding::extensions.vector(384);\n  return query\n    with eligible as (\n      select c.id, c.body, c.source_id, s.title, s.reference_url, c.embedding, c.search\n      from public.event_source_chunks c\n      join public.event_sources s on s.id = c.source_id and s.workspace_id = c.workspace_id\n      where c.workspace_id = p_workspace_id and s.published and c.embedding is not null\n    ),\n    semantic as (\n      select e.id, (1 - (e.embedding operator(extensions.<=>) query_vector))::real as similarity,\n        row_number() over (order by e.embedding operator(extensions.<=>) query_vector, e.id) as rank_no\n      from eligible e\n      order by e.embedding operator(extensions.<=>) query_vector, e.id\n      limit 20\n    ),\n    keyword as (\n      select e.id,\n        row_number() over (order by ts_rank_cd(e.search, plainto_tsquery('english', question_text)) desc, e.id) as rank_no\n      from eligible e\n      where numnode(plainto_tsquery('english', question_text)) > 0\n        and e.search @@ plainto_tsquery('english', question_text)\n      order by ts_rank_cd(e.search, plainto_tsquery('english', question_text)) desc, e.id\n      limit 20\n    ),\n    fused as (\n      select coalesce(s.id, k.id) as id,\n        s.similarity,\n        k.rank_no as keyword_rank,\n        coalesce(1.0 / (60 + s.rank_no), 0.0) + coalesce(1.0 / (60 + k.rank_no), 0.0) as score\n      from semantic s full outer join keyword k on k.id = s.id\n    )\n    select e.id, e.body, e.source_id, e.title, e.reference_url,\n      coalesce(f.similarity, 0)::real, f.keyword_rank, f.score\n    from fused f join eligible e on e.id = f.id\n    order by f.score desc, f.similarity desc nulls last, e.id\n    limit least(greatest(coalesce(p_match_count, 8), 1), 8);\nend;\n$$;";
let count=0;function check(ok:unknown,label:string){if(!ok)throw new Error(label);console.log('PASS:',label);count++}
const owner='11111111-1111-4111-8111-111111111111',member='22222222-2222-4222-8222-222222222222';
async function auth(id:string,role='authenticated'){await db.exec('reset role');await db.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:id,email:`${id}@example.com`})]);await db.exec(`set role ${role}`)}
async function rpc(name:string,args:unknown[]){return(await db.query<{value:any}>(`select public.${name}(${args.map((_,i)=>`$${i+1}`).join(',')}) as value`,args)).rows[0].value}
try {
 await db.exec(`create role anon;create role authenticated;create role service_role;create schema auth;create schema extensions;
 create table auth.users(id uuid primary key,email text);
 create function auth.uid() returns uuid language sql stable as $$select (nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid$$;
 create function auth.jwt() returns jsonb language sql stable as $$select nullif(current_setting('request.jwt.claims',true),'')::jsonb$$;
 grant usage on schema public to authenticated,service_role;`);
 for(const file of ['workspaces.sql','semantic_search.sql','concise_answers.sql','workspace_ai.sql'])await db.exec(await Deno.readTextFile(new URL(`supabase/${file}`,root)));
 await db.query('insert into auth.users values($1,$2),($3,$4)',[owner,'owner@example.com',member,'member@example.com']);
 await auth(owner);const w=(await rpc('quickreply_workspaces',['create',{name:'Badminton'}])).workspace;
 const source=(await rpc('quibly_knowledge',['add',w.id,{title:'Event website',kind:'text',content:'Date: Saturday, December\n12,\n2026.\nRegistration closes December 9, 2026.',url:''}])).source;
 await rpc('quibly_knowledge',['update',w.id,{sourceId:source.id,published:true}]);
 await rpc('quibly_knowledge',['add',w.id,{title:'Private draft',kind:'text',content:'Private information not published.',url:''}]);
 await auth(member);await rpc('quickreply_workspaces',['join',{code:w.code}]);
 const q=(await rpc('quickreply_workspaces',['ask',{workspaceId:w.id,text:'When was this tournament?'}])).workspace.questions.at(-1);
 await db.exec('reset role');await db.exec(legacyCandidates);await auth(member);
 const vectorText=`[1,${Array(383).fill(0).join(',')}]`;
 let scoreError='';
 try {await db.query('select * from public.quibly_semantic_candidates($1,$2,$3,8)',[w.id,q.id,vectorText])}
 catch(error){scoreError=String((error as {detail?:string}).detail || error)}
 check(scoreError.includes('numeric')&&scoreError.includes('double precision'),'Reproduced: wrong search-score type aborts retrieval');
 await db.exec('reset role');
 await db.exec(legacyCandidates.replace('f.keyword_rank, f.score','f.keyword_rank, f.score::double precision'));
 await auth(member);
 const before=(await db.query('select * from public.quibly_semantic_candidates($1,$2,$3,8)',[w.id,q.id,vectorText])).rows;
 check(before.length===0,'Reproduced: unprepared published sources are excluded even after fixing score type');
 await db.exec('reset role');await db.exec(await Deno.readTextFile(new URL('supabase/answer_recovery.sql',root)));
 await auth(member);
 const after=(await db.query<{chunk_id:number;body:string;title:string}>('select * from public.quibly_semantic_candidates($1,$2,$3,8)',[w.id,q.id,vectorText])).rows;
 check(after.length===1 && after[0].body.includes('December\n12'),'Recovery finds the published event date without any prepared embedding');
 check(!after.some(r=>r.title==='Private draft'),'Fallback does not expose drafts');
 const context=await rpc('quibly_short_answer_context',[w.id,q.id]);check(context.sourceStatus.published===1&&context.sourceStatus.indexed===0,'Readiness distinguishes published material from missing indexes');
 await auth(member,'service_role');check(await rpc('quibly_save_short_answer',[w.id,q.id,member,'December 12, 2026','en',[{id:String(after[0].chunk_id),quote:'December 12, 2026'}],'','']),'A date quote with harmless line-break differences can be verified and saved');
 await auth(member);const view=(await rpc('quickreply_workspaces',['list',{}])).workspaces[0];
 check(view.questions[0].answer==='December 12, 2026'&&view.questions[0].citations.length===1,'The exact attendee question receives only the event date plus its citation');
 await db.exec('reset role');await db.exec(await Deno.readTextFile(new URL('supabase/answer_recovery.sql',root)));
 check((await db.query('select count(*) as n from public.event_source_chunks')).rows[0].n===1,'Recovery is idempotent and preserves published passages');
 console.log(`${count} recovery checks passed`);
} finally {await db.close()}
