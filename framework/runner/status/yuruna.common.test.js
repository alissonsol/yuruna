/*
  LICENSEURI https://yuruna.link/license
  Copyright (c) 2019-2026 by Alisson Sol et al.
  GUID: 42bcedaf-cf56-4cdd-a7de-021f1addaedb
  Version: 2026.12.18

  Framework-free checks for framework/runner/status/yuruna.common.js. Run: node yuruna.common.test.js
  (exit 0 = pass). No package.json / test runner in the repo, so this uses the Node
  built-in assert + vm modules and a minimal document/window shim -- enough to load the
  browser IIFE and exercise its exported surface plus source-structure guards.

  Covers two yuruna.common.js invariants:
    - renderStatus guards banner/noData (matching applyBanner) so an id drift degrades
      gracefully instead of throwing out of the poll loop;
    - bootIndex reuses the shared BANNER_TEXT via Object.assign instead of a duplicate
      literal, so the two banner tables cannot silently diverge.
*/
'use strict';
var fs = require('fs');
var vm = require('vm');
var assert = require('assert');
var path = require('path');

var file = path.join(__dirname, 'yuruna.common.js');
var src = fs.readFileSync(file, 'utf8');

// U+2014 em-dash via char code so this test file stays plain ASCII.
var EMDASH = String.fromCharCode(0x2014);

// --- REGION: makeEl
function makeEl() {
  return {
    textContent: '', innerHTML: '', className: '', value: '', style: {},
    addEventListener: function () {}, appendChild: function () {},
    setAttribute: function () {}, getAttribute: function () { return null; },
    querySelector: function () { return null; }, querySelectorAll: function () { return []; },
    classList: { add: function () {}, remove: function () {}, toggle: function () {} }
  };
}

// getElementById returns null for every id -> simulates the DOM-id drift the guard defends.
var documentShim = {
  getElementById: function () { return null; },
  createElement: function () { return makeEl(); },
  addEventListener: function () {},
  querySelector: function () { return null; },
  querySelectorAll: function () { return []; },
  title: '', body: makeEl()
};
var windowShim = {
  location: { hostname: 'test', href: '', search: '', pathname: '/' },
  addEventListener: function () {}, removeEventListener: function () {},
  navigator: { userAgent: 'node' },
  localStorage: { getItem: function () { return null; }, setItem: function () {}, removeItem: function () {} },
  setTimeout: function () { return 0; }, clearTimeout: function () {},
  setInterval: function () { return 0; }, clearInterval: function () {}
};
windowShim.window = windowShim;
var sandbox = {
  window: windowShim, document: documentShim, console: console,
  navigator: windowShim.navigator, localStorage: windowShim.localStorage,
  location: windowShim.location,
  fetch: function () { return Promise.resolve({ ok: true, json: function () { return Promise.resolve({}); }, text: function () { return Promise.resolve('{}'); } }); },
  setTimeout: function () { return 0; }, clearTimeout: function () {},
  setInterval: function () { return 0; }, clearInterval: function () {}
};
sandbox.globalThis = sandbox;
Object.keys(windowShim).forEach(function (key) {
  if (!Object.prototype.hasOwnProperty.call(sandbox, key)) sandbox[key] = windowShim[key];
});
// Classic browser scripts register catalogs on the global object (`this`),
// which is the same object as window in a real page.
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox, { filename: 'yuruna.common.js' });

var Y = sandbox.window.Yuruna;
assert.ok(Y, 'window.Yuruna should be mounted after load');

// (1) Defensive contract: applyBanner tolerates a missing #banner (getElementById -> null).
//     renderStatus mirrors this contract for banner + noData.
assert.doesNotThrow(function () {
  Y.applyBanner({ overallStatus: 'pass', guests: [{}] }, null, null);
}, 'applyBanner must not throw when #banner is absent');

