const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { join } = require('node:path');

const html = fs.readFileSync(join(__dirname, '..', 'operations-test.html'), 'utf8');
const code = html.slice(html.indexOf('function returnAction('), html.indexOf("document.addEventListener('click',event=>"));
const elements = new Map();
function element(id){
  if(!elements.has(id))elements.set(id,{
    value:'',textContent:'',open:false,hidden:true,
    reset(){},showModal(){this.open=true;},close(){this.open=false;},
    get valueAsNumber(){return this.value===''?NaN:Number(this.value);}
  });
  return elements.get(id);
}
const stored = new Map(), calls=[];
let networkProblem=true;
const context=vm.createContext({
  $:element, esc:String, role:'warehouse',pageUserId:'worker',
  crypto:{randomUUID:()=> 'same-return-id'},
  localStorage:{getItem:k=>stored.get(k)??null,setItem:(k,v)=>stored.set(k,v),removeItem:k=>stored.delete(k)},
  request:async (path,options)=>{
    assert.equal(path,'rpc/issue_return_v1');
    const body=JSON.parse(options.body);
    if(body.p_action==='get')return { name:'دجاج',unit:'كيلو',issued:5,returned:0,returnable:5,unit_price:1250,active:true };
    calls.push(body);
    if(networkProblem)throw Error('connection lost');
    return { success:true,replayed:true };
  },
  load:async()=>{}
});
vm.runInContext(code,context);
const submit={preventDefault(){}};
(async()=>{
  await context.openReturn('issue-id');
  assert.equal(element('returnForm').hidden,false);
  element('returnQuantity').value='6';
  element('returnReason').value='فائض';
  await context.saveReturn(submit);
  assert.equal(calls.length,0);
  element('returnQuantity').value='1';
  await context.saveReturn(submit);
  assert.equal(stored.size,1);
  assert.equal(element('returnQuantity').disabled,true);
  networkProblem=false;
  element('returnDialog').close();
  await context.openReturn('issue-id');
  await context.saveReturn(submit);
  assert.deepEqual(calls[0],calls[1]);
  assert.equal(calls[0].p_quantity,1);
  assert.equal(stored.size,0);
  assert.match(element('status').textContent,/السابق/);
  console.log('PASS: return bound check and exact retry after reopening');
})().catch(error=>{console.error(error);process.exitCode=1;});
