const assert = require('node:assert/strict');
const fs = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');

const html = fs.readFileSync(join(__dirname, '..', 'index.html'), 'utf8');
const elements = new Map();
function element(id) {
  if (!elements.has(id)) {
    const classes = new Set();
    elements.set(id, {
      value: '', textContent: '', innerHTML: '', validity: {},
      classList: {
        add: name => classes.add(name),
        remove: name => classes.delete(name),
        contains: name => classes.has(name),
        toggle: (name, visible) => visible ? classes.add(name) : classes.delete(name)
      }
    });
  }
  return elements.get(id);
}

const storage = new Map(), calls = [];
const warehouseId = 'warehouse';
const reply = {
  success: true, batch_id: '87654321-id', department: 'المشويات', recipient_name: 'الشيف علي',
  created_at: '2026-12-07T08:00:00Z',
  lines: [
    { product_name: 'دجاج', quantity: 2.5, unit: 'كيلو', unit_price: 4000 },
    { product_name: 'زيت', quantity: 1.5, unit: 'لتر', unit_price: 2000 }
  ]
};
let error = new Error('connection lost');
const context = vm.createContext({
  $: element, currentUser: { id: 'employee' }, currentRole: 'warehouse', selectedWarehouse: { id: warehouseId },
  roleAllowed: () => true, stopScanner() {}, loadAll: async () => {}, alert() {},
  num: String, money: String, esc: String, crypto: { randomUUID: () => reply.batch_id },
  localStorage: {
    getItem: key => storage.get(key) ?? null,
    setItem: (key, value) => storage.set(key, value),
    removeItem: key => storage.delete(key)
  },
  api: async (path, options) => {
    if (path === 'rpc/manage_department_recipients') return [];
    assert.equal(path, 'rpc/save_issue_batch_v1');
    calls.push(JSON.parse(options.body));
    if (error) throw error;
    return reply;
  }
});
const functions = html.slice(html.indexOf('function issueUsesWholeUnits('), html.indexOf("$('issueBatchLines').addEventListener("));
vm.runInContext(functions+`
 issueDepartments=[{id:'dept',name:'المشويات'}];
 departmentRecipients=[{id:'person',active:true}];
`, context);

(async () => {
  context.startIssueBatch();
  context.stockRow = { warehouse_id: warehouseId, quantity: 8 };
  context.product = { id: 'p1', name: 'دجاج', unit: 'كيلو', unit_price: 4000 };
  context.qty = 1.5;
  context.addIssueBatchItem();
  context.stockRow = { warehouse_id: warehouseId, quantity: 8 };
  context.product = { id: 'p1', name: 'دجاج', unit: 'كيلو', unit_price: 4000 };
  context.qty = 2.5;
  context.addIssueBatchItem();
  context.stockRow = { warehouse_id: warehouseId, quantity: 6 };
  context.product = { id: 'p2', name: 'زيت', unit: 'لتر', unit_price: 2000 };
  context.qty = 1.5;
  context.addIssueBatchItem();
  element('issueDepartment').value = 'dept';
  element('receiver').value = 'person';
  await context.saveIssueBatch();
  assert.deepEqual(calls[0].p_items, [{ product_id: 'p1', quantity: 2.5, unit: 'كيلو' }, { product_id: 'p2', quantity: 1.5, unit: 'لتر' }]);
  assert.equal(storage.size, 1);

  // Reopening the page destroys the draft but preserves the request.
  vm.runInContext('issueBatch=null; issueDepartments=[]; departmentRecipients=[];', context);
  error = null;
  await context.resumeDepartmentIssue();
  assert.deepEqual(calls[1], calls[0]);
  assert.equal(element('batchReceiptTotal').textContent, '13000');
  assert.equal(storage.size, 0);
  console.log('PASS: one line per product, review quantities, same request after reconnect, and confirmed total');
})().catch(error => { console.error(error); process.exitCode = 1; });