var bannerEl = makeEl();
var getElementById = documentShim.getElementById;
documentShim.getElementById = function (id) { return id === 'banner' ? bannerEl : null; };
Y.applyBanner({ overallStatus: 'pass', degraded: true, quarantinedGuestCount: 2, guests: [{}] }, null, { running: true });
assert.strictEqual(bannerEl.className, 'degraded', 'quarantine skips must qualify a pass');
Y.applyBanner({ overallStatus: 'fail', quarantinedGuestCount: 1, guests: [{}] }, null, { running: true });
assert.strictEqual(bannerEl.className, 'fail', 'quarantine skips cannot demote a failure');
var faultData = {
  overallStatus: 'pass', cycleStartTimeUtc: '2026-10-12T12:44:04Z',
  runnerFault: {
    failureClass: 'config_gate_failed', errorMessage: '<script>bad()</script>',
    attemptStartedAtUtc: '2026-10-12T13:37:27Z', frameworkCommitSha: 'abc123',
    recordPath: 'runner-attempts/abc123/config-gate.json',
    transcriptPath: 'runner-attempts/abc123/config-gate.log'
  }
};
Y.applyBanner(faultData, null, { running: true });
assert.strictEqual(bannerEl.className, 'preflight-failed', 'a preflight failure needs a yellow state above the prior passing cycle');
assert.strictEqual(faultData.overallStatus, 'pass', 'displaying an attempt failure must preserve the completed cycle verdict');
Y.applyBanner({ runnerFault: faultData.runnerFault }, null, { running: true });
assert.strictEqual(bannerEl.className, 'preflight-failed', 'a first-attempt failure needs no completed cycle to be visible');
var updateFault = { failureClass: 'bootstrap_sync', stage: 'FrameworkPull', errorMessage: 'remote history changed' };
Y.applyBanner({ overallStatus: 'pass', runnerFault: updateFault }, null, { running: true });
assert.strictEqual(bannerEl.className, 'preflight-failed', 'a framework update failure is a yellow preflight refusal');
Y.applyBanner({ runnerFault: { failureClass: 'bootstrap_sync', stage: 'GuestBootstrap' } }, null, { running: true });
assert.strictEqual(bannerEl.className, 'fail', 'bootstrap failures inside a cycle must remain red');
Y.applyBanner({ overallStatus: 'pass', cycleStartTimeUtc: '2026-10-12T12:44:04Z' }, null, { running: true });
assert.strictEqual(bannerEl.className, 'pass', 'a cleared update fault restores the completed verdict');
Y.applyBanner({ runnerFault: { failureClass: 'inner_exited' } }, null, { running: true });
assert.strictEqual(bannerEl.className, 'fail', 'runner crashes must remain red');
Y.applyBanner({ overallStatus: 'fail', guests: [{}] }, null, { running: true });
assert.strictEqual(bannerEl.className, 'fail', 'failed guest cycles must remain red');
Y.applyBanner(faultData, null, { running: false });
assert.strictEqual(bannerEl.className, 'stopped', 'verified stopped runner keeps precedence');
// (1b) A running cycle whose step watchdog stood down, or whose step heartbeat is
//      past its bound, reads as degraded rather than as ordinary progress.
var bannerTextEl = makeEl();
documentShim.getElementById = function (id) { return id === 'banner' ? bannerEl : (id === 'banner-text' ? bannerTextEl : null); };
var cycleWait = { running: true, cyclePauseReached: true };
['pass', 'fail'].forEach(function (result) {
  var data = { overallStatus: result, guests: [{}], cyclePaused: true };
  Y.applyBanner(data, null, { running: true });
  assert.strictEqual(bannerTextEl.textContent, Y.t('status.pausing_after_cycle'));
  Y.applyBanner(data, null, cycleWait);
  assert.strictEqual(bannerTextEl.textContent, Y.t('status.paused'));
  [null, { cyclePauseReached: true }, { running: true, cyclePauseReached: false }].forEach(function (runner) {
    Y.applyBanner(data, null, runner);
    assert.strictEqual(bannerTextEl.textContent, Y.t('status.pausing_after_cycle'));
  });
  Y.applyBanner(data, null, { running: false, cyclePauseReached: true });
  assert.strictEqual(bannerEl.className, 'stopped');
  data.cyclePaused = false;
  Y.applyBanner(data, null, cycleWait);
  assert.strictEqual(bannerEl.className, result);
});
Y.applyBanner({ overallStatus: 'running', guests: [{}], cyclePaused: true }, null, cycleWait);
assert.strictEqual(bannerTextEl.textContent, Y.t('status.pausing_after_cycle'));
var runningData = { overallStatus: 'running', cycleStartTimeUtc: '2026-10-24T10:00:00Z', guests: [{}] };
var lapse = '2026-10-24T10:03:00Z inner.pid never appeared in 180s [stepSeconds=3600 preambleSeconds=600]';
Y.applyBanner(runningData, null, { running: true, liveness: 'ok', watchdogLapsed: null });
assert.strictEqual(bannerEl.className, 'running', 'a guarded cycle making progress stays an ordinary run');
Y.applyBanner(runningData, null, { running: true, liveness: 'ok', watchdogLapsed: lapse });
assert.strictEqual(bannerEl.className, 'degraded', 'a cycle without its step watchdog is shown as such');
assert.strictEqual(bannerTextEl.textContent, Y.t('status.banner_unguarded'));
Y.applyBanner(runningData, null, { running: true, liveness: 'stalled', boundSeconds: 3600, stepHeartbeatAgeSeconds: 3700, watchdogLapsed: lapse });
assert.strictEqual(bannerEl.className, 'degraded', 'a stalled cycle is shown as stalled');
assert.strictEqual(bannerTextEl.textContent, Y.t('status.banner_stalled', { boundSeconds: 3600 }));
assert.ok(bannerTextEl.textContent.indexOf('3700') === -1, 'the live age stays out of the aria-live banner');
Y.applyBanner({ overallStatus: 'running', stepPaused: true, stepPausedSinceUtc: '', guests: [{}] },
  { code: 'sequence_paused_waiting_resume' }, { running: true, liveness: 'stalled', boundSeconds: 3600, watchdogLapsed: lapse });
