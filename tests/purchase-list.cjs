const assert = require('node:assert/strict');
const fs = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');

const html = fs.readFileSync(join(__dirname, '..', 'purchase-list.html'), 'utf8');
const source = html.slice(html.indexOf('const $=id=>'), html.indexOf("$('copy').addEventListener"));
const elements = new Map();
function element(id) {
  if (!elements.has(id)) elements.set(id, { checked: false, value: '', dataset: {}, textContent: '', innerHTML: '' });
  return elements.get(id);
}
element('warehouse').value = 'warehouse';
const data = {
  role: 'warehouse',
  orders: [{ id: 'pending', product_id: 'p2', name: 'زيت', quantity: 1, unit: 'لتر', base_quantity: 1, base_unit: 'لتر', ordered_at: '2026-12-07T09:00:00Z' }],
  items: [
    { id: 'p1', name: 'طحين', barcode: '12345', minimum: 10, balance: 8, target: 50, unit: 'كيلو',
      quote: { token: 'quote1', quantity: 2, unit: 'كيس', base_quantity: 50, base_unit: 'كيلو' } },
    { id: 'p2', name: 'زيت', minimum: 3, balance: 2, target: 8, unit: 'لتر' },
    { id: 'p3', name: 'فحم', minimum: 1, balance: 10, target: 20, unit: 'علبة' }
  ]
};
const storage = new Map([['sumer_supabase_url', 'https://example.invalid'], ['sumer_supabase_key', 'test']]);
const sent = [];
let offline = true;
const context = vm.createContext({
  confirm: () => true, crypto: { randomUUID: () => 'purchase-id' },
  document: { getElementById: element, querySelectorAll: () => [] },
  localStorage: { getItem: key => storage.get(key) ?? null, setItem: (k, v) => storage.set(k, v), removeItem: key => storage.delete(key) },
  SumerSession: {
    read: () => ({ user: { id: 'worker' } }),
    fetch: async (_url, _key, _path, options) => {
      const request = JSON.parse(options.body);
      if (request.p_action === 'list') return { ok: true, json: async () => data };
      sent.push(request);
      if (offline) throw Error('connection lost');
      return { ok: true, json: async () => ({ success: true }) };
    }
  }
});
vm.runInContext(source, context);

(async () => {
  await context.loadList();
  assert.match(element('items').innerHTML, /طحين/);
  assert.match(element('items').innerHTML, /٢ كيس \(٥٠ كيلو\)/);
  assert.doesNotMatch(element('items').innerHTML, /زيت|فحم/);
  assert.match(element('orders').innerHTML, /زيت/);
  await assert.rejects(context.markOrdered('p1'), /connection lost/);
  offline = false;
  await context.markOrdered('p1');
  assert.deepEqual(sent[0], sent[1]);
  assert.equal(sent[0].p_order_id, 'purchase-id');
  assert.equal(storage.has('sumer_purchase_order_worker_warehouse_p1'), false);
  console.log('PASS: shortage filtering, packaged proposal, and stable order ID after a lost response');
})().catch(error => { console.error(error); process.exitCode = 1; });
