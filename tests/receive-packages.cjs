const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { join } = require('node:path');
const source = fs.readFileSync(join(__dirname, '..', 'index.html'), 'utf8');
const fields = new Map();
function $(id) {
  if (!fields.has(id)) fields.set(id, {
    value: '', textContent: '', dataset: {}, classList: { toggle() {}, add() {}, remove() {} },
    querySelector: () => ({ textContent: '' })
  });
  return fields.get(id);
}
const memory = new Map();
const requestBodies = [];
let networkError = true;
const ctx = vm.createContext({
  $, num: String, money: n => String(n), esc: String, roleAllowed: () => true,
  document: { querySelector: () => ({ classList: { add() {} } }) },
  selectedWarehouse: { id: 'warehouse' }, currentUser: { id: 'worker' },
  crypto: { randomUUID: () => 'receipt-one' },
  localStorage: {
    getItem: key => memory.get(key) ?? null,
    setItem: (key, value) => memory.set(key, value),
    removeItem: key => memory.delete(key)
  },
  api: async (path, options) => {
    if (path.startsWith('products?')) return [];
    assert.equal(path, 'rpc/receive_by_package_v1');
    requestBodies.push(JSON.parse(options.body));
    if (networkError) throw Error('connection lost');
    return { success: true, base_quantity: 30, unit: 'حبة' };
  },
  previewReceiveBarcode() {}, renderBarcodeInto() {}, toast() {}, loadAll: async () => {}
});
const portion = (from, to) => source.slice(source.indexOf(from), source.indexOf(to));
vm.runInContext(
  portion('function packageTypeForUnit(', 'async function configureProductPackage(') +
  portion('function issueUsesWholeUnits(', 'function initialIssueQuantity(') +
  portion('let receiptMatchedBarcode=', 'function printReceivedBarcode(') +
  portion('function packageBalance(', 'function productCard('), ctx);
(async () => {
  const previous = { base_unit: 'حبة', base_price: 2400, package_type: 'كرتون', package_size: 10, package_price: 24000 };
  let compared = ctx.compareReceiptPrices(previous, 'حبة', '27000', { type: 'كرتون', size: 10 });
  assert.equal(compared.oldPrice, 24000);
  assert.equal(compared.delta, 3000);
  assert.equal(compared.percent, 12.5);
  compared = ctx.compareReceiptPrices(previous, 'حبة', '28800', { type: 'كرتون', size: 12 });
  assert.equal(compared.oldPrice, 2400);
  assert.equal(compared.delta, 0);
  assert.equal(compared.usesBaseUnit, true);
  compared = ctx.compareReceiptPrices(previous, 'حبة', '28800', { type: 'كرتون', size: 24 });
  assert.equal(compared.percent, -50);
  assert.equal(ctx.compareReceiptPrices(previous, 'حبة', '', null).delta, null);
  assert.equal(ctx.compareReceiptPrices(previous, 'كيلو', '27000', null), null);
  assert.equal(ctx.compareReceiptPrices({ base_unit: 'كيلو', base_price: 0 }, 'كيلو', '1000', null).percent, null);
  console.log('PASS: purchase price change, normalized price with different carton sizes, and zero baseline');
  for (const [key, value] of Object.entries({
    receiveUnit: 'حبة', receiveMode: 'package', receiveSize: '10',
    receiveQty: '3', receivePrice: '15000', receiveName: 'ماء', receiveBarcode: '2001111111111', receiveMin: '1'
  })) $(key).value = value;
  const options = ctx.updateReceiptPackaging();
  assert.equal(options.type, 'كرتون');
  assert.match($('receivePackagePreview').textContent, /30 حبة.*1500/);
  await ctx.saveReceipt();
  assert.equal(memory.size, 1);
  assert.equal(requestBodies[0].p_quantity, 3);
  assert.equal(requestBodies[0].p_price, 15000);
  assert.equal(requestBodies[0].p_package_size, 10);
  networkError = false;
  ctx.restorePendingReceipt();
  await ctx.saveReceipt();
  assert.deepEqual(requestBodies[1], requestBodies[0]);
  assert.equal($('receivedQty').textContent, '3 كرتون = 30 حبة');
  assert.equal(memory.size, 0);
  assert.match(ctx.packageBalance({ package_type: 'كرتون', package_size: 10, unit: 'حبة' }, 23), /2 كرتون \+ 3 حبة/);
  console.log('PASS: carton quantity and price preview, exact retry payload, and mixed stock display');
})().catch(error => { console.error(error); process.exitCode = 1; });