assert.strictEqual(bannerEl.className, 'paused', 'a hold the operator chose keeps its own banner');
Y.applyBanner({ overallStatus: 'pass', guests: [{}] }, null, { running: true, liveness: 'idle', watchdogLapsed: lapse });
assert.strictEqual(bannerEl.className, 'pass', 'a finished cycle keeps its verdict');
Y.applyBanner(runningData, null, { running: false, watchdogLapsed: lapse });
assert.strictEqual(bannerEl.className, 'stopped', 'a stopped runner keeps precedence over a guard state');
// (1c) A recovery ledger that cannot be read or written stops every automatic
//      repair; the banner says so whatever else it shows.
var recoveryOff = { running: true, liveness: 'ok', recoveryDisabled: 'ledger-unwritable' };
Y.applyBanner(runningData, null, recoveryOff);
assert.strictEqual(bannerEl.className, 'degraded', 'a run without automatic recovery is not an ordinary run');
assert.ok(bannerTextEl.textContent.indexOf(Y.t('status.banner_recovery_disabled')) >= 0, 'the banner names the disabled recovery');
Y.applyBanner({ runnerFault: { failureClass: 'inner_exited' } }, null, recoveryOff);
assert.strictEqual(bannerEl.className, 'fail', 'a failed attempt stays red');
assert.ok(bannerTextEl.textContent.indexOf(Y.t('status.banner_recovery_disabled')) >= 0, 'the failure banner also says no repair will run');
Y.applyBanner(runningData, null, { running: true, liveness: 'ok', recoveryDisabled: '' });
assert.strictEqual(bannerEl.className, 'running', 'a usable ledger leaves the banner alone');
documentShim.getElementById = getElementById;
var faultEl = makeEl();
Y.renderRunnerFault(faultEl, { runnerFault: updateFault });
assert.match(faultEl.className, /preflight-failed/, 'the update fault notice uses the yellow style');
assert.match(faultEl.innerHTML, /badge preflight-failed/, 'the update fault badge uses the yellow style');
Y.renderRunnerFault(faultEl, faultData);
assert.strictEqual(faultEl.hidden, false);
assert.match(faultEl.innerHTML, /&lt;script&gt;bad\(\)&lt;\/script&gt;/, 'diagnostic text is escaped');
assert.match(faultEl.innerHTML, /href="runtime\/runner-attempts\/abc123\/config-gate\.log"/);
faultData.runnerFault.transcriptPath = '../secrets.txt';
faultData.runnerFault.recordPath = 'javascript:alert(1)';
Y.renderRunnerFault(faultEl, faultData);
assert.doesNotMatch(faultEl.innerHTML, /href=/, 'evidence links cannot leave the attempt directory');
faultData.runnerFault.recordPath = 'runner.watchdog-kill.json';
Y.renderRunnerFault(faultEl, faultData);
assert.match(faultEl.innerHTML, /href="runtime\/runner\.watchdog-kill\.json"/, 'the exact watchdog evidence filename is safe to link');
Y.renderRunnerFault(faultEl, { overallStatus: 'pass' });
assert.strictEqual(faultEl.hidden, true, 'a successful new attempt clears the notice');
assert.strictEqual(faultEl.innerHTML, '');

var attemptsEl = makeEl();
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [Object.assign({ passed: false }, updateFault)] });
assert.match(attemptsEl.innerHTML, /badge preflight-failed/, 'retained framework update failures stay yellow');
var retainedFailure = {
  attemptGeneration: 'runner:7', passed: false, failureClass: 'config_gate_failed',
  startedAtUtc: '2026-10-18T01:38:32Z', finishedAtUtc: '2026-10-18T01:38:48Z',
  description: '<script>network failure</script>', frameworkCommitSha: 'abc123',
  recordPath: 'runner-attempts/e4451d5a1c194cc455cbc6b2/config-gate.json',
  transcriptPath: 'runner-attempts/e4451d5a1c194cc455cbc6b2/config-gate.log'
};
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [
  { attemptGeneration: 'runner:8', passed: true, failureClass: '' }, retainedFailure
] });
assert.match(attemptsEl.innerHTML, /preflight-failed/, 'recovery must retain a yellow historical preflight failure');
assert.match(attemptsEl.innerHTML, /&lt;script&gt;network failure&lt;\/script&gt;/);
assert.match(attemptsEl.innerHTML, /runtime\/runner-attempts\/e4451d5a1c194cc455cbc6b2\/config-gate\.log/);
assert.strictEqual((attemptsEl.innerHTML.match(/<li\b/g) || []).length, 1, 'successful attempts are not failures');
retainedFailure.recordPath = 'runner-attempts/../secrets.json';
retainedFailure.transcriptPath = 'https://example.com/steal';
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [retainedFailure] });
assert.doesNotMatch(attemptsEl.innerHTML, /href=/, 'historical diagnostic links must stay in the retained attempt');
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [] });
assert.doesNotMatch(attemptsEl.innerHTML, /<li\b/, 'empty history must clear old failures');
var emptyAttemptText = attemptsEl.innerHTML;
Y.renderRunnerAttempts(attemptsEl, null);
assert.notStrictEqual(attemptsEl.innerHTML, emptyAttemptText, 'unavailable history must not claim there were no failures');
var olderFailure = {
  attemptGeneration: 'runner:3', passed: false, failureClass: 'inner_exited',
  startedAtUtc: '2026-10-17T01:38:32Z', finishedAtUtc: '2026-10-17T01:40:48Z',
  description: 'inner exited 3', frameworkCommitSha: 'abc123',
  recordPath: 'runner-attempts/0123456789abcdef01234567/runner-fault.json', transcriptPath: ''
};
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [{ attemptGeneration: 'runner:9', passed: true, failureClass: '' }], olderFailures: [olderFailure] });
assert.strictEqual((attemptsEl.innerHTML.match(/<li\b/g) || []).length, 1, 'a failure kept past the window of latest attempts is still listed');
assert.match(attemptsEl.innerHTML, /runtime\/runner-attempts\/0123456789abcdef01234567\/runner-fault\.json/);
Y.renderRunnerAttempts(attemptsEl, { schemaVersion: 1, attempts: [], olderFailures: 'not-a-list' });
assert.doesNotMatch(attemptsEl.innerHTML, /<li\b/, 'a malformed list of older failures is ignored');

