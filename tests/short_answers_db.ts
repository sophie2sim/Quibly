import {PGlite} from 'npm:@electric-sql/pglite@0.3.14';
import {vector} from 'npm:@electric-sql/pglite@0.3.14/vector';
const db=new PGlite({extensions:{vector}});
let passed=0;
function check(value:unknown,label:string){if(!value)throw new Error(label);console.log('PASS:',label);passed++}
const ids=['11111111-1111-4111-8111-111111111111','22222222-2222-4222-8222-222222222222','33333333-3333-4333-8333-333333333333'];
async function auth(index:number,role='authenticated'){
  await db.exec('reset role');await db.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:ids[index],email:`test${index}@example.com`})]);await db.exec(`set role ${role}`);
}
async function rpc(name:string,args:unknown[]){return (await db.query<{value:any}>(`select public.${name}(${args.map((_,i)=>`$${i+1}`).join(',')}) as value`,args)).rows[0].value}
async function denied(work:()=>Promise<unknown>,label:string){let rejected=false;try{await work()}catch{rejected=true}check(rejected,label)}
try{
  await db.exec(`create role anon;create role authenticated;create role service_role;create schema auth;create schema extensions;
  create table auth.users(id uuid primary key,email text);
  create function auth.uid() returns uuid language sql stable as $$select (nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid$$;
  create function auth.jwt() returns jsonb language sql stable as $$select nullif(current_setting('request.jwt.claims',true),'')::jsonb$$;
  grant usage on schema public to authenticated,service_role;`);
  for(const file of ['workspaces.sql','semantic_search.sql','concise_answers.sql','workspace_ai.sql'])await db.exec(await Deno.readTextFile(new URL(`../supabase/${file}`,import.meta.url)));
  check(true,'Full setup plus both upgrades execute in PostgreSQL with pgvector');
  for(let i=0;i<ids.length;i++)await db.query('insert into auth.users values($1,$2)',[ids[i],`test${i}@example.com`]);
  await auth(0);const w=(await rpc('quickreply_workspaces',['create',{name:'Language test'}])).workspace;
  const source=(await rpc('quibly_knowledge',['add',w.id,{title:'Horario',content:'Horario: de 9:00 a 12:00. Traiga agua.',kind:'text',url:''}])).source;
  await rpc('quibly_knowledge',['update',w.id,{sourceId:source.id,published:true}]);
  const batch=(await db.query<{chunk_id:number;body:string}>('select * from public.quibly_embedding_batch($1,3)',[w.id])).rows;
  const embedding=`[1,${Array(383).fill(0).join(',')}]`;
  await rpc('quibly_store_embedding',[batch[0].chunk_id,embedding]);
  check((await rpc('quibly_embedding_status',[w.id])).ready===1,'Published source can be prepared');
  await auth(1);await rpc('quickreply_workspaces',['join',{code:w.code}]);
  async function ask(text:string){return (await rpc('quickreply_workspaces',['ask',{workspaceId:w.id,text}])).workspace.questions.at(-1)}
  const first=await ask('What time does it run?');check(first.answer==='','Old passage-dump trigger is disabled');
  const context=await rpc('quibly_short_answer_context',[w.id,first.id]);check(context.userId===ids[1]&&!context.finished,'Question context is authenticated');
  // PGlite's WASM pgvector build cannot run cosine similarity in this Deno
  // environment. These checks cover the new persistence/authorization path;
  // model retrieval still needs a hosted Supabase integration check.
  const evidence=[{id:String(batch[0].chunk_id),quote:'de 9:00 a 12:00'}];
  const args=[w.id,first.id,ids[1],'9 AM – 12 PM','en',evidence,'',''];
  await denied(()=>rpc('quibly_save_short_answer',args),'Browser cannot write a generated answer directly');
  await auth(1,'service_role');check(await rpc('quibly_save_short_answer',args),'Trusted function can save short answer');
  await auth(1);let view=(await rpc('quickreply_workspaces',['list',{}])).workspaces[0];
  check(view.questions[0].answer==='9 AM – 12 PM'&&view.questions[0].answerKind==='source'&&view.questions[0].citations[0].title==='Horario','Short answer keeps source label and citation');
  check((await rpc('quibly_short_answer_context',[w.id,first.id])).finished,'Completed question is idempotent');
  const second=await ask('When does it finish?');
  await auth(1,'service_role');check(!await rpc('quibly_save_short_answer',[w.id,second.id,ids[1],'5 PM','en',[{id:String(batch[0].chunk_id),quote:'invented quote'}],'','']),'Fabricated evidence is rejected');
  await auth(2);await denied(()=>rpc('quibly_short_answer_context',[w.id,first.id]),'Other workspace cannot read the question');
  await auth(2,'service_role');await denied(()=>rpc('quibly_save_short_answer',[w.id,second.id,ids[2],'12 PM','en',evidence,'','']),'Nonmember cannot receive a generated answer');
  await auth(0);await rpc('quibly_knowledge',['update',w.id,{sourceId:source.id,published:false}]);
  await auth(1,'service_role');check(!await rpc('quibly_save_short_answer',[w.id,second.id,ids[1],'12 PM','en',evidence,'','']),'Unpublishing during inference blocks answer save');
  await auth(0);await rpc('quickreply_workspaces',['answer',{workspaceId:w.id,questionId:second.id,answer:'Host confirmed: 1 PM'}]);
  await auth(1,'service_role');check(!await rpc('quibly_save_short_answer',[w.id,second.id,ids[1],'12 PM','en',evidence,'','']),'Concurrent host answer is preserved');
  await auth(1);const repeated=await ask('When does it finish?');
  check(repeated.answer==='Host confirmed: 1 PM','Exact host-approved replies still resolve repeated questions');
  const saved=(await rpc('quibly_short_answer_context',[w.id,repeated.id])).savedAnswer;
  check(saved==='Host confirmed: 1 PM','Host-approved knowledge remains available for translated answers');
  await auth(1,'service_role');check(await rpc('quibly_save_short_answer',[w.id,repeated.id,ids[1],'13:00','fr',[{id:'saved',quote:'1 PM'}],repeated.answer,saved]),'Approved answer can support a short translated answer');
  await db.exec('reset role');await db.exec(await Deno.readTextFile(new URL('../supabase/concise_answers.sql',import.meta.url)));
  await db.exec(await Deno.readTextFile(new URL('../supabase/workspace_ai.sql',import.meta.url)));
  check(true,'Both upgrades are safe to reapply');
  await auth(0);check((await rpc('quibly_answer_settings',[w.id])).mode==='concise','Existing workspace defaults to concise replies');
  await auth(1);await denied(()=>rpc('quibly_answer_settings',[w.id,'conversational']),'Attendee cannot change the reply style');
  await denied(()=>rpc('quibly_reserve_ai_request',[w.id,first.id,ids[1],1000]),'Browser cannot reserve or raise organization allowance');
  await auth(0);await rpc('quibly_answer_settings',[w.id,'conversational']);
  await auth(1);const premium=await ask('Can the AI help me with my schedule?');
  check((await rpc('quibly_short_answer_context',[w.id,premium.id])).answerMode==='conversational','Answer style is resolved from trusted workspace settings');
  await auth(1,'service_role');
  check(await rpc('quibly_reserve_ai_request',[w.id,premium.id,ids[1],2]),'First AI attempt reserved');
  check(await rpc('quibly_reserve_ai_request',[w.id,premium.id,ids[1],2]),'Second AI attempt reserved');
  check(!await rpc('quibly_reserve_ai_request',[w.id,premium.id,ids[1],2]),'Further attempts blocked at monthly limit');
  await auth(0);const settings=await rpc('quibly_answer_settings',[w.id]);check(settings.used===2,'Hosts can see exact attempted-request count');
  await rpc('quibly_answer_settings',[w.id,'concise']);
  await auth(1,'service_role');check(!await rpc('quibly_reserve_ai_request',[w.id,premium.id,ids[1],1000]),'Concise mode cannot use the conversational allowance');
  await auth(2,'service_role');await denied(()=>rpc('quibly_reserve_ai_request',[w.id,premium.id,ids[2],1000]),'Other workspace cannot reserve AI usage');
  console.log(`${passed} database checks passed`);
}finally{await db.close()}
