import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

test('the current plan banner shows its own cycle end before a prepaid downgrade', async () => {
  function element() {
    return {
      children: [], dataset: {},
      append(...children) { this.children.push(...children); },
      replaceChildren(...children) { this.children = children; },
      addEventListener() {},
      querySelector() { return element(); },
    };
  }
  const elements = new Map();
  const byId = id => {
    if (!elements.has(id)) elements.set(id, element());
    return elements.get(id);
  };
  const formatDate = date => new Date(date).toLocaleString('th-TH', {
    dateStyle: 'medium', timeStyle: 'short', timeZone: 'Asia/Bangkok',
  });
  const currentEnd = '2099-01-01T12:00:00Z';
  const prepaidEnd = '2099-02-01T12:00:00Z';
  const data = {
    ok: true, available: true, current_plan: 'pro', requested_plan: 'pro',
    paid_until: prepaidEnd, period_end: currentEnd, next_plan: 'basic', next_start: currentEnd,
    monthly_remaining: 420, slip_balance: 25, orders: [],
    upgrades: [],
    products: [
      { kind: 'plan', sku: 'pro', label: 'Pro', amount: 2490, monthly_slips: 500 },
      { kind: 'plan', sku: 'basic', label: 'Basic', amount: 1490, monthly_slips: 300 },
    ],
  };
  const context = vm.createContext({
    document: { getElementById: byId, createElement: element, querySelectorAll: () => [] },
    APP_CONFIG: { SUPABASE_URL: 'https://example.com' },
    liff: { getIDToken: () => 'test-token' },
    fetch: async () => ({ ok: true, json: async () => data }),
    AbortSignal,
  });
  const source = readFileSync(new URL('../platform-billing.js', import.meta.url), 'utf8');
  vm.runInContext(source, context);
  await context.createPlatformBilling(element()).showCatalog({ shop_id: 'SHOP_001' });
  assert.equal(byId('billing-plan').textContent, 'Pro · ใช้ได้ถึง ' + formatDate(currentEnd));
  assert.equal(byId('billing-next-plan').textContent, 'รอบถัดไป Basic เริ่ม ' + formatDate(currentEnd));
  const cards = byId('billing-products-plan').children;
  assert.equal(cards[0].children[1].textContent, '฿2,490/เดือน');
  assert.match(cards[1].children[2].textContent, /300 ครั้งต่อรอบบิล/);
  data.current_plan = 'basic';
  data.upgrades = [{ sku: 'pro', amount: 1000, ends_at: currentEnd }];
  await context.createPlatformBilling(element()).showCatalog({ shop_id: 'SHOP_001' });
  assert.equal(byId('billing-products-plan').children[0].children[3].textContent, 'อัปเกรดจ่ายเพิ่ม ฿1,000 · ใช้ได้ถึง ' + formatDate(currentEnd));
});