// (1d) The outer runner's report: the commit it loaded and when it started.
//      A runner keeps that code until it restarts, so this is how a runner
//      older than the host's checkout shows itself.
assert.strictEqual(typeof Y.renderRunnerResident, 'function', 'Y.renderRunnerResident is exported');
var residentEl = makeEl();
residentEl.hidden = true;
var residentCommit = 'a507e41ad' + '0123456789abcdef0123456789abcde';
Y.renderRunnerResident(residentEl, { runnerResident: { commitSha: residentCommit, startedAtUtc: '2026-10-25T03:13:08Z' } });
assert.strictEqual(residentEl.hidden, false, 'a reported runner is shown');
assert.ok(residentEl.textContent.indexOf('a507e41ad') >= 0, 'the line names the commit: ' + residentEl.textContent);
assert.ok(residentEl.textContent.indexOf('a507e41ad0') === -1, 'the commit is shortened to nine characters');
assert.ok(residentEl.textContent.indexOf(Y.fmtDate('2026-10-25T03:13:08Z')) >= 0, 'the line names the start time: ' + residentEl.textContent);
Y.renderRunnerResident(residentEl, { runnerResident: { commitSha: '<b>x</b>', startedAtUtc: '2026-10-25T03:13:08Z' } });
assert.ok(residentEl.textContent.indexOf('<b>x</b>') >= 0, 'markup in the report stays text');
assert.strictEqual(residentEl.innerHTML, '', 'the report is never parsed as markup');
Y.renderRunnerResident(residentEl, { overallStatus: 'pass' });
assert.strictEqual(residentEl.hidden, false);
assert.strictEqual(residentEl.textContent, Y.t('status.runner_resident_unreported'), 'a runner that has not reported says so');
Y.renderRunnerResident(residentEl, null);
assert.strictEqual(residentEl.hidden, true, 'no status document, no claim about the runner');

// (2) The shared BANNER_TEXT is exported with the five expected keys.
assert.deepStrictEqual(
  Object.keys(Y.BANNER_TEXT).sort(),
  ['fail', 'idle', 'pass', 'running', 'stopped'],
  'BANNER_TEXT must expose idle/running/pass/fail/stopped'
);

// (3) Behavioral equivalence: reusing BANNER_TEXT with only fail overridden must
//     reproduce the index dashboard BANNER table exactly (all five keys identical).
var rebuilt = Object.assign({}, Y.BANNER_TEXT, { fail: 'Incident detected ' + EMDASH + ' see details below' });
var expected = {
  idle: 'No test data available',
  running: 'Test in progress',
  pass: 'All guests operational',
  fail: 'Incident detected ' + EMDASH + ' see details below',
  stopped: 'Test runner stopped'
};
assert.deepStrictEqual(rebuilt, expected, 'Object.assign over BANNER_TEXT must reproduce the index BANNER table');

// (4) Source-structure guards (non-tautological -- they fail if the guards are removed from the source).
//     renderStatus is loop-internal (not exported), so its guard is verified here
//     structurally and behaviorally via the applyBanner contract it mirrors (see 1).
assert.match(src, /function renderStatus[\s\S]*?if \(!banner \|\| !noData \|\| !headerMachine\)/,
  'renderStatus must guard banner/noData/headerMachine before dereferencing them');
assert.match(src, /var BANNER = Object\.assign\(\{\}, BANNER_TEXT,/,
  'bootIndex must build BANNER by reusing BANNER_TEXT, not a duplicate literal');

// The cycle-folder lifecycle-suffix strip is a single shared helper, so a
// history-row URL and a perf-icicle deep-link URL cannot drift apart. The
// trailing-slash-capturing .incomplete strip must appear exactly once (in the
// helper); logFileUrl's bare-anchor variant is a distinct regex and not counted.
assert.match(src, /function stripCycleFolderSuffix\(u\)/,
  'stripCycleFolderSuffix must be defined once as the shared cycle-folder strip');
assert.strictEqual(src.split(".replace(/\\.incomplete(\\/?)$/, '$1')").length - 1, 1,
  'the trailing-slash .incomplete strip must appear once (in stripCycleFolderSuffix), not re-inlined at the two call sites');

// The optional-endpoint "fetch -> JSON or null" shape is the single
// module-level fetchJson; the per-handler jsonOrNull closures are gone, and no
// caller passes a manual ?_= cache-buster into fetchJson (which appends its own),
// so the poll URLs cannot carry a double ?_=X?_=Y.
assert.doesNotMatch(src, /function jsonOrNull/,
  'the per-handler jsonOrNull closures must be consolidated onto module-level fetchJson');
assert.doesNotMatch(src, /fetchJson\([^)]*\?_=/,
  'no fetchJson caller may append its own ?_= buster (fetchJson adds one) -- avoids a double cache-buster');

// (5) Nested-run subtree rendering. The nested helpers are loop-internal (not
//     exported), so verify their presence + wiring structurally. `nestedChildrenIndex`
//     is a pure map->index builder; exercise it directly by evaluating just that
//     function in the sandbox so a real behavioral check backs the source guards.
assert.match(src, /function nestedChildrenIndex\(nested\)/,
  'nestedChildrenIndex must build the parentId -> children index for nested tiles');
assert.match(src, /function renderNestedNode\(node, byParent, data, depth\)/,
  'renderNestedNode must render a nested sub-tile recursively');
assert.match(src, /function renderOrphanNested\(byParent, sequences, guests, data\)/,
  'renderOrphanNested must be the safety net for parentless nested nodes');
assert.match(src, /renderNestedChildren\(seq\.name, byParent, data, 1\)/,
  'each sequence card must graft nested children matched by parentId === seq.name');
assert.match(src, /data\.cycleFolderUrl \+ node\.logRel/,
  'a nested tile must deep-link via the LIVE cycleFolderUrl + node.logRel (survives the .incomplete rename)');

// Behavioral: pull nestedChildrenIndex out of the source and confirm it groups
// by parentId and stable-sorts by startedAt. Non-tautological -- fails if the
// grouping/sort logic regresses.
var nciSrc = src.match(/function nestedChildrenIndex\(nested\)[\s\S]*?\n    \}/);
assert.ok(nciSrc, 'nestedChildrenIndex source must be extractable for the behavioral check');
var nci = new Function(nciSrc[0] + '\nreturn nestedChildrenIndex;')();
var idx = nci({
  'p/b': { id: 'p/b', parentId: 'p', name: 'b', startedAt: '2026-01-01T00:00:02Z' },
  'p/a': { id: 'p/a', parentId: 'p', name: 'a', startedAt: '2026-01-01T00:00:01Z' },
  'p/a/deep': { parentId: 'p/a', name: 'deep' }
});
assert.strictEqual(idx['p'].length, 2, 'two children group under parent p');
assert.strictEqual(idx['p'][0].name, 'a', 'children sort by startedAt (a before b)');
assert.strictEqual(idx['p/a'][0].id, 'p/a/deep', 'a deeper node groups under its own parent id');
assert.strictEqual(idx['p/a'][0].id && idx['p/a'][0].name, 'deep', 'missing id is backfilled from the map key');

