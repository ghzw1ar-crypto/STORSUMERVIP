const fs=require('fs'),vm=require('vm'),assert=require('assert');
const html=fs.readFileSync(require('path').join(__dirname,'..','index.html'),'utf8');
const code=html.slice(html.indexOf('function reportDateInputValue('),html.indexOf('initAuth().then('));
const base='2025-01-15T09:00:00.123456+00:00';
const uuid=n=>'00000000-0000-4000-8000-'+String(n).padStart(12,'0');
const movement=(n,extra={})=>({id:uuid(n),product_id:'p',created_at:base,quantity:1,unit_price_snapshot:2,product:{id:'p',name:'Archived product',unit:'kg',unit_price:99},...extra});
function setup(data={stock_issues:[],stock_receipts:[]},cap=200){
 const elements=new Map();const get=id=>{if(!elements.has(id))elements.set(id,{value:'',textContent:'',innerHTML:'',classList:{toggle(){}}});return elements.get(id)};
 get('reportPeriod').value='custom';get('reportStartDate').value='2025-01-15';get('reportEndDate').value='2025-01-15';
 let calls=[];const ctx={$:get,currentUser:{id:'u'},roleAllowed:()=>true,productById:()=>null,money:n=>String(n),num:n=>String(n),esc:s=>String(s),URLSearchParams,Intl,console:{error(){}},api:async path=>{
 calls.push(path);const [table,query]=path.split('?'),p=new URLSearchParams(query);
 const dateFilters=p.getAll('created_at');let rows=data[table].filter(r=>dateFilters.every(f=>{const [op,...rest]=f.split('.');const bound=Date.parse(rest.join('.')),date=Date.parse(r.created_at);return op==='gte'?date>=bound:op==='lt'?date<bound:date<=bound}));
 const cursor=p.get('or');if(cursor){const c=cursor.match(/^\(created_at.gt.(.*),and\(created_at.eq.(.*),id.gt.(.*)\)\)$/);assert(c);assert.equal(c[1],c[2]);rows=rows.filter(r=>r.created_at>c[1]||(r.created_at===c[1]&&r.id>c[3]));}
 return rows.sort((a,b)=>a.created_at.localeCompare(b.created_at)||a.id.localeCompare(b.id)).slice(0,Math.min(cap,Number(p.get('limit'))));
 }};vm.createContext(ctx);vm.runInContext(code,ctx);return {ctx,get,calls,run:()=>ctx.loadSelectedReport()};
}
(async()=>{
 const issues=Array.from({length:1205},(_,i)=>movement(i+1));
 issues.push(movement(5000,{created_at:'2025-01-14T21:00:00.000000+00:00',quantity:2,unit_price_snapshot:0}));
 issues.push(movement(5001,{created_at:'2025-01-15T20:59:59.999999+00:00',quantity:3}));
 issues.push(movement(5002,{created_at:'2025-01-15T21:00:00.000000+00:00',quantity:1000}));
 issues.push(movement(5003,{created_at:'2025-01-14T20:59:59.999999+00:00',quantity:1000}));
 const a=setup({stock_issues:issues,stock_receipts:Array.from({length:601},(_,i)=>movement(i+1,{quantity:2,unit_price_snapshot:3}))},73);
 await a.run();assert.equal(a.get('reportIssueCount').textContent,'1207');assert.equal(a.get('reportIssueQty').textContent,'1210 kg');assert.equal(a.get('reportIssueValue').textContent,'2416');assert.equal(a.get('reportReceiveCount').textContent,'601');assert.equal(a.get('reportReceiveValue').textContent,'3606');assert.equal(a.get('reportTotalMoves').textContent,'1808');assert(a.get('reportIssues').innerHTML.includes('Archived product'));assert(a.calls.some(x=>decodeURIComponent(x).includes('123456')));assert(a.calls.length>20);
 const mixed=setup({stock_issues:[
 movement(1,{department_name:'المطبخ',quantity:4,unit_price_snapshot:20}),
 movement(2,{department_name:'المشويات',product:{name:'علبة',unit:'حبة'},quantity:20,unit_price_snapshot:1}),
 movement(3,{reason:'تسوية جرد',received_by_name:'جرد فعلي',quantity:100}),
 movement(4,{quantity:10,received_by_name:'علي',note:'جرد فعلي',unit_price_snapshot:2})
 ],stock_receipts:[movement(5,{note:'تسوية جلسة جرد 123',quantity:7}),movement(6,{quantity:8})]});
 await mixed.run();
 assert.equal(mixed.get('reportIssueCount').textContent,'3');
 assert.equal(mixed.get('reportReceiveCount').textContent,'1');
 assert.equal(mixed.get('reportIssueValue').textContent,'120');
 assert.equal(mixed.get('reportDepartmentTotal').textContent,'100');
 assert.match(mixed.get('reportDepartmentBody').innerHTML,/80٪/);
 assert.equal(mixed.get('reportTotalMoves').textContent,'6');
 assert.match(mixed.get('reportIssueQty').textContent,/14 kg/);
 assert.match(mixed.get('reportIssueQty').textContent,/20 حبة/);
 assert.match(mixed.get('reportNetQty').textContent,/-6 kg/);
 assert.match(mixed.get('reportNetQty').textContent,/-20 حبة/);
 assert.match(mixed.get('reportAdjustments').innerHTML,/100 kg/);
 assert.match(mixed.get('reportAdjustments').innerHTML,/7 kg/);
 console.log('PASS: adjustments excluded from both sides, unit totals and net, unassigned spend excluded from department shares');
 const b=setup();await b.run();assert.equal(b.get('reportTotalMoves').textContent,'0');
 b.get('reportStartDate').value='2025-02-30';await b.run();assert.equal(b.get('reportTotalMoves').textContent,'—');assert(b.get('reportRangeError').textContent);
 b.get('reportStartDate').value='2025-01-16';b.get('reportEndDate').value='2025-01-15';await b.run();assert.equal(b.get('reportTotalMoves').textContent,'—');
 const c=setup({stock_issues:[movement(1)],stock_receipts:[]});c.ctx.api=async()=>{throw Error('network failed')};await c.run();assert.equal(c.get('reportIssueValue').textContent,'—');assert(c.get('reportStatus').textContent.includes('تعذر'));
 const d=setup();let pending=[];d.ctx.api=path=>new Promise(resolve=>pending.push({path,resolve}));const first=d.run();assert.equal(pending.length,2);d.ctx.api=async()=>[];d.get('reportStartDate').value='2025-01-14';await d.run();const status=d.get('reportStatus').textContent;pending.forEach(p=>p.resolve([movement(1)]));await first;assert.equal(d.get('reportTotalMoves').textContent,'0');assert.equal(d.get('reportStatus').textContent,status);
 const e=setup({stock_issues:[movement(1,{quantity:5,unit_price_snapshot:10})],stock_receipts:[]});await e.run();assert.equal(e.get('reportNetValue').textContent,'−50');
 vm.runInContext(`Date=class extends Date {constructor(...args){super(...(args.length?args:['2026-12-05T22:30:00Z']))}}`,e.ctx);
 assert.equal(vm.runInContext("getReportRange('today').from.toISOString()",e.ctx),'2026-12-05T21:00:00.000Z');
 assert.equal(vm.runInContext("getReportRange('month').to.toISOString()",e.ctx),'2026-12-31T21:00:00.000Z');
 assert.equal(vm.runInContext("getReportRange('week').from.toISOString()",e.ctx),'2026-12-04T21:00:00.000Z');
 console.log('PASS: 1,808 movements, server cap 73, duplicate timestamps with microseconds, Baghdad boundaries, zero historical price, archived products, empty/invalid periods, failed loads, rapid period switches, negative net value. TZ='+process.env.TZ);
})().catch(e=>{console.error(e);process.exit(1)});
