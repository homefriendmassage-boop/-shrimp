import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../supabase/functions/member-approval/index.ts', import.meta.url), 'utf8')
  .replace(/^import .*;$/gm, '');
const uid = 'U' + 'a'.repeat(32);
const client = '12345';
const valid = () => Response.json({ sub: uid, aud: client, exp: Date.now() / 1000 + 60 });

function loadVerifier(responses) {
  const context = vm.createContext({
    Deno: { env: { get() {} }, serve() {} },
    URL, URLSearchParams, AbortSignal,
    setTimeout: callback => callback(),
    fetch: async (url, options) => {
      assert.equal(url, 'https://api.line.me/oauth2/v2.1/verify');
      assert.equal(options.body.get('client_id'), client);
      const response = responses.shift();
      if (!response) assert.fail('Unexpected verification request');
      return response();
    }
  });
  vm.runInContext(source, context);
  return context.verifyToken;
}

test('LINE verification retries a temporary transport failure, 429 or 503', async () => {
  for (const failure of [
    () => { throw new Error('network'); },
    () => new Response(null, { status: 429 }),
    () => new Response(null, { status: 503 })
  ]) {
    const responses = [failure, valid];
    assert.equal((await loadVerifier(responses)('token', client)).uid, uid);
    assert.equal(responses.length, 0);
  }
});

test('LINE verification rejects invalid credentials and an invalid audience', async () => {
  for (const response of [
    () => new Response(null, { status: 400 }),
    () => Response.json({ sub: uid, aud: 'other', exp: Date.now() / 1000 + 60 })
  ]) {
    const responses = [response, valid];
    assert.equal(await loadVerifier(responses)('token', client), null);
    assert.equal(responses.length, 1);
  }
});

test('LINE verification surfaces a persistent outage after two attempts', async () => {
  const responses = Array.from({ length: 2 }, () => () => new Response(null, { status: 503 }));
  await assert.rejects(loadVerifier(responses)('token', client), /LINE_VERIFY_UNAVAILABLE/);
});