// (7) Lab-health hold banner. The gate raises control.lab-hold from the cycle
//     process while a service the host had been reaching is away; status.json
//     mirrors it as labHold/labHoldAreas. Two properties matter and both are
//     silent when they break: the hold must NAME the service (a generic
//     "paused" sends an operator hunting for whoever pressed pause, when the
//     fix is a VM somewhere else), and an operator pause must still win over it.
var pbt = Y.pauseBannerText;
assert.strictEqual(pbt(false, false, 'running', null, false, []), null,
  'no pause and no hold leaves the banner to the run status');
assert.strictEqual(pbt(false, false, 'running', null, true, ['stash-service']),
  'Lab hold -- waiting for stash-service',
  'a hold names the area it is waiting for');
assert.strictEqual(pbt(false, false, 'running', null, true, ['stash-service', 'download-agent-service']),
  'Lab hold -- waiting for stash-service, download-agent-service',
  'multiple held areas are listed');
assert.strictEqual(pbt(false, false, 'running', null, true, []),
  'Lab hold -- waiting for a lab service',
  'a hold with no area list still reads as a hold, not as nothing');
assert.strictEqual(pbt(true, false, 'running', null, true, ['stash-service']),
  'Test pausing (after step)',
  'the operator pause outranks the hold: they are present and did not cause it');
assert.strictEqual(pbt(false, true, 'pass', null, true, ['stash-service'], null, null, cycleWait),
  'Test paused',
  'an effective cycle-pause also outranks the hold');

// (8) A step-pause holds the runner while the guest keeps running, so the
//     banner has to say more than that someone pressed pause: how long the hold
//     has run, and that a guest is live under it. Both are what turn a hold that
//     is quietly costing a boot-time prompt into something an operator can see.
//     The age is bucketed on purpose -- the banner is an aria-live region, and a
//     per-minute counter would re-announce itself for as long as the hold lasts.
var pausedAction = { code: 'sequence_paused_waiting_resume', vmName: 'test-guest.ubuntu.server.24-01' };
var ageMinutes = function(m) { return new Date(Date.now() - m * 60000).toISOString(); };
assert.strictEqual(pbt(true, false, 'running', { code: 'sequence_paused_waiting_resume' }, false, [], ageMinutes(0)),
  'Test paused',
  'a hold younger than the first bucket reads as a plain pause');
assert.strictEqual(pbt(true, false, 'running', { code: 'sequence_paused_waiting_resume' }, false, [], ageMinutes(7)),
  'Test paused -- 5m+',
  'the age is reported at the bucket it has crossed, not to the minute');
assert.strictEqual(pbt(true, false, 'running', pausedAction, false, [], ageMinutes(35)),
  'Test paused -- 30m+, guest test-guest.ubuntu.server.24-01 running',
  'a live guest under the hold is named alongside its age');

// The runner states the pause in a code. That is what makes the sentence
// beside it ordinary prose again: reword it, or translate it, and the badge
// still flips, because nothing reads the words to decide.
assert.strictEqual(pbt(true, false, 'running',
    { code: 'sequence_paused_waiting_resume', line: 'Pausado, aguardando retomada.' }, false, [], ageMinutes(0)),
  'Test paused',
  'the code decides, so a translated sentence is still a recognized pause');
assert.strictEqual(pbt(true, false, 'running',
    { code: 'step_running', line: '[3/9] Paused (waiting for resume)' }, false, [], ageMinutes(0)),
  'Test pausing (after step)',
  'a different code keeps the armed pause from being upgraded by the stale sentence');
['', undefined, null, 'unknown_state'].forEach(function (code) {
  assert.strictEqual(pbt(true, false, 'running',
      { code: code, line: '[1/5] Paused (waiting for resume)' }, false, [], ageMinutes(0)),
    'Test pausing (after step)',
    'a missing/empty/unknown code cannot use display prose to establish a pause');
});
assert.strictEqual(Y.actionText({ code: 'sequence_paused_waiting_resume', label: '[1/5]', line: 'Pausado.' }),
  '[1/5] Paused, waiting for resume.',
  'coded actions render from the reader catalog while preserving the structural label');
assert.strictEqual(Y.actionText({ line: 'Producer display detail' }), 'Producer display detail',
  'untyped display details remain visible without deciding machine state');
assert.strictEqual(pbt(true, false, 'running', pausedAction, false, [], ageMinutes(150)),
  'Test paused -- 2h+, guest test-guest.ubuntu.server.24-01 running',
  'holds past an hour read in hours');
assert.strictEqual(pbt(true, false, 'running', pausedAction, false, []),
  'Test paused -- guest test-guest.ubuntu.server.24-01 running',
  'a missing stamp still names the guest: the flag is the truth about the hold');
assert.strictEqual(pbt(false, false, 'running', pausedAction, false, [], ageMinutes(35)),
  null,
  'no hold means no banner, whatever the stamps say');

