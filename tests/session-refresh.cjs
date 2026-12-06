const {readFileSync}=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const source=readFileSync('session.js','utf8');
const old={access_token:'old',refresh_token:'r1',expires_at:1,user:{id:'a'}};
const fresh={access_token:'new',refresh_token:'r2',expires_in:3600,user:{id:'a'}};
const json=(value,status=200)=>new Response(JSON.stringify(value),{status});
function setup(fetch,initial=old,storage=new Map([['sumer_auth_session',JSON.stringify(initial)]]),locks){
 const context={window:{},navigator:{locks},localStorage:{getItem:k=>storage.get(k)||null,setItem:(k,v)=>storage.set(k,v)},fetch,Headers,Date};
 vm.runInNewContext(source,context);return {session:context.window.SumerSession,storage};
}
(async()=>{
 let calls=0;
 let lock=Promise.resolve();const locks={request(name,fn){const next=lock.then(fn);lock=next.catch(()=>{});return next;}};
 const transport=async(url,opts)=>{calls++;assert.equal(JSON.parse(opts.body).refresh_token,'r1');return json(fresh);};
 const a=setup(transport,old,undefined,locks),b=setup(transport,old,a.storage,locks);
 const result=await Promise.all([a.session.ensure('x','k','a'),a.session.ensure('x','k','a'),b.session.ensure('x','k','a')]);assert.equal(calls,1);assert(result.every(x=>x.access_token==='new'));
 const offline=setup(async()=>{throw Error('offline')});await assert.rejects(offline.session.ensure('x','k','a'),/الإنترنت/);assert.equal(offline.session.read().refresh_token,'r1');
 const revoked=setup(async()=>json({code:'refresh_token_not_found'},400));await assert.rejects(revoked.session.ensure('x','k','a'),{signInRequired:true});
 let release;const logout=setup(async()=>{await new Promise(r=>release=r);return json(fresh);});
 const flight=logout.session.ensure('x','k','a');while(!release)await Promise.resolve();
 logout.storage.clear();release();await assert.rejects(flight,{signInRequired:true});assert.equal(logout.storage.size,0);
 let submitted=[];
 const retry=setup(async(url,opts)=>{
  if(url.includes('/auth/'))return json(fresh);
  submitted.push([opts.headers.get('Authorization'),opts.body]);
  return submitted.length===1?json({code:'PGRST301',message:'JWT expired'},401):json({success:true});
 },{...old,expires_at:Date.now()/1000+3600});
 await retry.session.fetch('x','k','/rest/v1/rpc/test',{method:'POST',body:'same body'},'a');
 assert.deepEqual(submitted,[['Bearer old','same body'],['Bearer new','same body']]);
 await assert.rejects(retry.session.fetch('x','k','/rest/v1/rpc/test',{},'b'),{signInRequired:true});
 const fs=require('node:fs');for(const path of ['index.html','operations-test.html','inventory-count.html']){
  for(const match of fs.readFileSync(''+path,'utf8').matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g))new vm.Script(match[1]);
 }
 console.log('PASS: concurrent refresh across tabs, expired-token retry, account guard, offline recovery, revoked token, logout race, and inline script syntax');
})().catch(e=>{console.error(e);process.exitCode=1});
