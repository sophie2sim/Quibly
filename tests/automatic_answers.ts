import {PGlite} from 'npm:@electric-sql/pglite@0.3.14';
const db=new PGlite();
const checks:string[]=[];
function check(value:unknown,label:string){if(!value)throw new Error(label);checks.push(label);console.log('PASS:',label)}
try{
 await db.exec(`create role anon;create role authenticated;create schema auth;create table auth.users(id uuid primary key,email text);
 create function auth.uid() returns uuid language sql stable as $$ select (nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid $$;
 create function auth.jwt() returns jsonb language sql stable as $$ select nullif(current_setting('request.jwt.claims',true),'')::jsonb $$;
 grant usage on schema public to authenticated;`);
 const schema=await Deno.readTextFile(new URL('../supabase/workspaces.sql',import.meta.url));
 await db.exec(schema.slice(0,schema.indexOf('-- Apply after knowledge.sql. Improves')));
 check(true,'Existing schema executes in PostgreSQL');
 const users=[['11111111-1111-4111-8111-111111111111','owner@example.com'],['22222222-2222-4222-8222-222222222222','member@example.com'],['33333333-3333-4333-8333-333333333333','other@example.com']];
 for(const [id,email] of users)await db.query('insert into auth.users values($1,$2)',[id,email]);
 async function auth(index:number){await db.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:users[index][0],email:users[index][1]})])}
 async function rpc(name:string,args:unknown[]){const slots=args.map((_,i)=>`$${i+1}`).join(',');const result=await db.query<{result:any}>(`select public.${name}(${slots}) as result`,args);return result.rows[0].result}
 await db.exec('set role authenticated');
 await auth(0);const w=(await rpc('quickreply_workspaces',['create',{name:'Badminton'}])).workspace;
 await auth(1);await rpc('quickreply_workspaces',['join',{code:w.code}]);
 const waiting=(await rpc('quickreply_workspaces',['ask',{workspaceId:w.id,text:'What time does the tournament start?'}])).workspace.questions[0];
 await auth(0);
 const content=`Tournament schedule: Saturday, December 12, 2026, 9 AM to 1 PM Pacific.
Location: US Badminton Academy, 4569 Las Positas Rd, Livermore.
Competitive Doubles has a maximum of 32 players, or 16 pairs.
Bring your own rackets and warm-up shuttlecocks.
Footwear must have non-marking soles. Black shoes are prohibited.
The registration deadline is December 9 at 11:59 PM Pacific.`;
 const source=(await rpc('quibly_knowledge',['add',w.id,{title:'Badminton website',content,kind:'link',url:'https://example.com/tournament'}])).source;
 await rpc('quibly_knowledge',['update',w.id,{sourceId:source.id,published:true}]);
 await auth(1);let view=(await rpc('quickreply_workspaces',['list',{}])).workspaces[0];
 const retried=view.questions.find((q:any)=>q.id===waiting.id);
 check(retried.answer==='', 'Reproduce the old strict-match failure');
 await db.exec('reset role');
 await db.exec(await Deno.readTextFile(new URL('../supabase/automatic_answers.sql',import.meta.url)));
 await db.exec('set role authenticated');
 view=(await rpc('quickreply_workspaces',['list',{}])).workspaces[0];
 const migrated=view.questions.find((q:any)=>q.id===waiting.id);
 check(/9\s*AM/i.test(migrated.answer)&&migrated.answerKind==='source','Publication automatically answers a waiting schedule question');
 const examples=[['What time does the tournament start?',/9\s*AM/i],['Where is the venue?',/4569/],['How many players can compete in doubles?',/32/],['Can I wear black shoes?',/prohibited/i],['Do I need to bring rackets?',/own rackets/i],['When does sign-up close?',/December 9/]] as const;
 for(const [text,expected] of examples){const q=(await rpc('quickreply_workspaces',['ask',{workspaceId:w.id,text}])).workspace.questions.at(-1);check(expected.test(q.answer)&&q.answerKind==='source',`Source fact: ${text}`)}
 for(const text of ['How much does registration cost?','Is lunch free?','What is the refund policy?']){const q=(await rpc('quickreply_workspaces',['ask',{workspaceId:w.id,text}])).workspace.questions.at(-1);check(q.answer==='',`Unknown fact stays for host: ${text}`)}
 await auth(0);const other=(await rpc('quickreply_workspaces',['create',{name:'Other event'}])).workspace;
 await auth(1);await rpc('quickreply_workspaces',['join',{code:other.code}]);const isolated=(await rpc('quickreply_workspaces',['ask',{workspaceId:other.id,text:'Where is the venue?'}])).workspace.questions.at(-1);check(isolated.answer==='','Other event cannot use this source');
 const one=(await rpc('quickreply_workspaces',['ask',{workspaceId:other.id,text:'Where is the event?'}])).workspace.questions.at(-1);
 const two=(await rpc('quickreply_workspaces',['ask',{workspaceId:other.id,text:'Where is the event?'}])).workspace.questions.at(-1);
 await auth(0);await rpc('quickreply_workspaces',['answer',{workspaceId:other.id,questionId:one.id,answer:'Main Hall'}]);
 await auth(1);view=(await rpc('quickreply_workspaces',['list',{}])).workspaces.find((x:any)=>x.id===other.id);
 check(view.questions.find((q:any)=>q.id===two.id).answer==='Main Hall','Approved answer resolves waiting repeats');
 const repeated=(await rpc('quickreply_workspaces',['ask',{workspaceId:other.id,text:'Where is the venue?'}])).workspace.questions.at(-1);check(repeated.answer==='Main Hall'&&repeated.answerKind==='saved','Approved answer is reused for equivalent phrasing');
 await db.exec('reset role');
 await db.exec(await Deno.readTextFile(new URL('../supabase/automatic_answers.sql',import.meta.url)));
 check(true,'Migration is safe to reapply');
 console.log(JSON.stringify({passed:checks.length,checks},null,2));
}finally{await db.close()}