// (9) The config editor saves test.config.yml back, and guestSequence in that
//     file is the fallback a cycle reads only when no plan resolves from
//     test/test.runner.yml in the project repository. An edit to that field
//     that silently changes nothing is the worst thing this editor can do, so
//     the field carries a note, the note is actually rendered, and it is fed
//     by the plan the cycle already recorded rather than by a second resolver.
assert.ok(/function guestSequenceNote\(/.test(src),
  'the guestSequence field must carry a note saying what really chooses the guests');
assert.ok(/if \(isguestSequenceArray\(value\)\) \{ children\.appendChild\(guestSequenceNote\(\)\); \}/.test(src),
  'the note must be rendered by the array renderer, not merely defined');
assert.ok(/function loadResolvedPlan\(\)\s*\{[\s\S]{0,200}runtime\/status\.json/.test(src),
  'the note must read the plan the cycle recorded, not resolve one of its own');
assert.ok(/loadGuestFolders\(\),\s*\r?\n\s*loadResolvedPlan\(\)/.test(src),
  'the plan must load with the config, or the note renders before it arrives');

// Config numbers remain typed data while the keyboard owns an unfinished edit.
var numericSource = src.match(/function buildNumberInput\(value, parent, key\)[\s\S]*?\n    \}/);
assert.ok(numericSource, 'numeric editor is present');
var buildNumber = new Function('document', numericSource[0] + '\nreturn buildNumberInput;')({
  createElement: function () {
    return { value: '', attributes: {}, setAttribute: function (name, value) { this.attributes[name] = value; } };
  }
});
var config = { count: 12 };
var numeric = buildNumber(12, config, 'count');
['', '-', '+', '1.', '1e', '1,5', '1,234', 'NaN', 'Infinity', '0x10', '1 000'].forEach(function (raw) {
  numeric.value = raw;
  numeric.onchange();
  assert.strictEqual(config.count, 12, 'incomplete/ambiguous number must not replace config: ' + raw);
  assert.strictEqual(numeric.attributes['aria-invalid'], 'true');
});
numeric.value = '23';
numeric.oncompositionstart();
numeric.onchange();
numeric.onkeydown({ key: 'Enter', preventDefault: function () {} });
assert.strictEqual(config.count, 12, 'composition cannot commit its intermediate value');
numeric.oncompositionend();
assert.strictEqual(config.count, 12, 'composition ending alone is not an explicit commit');
numeric.onchange();
assert.strictEqual(config.count, 23);
numeric.value = '-0.25';
numeric.onblur();
assert.strictEqual(config.count, -0.25, 'valid blur commits a typed decimal');
numeric.value = '99';
var escapedField = false;
numeric.onkeydown({ key: 'Escape', preventDefault: function () {}, stopPropagation: function () { escapedField = true; } });
assert.strictEqual(escapedField, true, 'field Escape cannot bubble into editor exit');
assert.strictEqual(config.count, -0.25, 'cancel preserves last committed number');
assert.strictEqual(numeric.value, '-0.25');
numeric.value = '6.02e2';
numeric.onkeydown({ key: 'Enter', preventDefault: function () {} });
assert.strictEqual(config.count, 602);
assert.strictEqual(numeric.attributes['aria-invalid'], 'false');


// Exercise the actual combobox with legacy key codes and no Pointer Events.
var selectSource = src.match(/function buildCustomSelect\(opts\)[\s\S]*?\n    \}/);
assert.ok(selectSource, 'custom select implementation is present');
function selectElement() {
  var el = {children: [], attributes: {}, className: '', hidden: false, offsetTop: 0, offsetHeight: 20, scrollTop: 0, clientHeight: 100,
    appendChild: function (child) { this.children.push(child); },
    setAttribute: function (name, value) { this.attributes[name] = value; },
    removeAttribute: function (name) { delete this.attributes[name]; },
    addEventListener: function () {}, contains: function (node) { return this === node || this.children.indexOf(node) >= 0; }};
  el.classList = {add: function (name) { if (el.className.split(' ').indexOf(name) < 0) el.className += ' ' + name; },
    remove: function (name) { el.className = el.className.split(' ').filter(function (part) { return part !== name; }).join(' '); },
    toggle: function (name, selected) { if (selected) this.add(name); else this.remove(name); }};
  return el;
}
var selectDocument = {createElement: selectElement, addEventListener: function () {}, removeEventListener: function () {}, activeElement: null};
var buildSelect = new Function('window', 'document', 'var configKeyUid = 0;\n' + selectSource[0] + '\nreturn buildCustomSelect;')({}, selectDocument);
var choices = [];
var combo = buildSelect({value:'a', options:[{value:'a',label:'Alpha'},{value:'disabled',label:'Unavailable',disabled:true},{value:'b',label:'Beta'}], onChange:function (value) { choices.push(value); }});
var stopped = 0;
function selectKey(code) { combo.onkeydown({keyCode:code,preventDefault:function(){},stopPropagation:function(){stopped++;}}); }
selectKey(40);
assert.strictEqual(combo.attributes['aria-expanded'], 'true');
selectKey(40);
assert.strictEqual(combo.attributes['aria-activedescendant'], combo.children[2].children[2].id, 'arrows skip disabled values');
selectKey(27);
assert.strictEqual(stopped, 1, 'Escape cannot discard the surrounding config edit');
assert.deepStrictEqual(choices, [], 'navigation and cancellation do not commit values');
selectKey(40); selectKey(40); selectKey(13);
assert.deepStrictEqual(choices, ['b']);
assert.strictEqual(combo.children[2].children[2].attributes['aria-selected'], 'true');
assert.strictEqual(combo.attributes['aria-expanded'], 'false');

