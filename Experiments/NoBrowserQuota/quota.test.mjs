// Offline contract tests. No user config, application data or live service use.
import test from 'node:test';
import assert from 'node:assert/strict';
import { normalizeClaude, normalizeCodex } from './quota.mjs';

test('Codex credits survive an exhausted or absent subscription window without mixing buckets', () => {
  const credits = { balance: '14779.0000000000', hasCredits: true, unlimited: false };
  const data = { rateLimitsByLimitId: { codex: { credits }, other: { credits: {...credits, balance: '999'} } } };
  const read = () => normalizeCodex(data).codexCreditsBalance;
  assert.equal(read(), '14779.0000000000');
  for (const invalid of [null, '-1', 'NaN', '1e9', '1,000', 'a', '2\n']) {
    credits.balance = invalid;
    assert.equal(read(), undefined);
  }
  credits.balance = '0.000';
  credits.hasCredits = false;
  assert.equal(read(), '0.000');
  credits.unlimited = true;
  assert.equal(read(), undefined);
  delete data.rateLimitsByLimitId.codex;
  assert.equal(read(), undefined);
});

const now = 1800000000;
const window = (used = 9, reset = now + 1000) => ({ used_percentage: used, resets_at: reset });
const codexWindow = (used = 3, minutes = 10080) => ({ usedPercent: used, windowDurationMins: minutes, resetsAt: now + 1000 });

test('Claude official fields, receipt is not freshness', () => {
  const r = normalizeClaude({ rate_limits: { five_hour: window(6), seven_day: window() } }, now);
  assert.equal(r.windows.session.remainingPercent, 94);
  assert.equal(r.windows.weekly.remainingPercent, 91);
  assert.equal(r.freshness, 'unverified');
  assert.equal(r.accountBinding, 'unverified');
  assert.equal(r.receivedAt, now);
});
test('only allowlisted fields are emitted', () => {
  const r = normalizeClaude({ session_id: 'SECRET', cwd: 'SECRET', transcript_path: 'SECRET',
    accessToken: 'SECRET', rate_limits: { five_hour: window(), secret: 'SECRET' } }, now);
  assert.ok(!JSON.stringify(r).includes('SECRET'));
  assert.equal(r.windows.weekly.status, 'unavailable');
});
test('Claude invalid, absent and expired data are not zero', () => {
  for (const v of [null, undefined, true, false, '9', -1, 101, NaN, Infinity]) {
    assert.equal(normalizeClaude({ rate_limits: { seven_day: {used_percentage: v, resets_at: now+1000} } }, now).windows.weekly.status, 'unavailable');
  }
  for (const input of [null, [], {}, { rate_limits: null }, { rate_limits: 'wrong' }]) {
    assert.equal(normalizeClaude(input, now).windows.weekly.status, 'unavailable');
  }
  assert.equal(normalizeClaude({ rate_limits: { seven_day: window(9, now) } }, now).windows.weekly.status, 'expired');
  for (const reset of [null, true, '1800001000', -1, 1800001000000]) {
    assert.equal(normalizeClaude({ rate_limits: { seven_day: window(9, reset) } }, now).windows.weekly.status, 'unavailable');
  }
});
test('zero and hundred are valid', () => {
  for (const used of [0, 100, 9.5]) {
    assert.equal(normalizeClaude({ rate_limits: { seven_day: window(used) } }, now).windows.weekly.remainingPercent, 100-used);
  }
});
test('Codex duration determines week, not primary/secondary position', () => {
  for (const bucket of [{primary: codexWindow()}, {secondary: codexWindow(), primary: codexWindow(4, 300)}]) {
    const r = normalizeCodex({ rateLimitsByLimitId: { codex: bucket } }, now);
    assert.equal(r.windows.weekly.remainingPercent, 97);
    assert.equal(r.freshness, 'query-response');
  }
  assert.equal(normalizeCodex({ rateLimits: { primary: codexWindow() } }, now).windows.weekly.remainingPercent, 97);
});
test('Codex map does not fall through to unrelated bucket or legacy', () => {
  for (const map of [{}, {other: {primary: codexWindow()}}, {codex: null}]) {
    const r = normalizeCodex({ rateLimitsByLimitId: map, rateLimits: {primary: codexWindow()} }, now);
    assert.equal(r.windows.weekly.status, 'unavailable');
  }
  const r = normalizeCodex({ accountId: 'SECRET', rateLimits: { primary: codexWindow(), credits: {balance: 'SECRET'} } }, now);
  assert.ok(!JSON.stringify(r).includes('SECRET'));
});
test('Codex missing, invalid and ambiguous weeks fail closed', () => {
  for (const primary of [null, codexWindow(null), codexWindow(true), codexWindow(101), codexWindow(3, 300)]) {
    assert.equal(normalizeCodex({ rateLimits: { primary } }, now).windows.weekly.status, 'unavailable');
  }
  assert.equal(normalizeCodex({ rateLimits: {primary: codexWindow(), secondary: codexWindow(5)} }, now).windows.weekly.status, 'unavailable');
});
test('explicit Codex bucket identity conflicts fail closed',()=>{
  const bucket={limitId:'codex_other',primary:codexWindow()};
  for(const input of [{rateLimits:bucket},{rateLimitsByLimitId:{codex:bucket}}]) {
    assert.equal(normalizeCodex(input,now).windows.weekly.status,'unavailable');
  }
});
