import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const page = readFileSync(new URL('../shop-create.html', import.meta.url), 'utf8');
const link = page.slice(page.indexOf('    function liffLink('), page.indexOf('    function appendRow('));
const login = page.slice(page.indexOf('    function shopLoginUrl('), page.indexOf("    byId('open-branch').onclick"));
const id = '2012454809-41EMnP1K';

test('logged-out shop links enter LIFF with the original destination', async () => {
  for (const [params, expected] of [
    [{}, { shop_portal: '1' }],
    [{ sourceShop: 'SHOP_005', saasShop: 'SHOP_005' }, { shop_portal: '1', shop: 'SHOP_005', saas_shop: 'SHOP_005' }],
    [{ saasShop: 'SHOP_006', openNoticeOnLoad: true }, { shop_portal: '1', saas_shop: 'SHOP_006', notice: '1' }],
    [{ staffInvite: 'staff/token' }, { staff_invite: 'staff/token' }],
    [{ invite: 'shop/token' }, { shop_invite: 'shop/token' }],
  ]) {
    let redirected;
    const context = vm.createContext({
      URL, APP_CONFIG: { LIFF_ID_ADMIN: id },
      invite: null, staffInvite: null, sourceShop: null, saasShop: null, openNoticeOnLoad: false, ...params,
      liff: { init: async () => {}, isLoggedIn: () => false, isInClient: () => false },
      location: { replace: url => { redirected = new URL(url); } },
    });
    vm.runInContext(link + login, context);
    await context.initialize();
    assert.equal(redirected.origin + redirected.pathname, 'https://liff.line.me/' + id);
    assert.deepEqual(Object.fromEntries(redirected.searchParams), expected);
  }
});


test('SaaS shop details render Free and unassigned plans without aborting', () => {
  const summary = page.slice(page.indexOf('    function planSummary('), page.indexOf('    async function loadPortal('));
  const context = vm.createContext({ platformPlanDetails: { free: 'trial', pro: 'paid' } });
  vm.runInContext(summary, context);
  assert.match(context.planSummary({ requested_plan: 'free' }), /Free 10 วัน/);
  assert.match(context.planSummary({ requested_plan: 'pro' }), /PRO/);
  assert.equal(context.planSummary({}), '');
});