// Functional query/path bytes cannot become translator-owned messages.
var querySource = fs.readFileSync(path.join(__dirname, '../extension/download-agent-service/server/internal/httpsrv/web/assets/images.js'),'utf8').match(/function query\(img\)[\s\S]*?\n  \}/)[0];
var query = new Function(querySource + '\nreturn query;')();
assert.strictEqual(query({arch:'a&b',variant:'x y'}), '?arch=a%26b&variant=x%20y');
var logSource = src.match(/function logFileUrl\(cycleStartTimeUtc, hostKey, gitCommit, cycleFolderUrl\)[\s\S]*?\n    \}/)[0];
var logFile = new Function(logSource + '\nreturn logFileUrl;')();
assert.strictEqual(logFile('', '', '', 'log/000001.date.host.incomplete/'), 'log/000001.date.host.incomplete/000001.date.host.html');
assert.strictEqual(logFile('2026-09-18T12:00:00Z', 'host', 'abc', ''), 'log/2026-09-18T12-00-00Z.host.abc.html');

var commitSource = src.match(/function renderCommitLinks\(commits\)[\s\S]*?\n    \}/)[0];
var sourceTranslations = JSON.parse(fs.readFileSync(path.join(__dirname, '../../localization/catalogs/en-US/status.json'), 'utf8')).messages;
var sourceTranslationCalls = [];
var commitsForTest = new Function('escHtml', 'window', commitSource + '\nreturn renderCommitLinks;')(
  function(value) { return String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;'); },
  {YurunaI18n:{t:function(key) {
    sourceTranslationCalls.push(key);
    return sourceTranslations[key] ? sourceTranslations[key].message : key;
  }}});
var legacyCommit = commitsForTest([{sha:'abcd1234'}]);
assert.strictEqual(legacyCommit, 'abcd1234', 'legacy commit records keep rendering');
[
  {verification:'mirror-fresh', key:'status.git_source_mirror_fresh', label:'mirror fresh'},
  {verification:'origin-direct', key:'status.git_source_origin_direct', label:'remote'},
  {verification:'mirror-confirmed', key:'status.git_source_mirror_confirmed', label:'mirror'},
  {verification:'mirror-stale', key:'status.git_source_mirror_stale', label:'mirror stale'},
  {verification:'not-applicable', key:'status.git_source_not_applicable', label:'not applicable'}
].forEach(function (expected) {
  var record = {sha:'abcd1234ef567890', repoUrl:'https://github.com/example/project', verification:expected.verification,
    source:'mirror', repository:'example/project', ref:'main', selectedSha:'abcd1234ef567890'};
  var stored = JSON.stringify(record);
  sourceTranslationCalls = [];
  var rendered = commitsForTest([record]);
  assert.ok(rendered.indexOf('abcd1234</a><small') >= 0, expected.verification + ' label follows its commit inline');
  assert.ok(rendered.indexOf('>&nbsp;[' + expected.label + ']</small>') >= 0, expected.verification + ' displays its current source name in brackets');
  assert.ok(/^<bdi dir="ltr">[\s\S]*<\/small><\/bdi>$/.test(rendered), expected.verification + ' isolates the commit and its label as one left-to-right unit');
  assert.deepStrictEqual(sourceTranslationCalls, [expected.key], 'display names come from the stable localization key');
  assert.ok(rendered.indexOf('verification=' + expected.verification) >= 0, 'diagnostics retain the stored verification code');
  assert.ok(rendered.indexOf('href="https://github.com/example/project/commit/abcd1234ef567890"') >= 0, 'source labels preserve commit links');
  // The distinct color now comes from a class the stylesheet maps to the warning
  // token, so it holds its contrast in both color schemes.
  assert.ok(rendered.indexOf('class="source-provenance' + (expected.verification === 'mirror-stale' ? ' is-stale' : '') + '"') >= 0, 'stale verification retains its distinct color');
  assert.strictEqual(JSON.stringify(record), stored, 'presentation never rewrites retained commit records');
});
sourceTranslationCalls = [];
var unclassified = [{sha:'abcd1234'}, {sha:'ef567890', verification:'future-source'}, {sha:'12345678', verification:''}];
var unclassifiedStored = JSON.stringify(unclassified);
assert.strictEqual(commitsForTest(unclassified), 'abcd1234, ef567890, 12345678', 'plain and unknown verification records retain their existing display');
assert.deepStrictEqual(sourceTranslationCalls, [], 'unknown source codes are not presented as a known verification state');
assert.strictEqual(JSON.stringify(unclassified), unclassifiedStored, 'unclassified input remains unchanged');
var staleCommit = commitsForTest([{sha:'abcd1234',verification:'mirror-stale',source:'mirror',originCheckedAt:'2026-10-20T00:00:00Z',keyId:'<untrusted>',fallbackReason:'mirror-upstream-unreachable'}]);
assert.ok(staleCommit.indexOf('>&nbsp;[mirror stale]</small>') >= 0, 'stale source is visibly distinguished');
assert.ok(staleCommit.indexOf('fallbackReason=mirror-upstream-unreachable') >= 0, 'fallback reason is available in the source detail');
assert.ok(staleCommit.indexOf('&lt;untrusted>') >= 0, 'source metadata is escaped');
assert.ok(staleCommit.indexOf('keyId=<untrusted>') < 0, 'untrusted metadata cannot become markup');

// (9) The control proof a /go/host redirect leaves in the fragment is taken off the
//     address bar the moment the page loads and kept only for this tab: a fragment
//     never reaches a server, and stripping it is what keeps it out of a copied
//     link, a screenshot and the history entry.
(function () {
  var stored = {};
  var replaced = [];
  var proofWindow = {
    location: { hostname: 'test', href: 'http://192.0.2.10:8080/status/?x=1#yctl=1900000000.42aa.abc%3D', search: '?x=1',
      pathname: '/status/', hash: '#yctl=1900000000.42aa.abc%3D' },
    history: { replaceState: function (state, title, url) { replaced.push(url); } },
    sessionStorage: { getItem: function (k) { return stored[k] || null; }, setItem: function (k, v) { stored[k] = v; }, removeItem: function (k) { delete stored[k]; } },
    addEventListener: function () {}, removeEventListener: function () {},
    navigator: { userAgent: 'node' },
    localStorage: { getItem: function () { return null; }, setItem: function () {}, removeItem: function () {} },
    setTimeout: function () { return 0; }, clearTimeout: function () {},
    setInterval: function () { return 0; }, clearInterval: function () {}
  };
  var proofSandbox = {
    document: documentShim, console: console, navigator: proofWindow.navigator, localStorage: proofWindow.localStorage,
    fetch: sandbox.fetch, setTimeout: function () { return 0; }, clearTimeout: function () {},
    setInterval: function () { return 0; }, clearInterval: function () {}
  };
  Object.keys(proofWindow).forEach(function (key) {
    if (!Object.prototype.hasOwnProperty.call(proofSandbox, key)) proofSandbox[key] = proofWindow[key];
  });
  proofSandbox.globalThis = proofSandbox;
  proofSandbox.window = proofSandbox;
  vm.createContext(proofSandbox);
  vm.runInContext(src, proofSandbox, { filename: 'yuruna.common.js' });
  assert.strictEqual(stored.yurunaCtl, '1900000000.42aa.abc%3D', 'the proof is kept for this tab');
  assert.deepStrictEqual(replaced, ['/status/?x=1'], 'the address bar keeps the path and query and loses the fragment');
})();

// A read that never answers is given up, and the page says so.
(function () {
  var m = /var REQUEST_TIMEOUT_MS = (\d+);[\s\S]*?\n  function boundedFetch\(url, init\) \{[\s\S]*?\n  \}\n/.exec(src);
  assert.ok(m, 'boundedFetch and its timeout are defined');
  var fired = [];
  var aborted = 0;
  var ctx = {
    window: { AbortController: function () { this.signal = 'sig'; this.abort = function () { aborted++; }; } },
    fetch: function () { return new Promise(function () {}); },
    setTimeout: function (fn, ms) { fired.push({ fn: fn, ms: ms }); return 1; },
    clearTimeout: function () {},
    Promise: Promise, Object: Object, Error: Error
  };
  vm.createContext(ctx);
  vm.runInContext(m[0] + '\nthis.boundedFetch = boundedFetch;', ctx);
  var outcome = null;
  var pending = ctx.boundedFetch('runtime/status.json', { cache: 'no-store' }).then(
    function () { outcome = 'resolved'; }, function (e) { outcome = String(e && e.message); });
  assert.strictEqual(fired.length, 1, 'one timer bounds the read');
  assert.strictEqual(fired[0].ms, Number(m[1]), 'at the declared timeout');
  fired[0].fn();
  return pending.then(function () {
    assert.ok(/no answer within/.test(outcome), 'the caller is told the read ran out of time: ' + outcome);
    assert.strictEqual(aborted, 1, 'and the request is aborted, freeing the socket');
  });
})()['catch'](function (e) { console.error(e); process.exit(1); });
['runtime/status.json'].forEach(function () {
  var direct = src.match(/[^.\w]fetch\('runtime\/status\.json/g) || [];
  assert.strictEqual(direct.length, 0, 'every status.json read goes through boundedFetch');
});

// A clicked link does not hold a repaint; keyboard focus and an edited control do.
[{ name: 'yuruna.common.js', text: src },
 { name: 'yuruna.core.js', text: fs.readFileSync(path.join(__dirname, '..', 'extension', 'extension-sdk', 'webui', 'assets', 'yuruna.core.js'), 'utf8') }
].forEach(function (copy) {
  var m = /\n  function heldFocus\(active\) \{[\s\S]*?\n  \}\n/.exec(copy.text);
  assert.ok(m, copy.name + ' defines heldFocus');
  assert.ok(/if \(!heldFocus\(active\)\) \{ return false; \}/.test(copy.text), copy.name + ' asks heldFocus before holding a repaint');
  var ctx = {};
  vm.createContext(ctx);
  vm.runInContext(m[0] + '\nthis.heldFocus = heldFocus;', ctx);
  var element = function (tag, visible) {
    return { tagName: tag, isContentEditable: false, matches: function (q) {
      if (visible === 'throws') throw new Error('unsupported'); return q === ':focus-visible' && visible; } };
  };
  assert.strictEqual(ctx.heldFocus(element('A', false)), false, copy.name + ': a link the pointer clicked does not freeze the region');
  assert.strictEqual(ctx.heldFocus(element('A', true)), true, copy.name + ': keyboard focus keeps its place');
  assert.strictEqual(ctx.heldFocus(element('INPUT', false)), true, copy.name + ': a control being edited is not repainted away');
  assert.strictEqual(ctx.heldFocus(element('BUTTON', 'throws')), true, copy.name + ': an engine without :focus-visible keeps the old hold');
});

// A dropdown option commits on release where the press began, so a finger
// scrolling the list picks nothing.
assert.ok(!/el\.onpointerdown = selectItem;/.test(src), 'no option commits on press');
assert.ok(/el\.onpointerup = function \(e\) \{[\s\S]*?Math\.abs\(e\.clientX - start\.x\) > 10[\s\S]*?selectItem\(e\);/.test(src), 'an option commits on a release that barely moved');
assert.ok(/el\.onpointercancel = function \(\) \{ press = null; \};/.test(src), 'a press the browser took over for scrolling commits nothing');

// Charts are redrawn for a new width only.
assert.ok(/if \(window\.innerWidth === drawnWidth\) \{ return; \}/.test(src), 'a height-only resize (a phone toolbar) does not redraw the charts');

console.log('PASS: yuruna.common.js');
