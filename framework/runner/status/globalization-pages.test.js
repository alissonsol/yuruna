// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42c57b0c-7865-4b1b-8e41-727449a923da
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert');
const {makeEl, idsIn, createTimerQueue} = require('../extension/ui-pages.test.js');
const ROOT = path.resolve(__dirname, '../../..');
const localeManifest=JSON.parse(fs.readFileSync(path.join(ROOT, 'framework/localization/locale-manifest.json'),'utf8'));
const deliveredLocales=Object.keys(localeManifest.locales).filter(tag=>['supported','pseudo'].includes(localeManifest.locales[tag].status));
const status = fs.readFileSync(path.join(__dirname, 'yuruna.common.js'), 'utf8');
const statusDoc = {
  overallStatus: 'running', cycleStartTimeUtc: '2026-09-18T12:00:00Z', startedAt: '2026-09-18T12:00:00Z',
  hostname: 'cafe\u0301-茶-😀-عربي-\u2069\u202e<spoof>', host: 'host.ubuntu.kvm', hostID: '426d17ef0b88426b922180dad1a9e921',
  guests: [{guestKey:'guest.ubuntu.server.26', status:'running', vmName:'vm-one', steps:[{name:'New-YurunaVM', status:'pass', startedAt:'2026-09-18T12:00:00Z', finishedAt:'2026-09-18T12:01:00Z'}]}],
  history: [], sequences: [{name:'project.smoke', guests:['guest.ubuntu.server.26']}],
  gitCommit:'abcd0123', cycleFolderUrl:'log/000001.2026-09-18.12-00-00.host/'
};

// --- REGION: element
function element(tag) {
  const el=makeEl(tag); el.classList={add(c){if(!el.className.split(' ').includes(c))el.className+=' '+c;},remove(c){el.className=el.className.split(' ').filter(x=>x!==c).join(' ');},toggle(c,on){if(on===undefined)on=!this.contains(c);on?this.add(c):this.remove(c);return on;},contains(c){return el.className.split(' ').includes(c);}};
  el.getBoundingClientRect=()=>({top:0,left:0,right:100,bottom:20,width:100,height:20});
  let html = '';
  Object.defineProperty(el, 'innerHTML', {
    configurable: true,
    get() { return html; },
    set(value) { html = String(value); el.children.length = 0; }
  });
  return el;
}
function runtime(html, locale, resolver) {
  const byId={}; idsIn(html).forEach(id=>byId[id]=element('div'));
  function descendants(node) {
    return node.children.reduce((all, child) => all.concat(child, descendants(child)), []);
  }
  const picker = byId['config-document-picker'];
  if (picker) Object.defineProperties(picker, {
    options: {get() { return this.children; }},
    selectedIndex: {get() { return this.options.findIndex(option => option.value === this.value); }}
  });
  const root=element('html');root.setAttribute('lang',locale);
  const listeners={};const failures=[];const timers=createTimerQueue();
  const box={performance:require('perf_hooks').performance,console:{warn(text){if(/Yuruna i18n/.test(text))failures.push(text);},error(){},log(){}},JSON,Math,Date,Number,Object,Array,RegExp,Promise,isNaN,parseInt,parseFloat,encodeURIComponent,decodeURIComponent,
    setTimeout:timers.setTimeout,clearTimeout:timers.clearTimeout,setInterval(){return 0;},clearInterval(){},addEventListener(){},removeEventListener(){},
    navigator:{userAgent:'baseline'},location:{hostname:'fixture',origin:'https://fixture.test',pathname:'/',search:'?cycle=000001.2026-09-18.12-00-00.426d17ef0b88426b922180dad1a9e921',hash:'',href:''},
    history:{replaceState(){}},localStorage:{getItem(){return null;},setItem(){},removeItem(){}},confirm(){return true;},YurunaMeasureRenders:true,
    document:{readyState:'loading',title:'',hidden:false,activeElement:null,body:element('body'),documentElement:root,
      getElementById(id){
        return byId[id] || (byId['config-tree'] && descendants(byId['config-tree']).find(node => node.id === id)) || null;
      },
      createElement(tag) {
        const node = element(tag);
        node.focus = () => { box.document.activeElement = node; };
        return node;
      },
      createElementNS(_,name){return element(name);},createTextNode(text){return {nodeType:3,textContent:String(text)};},
      querySelector(selector){if(selector === '#t tbody'){return byId['request-rows'] || (byId['request-rows']=element('tbody'));}return null;},querySelectorAll(){return [];},addEventListener(name,fn){(listeners[name]||(listeners[name]=[])).push(fn);},removeEventListener(){}}
  };
  // The genuine constructor rather than a stub: the pages that bound a request
  // put its signal on the call and abort it when the bound expires.
  box.AbortController=AbortController;
  Object.values(byId).forEach(node => { node.focus = () => { box.document.activeElement = node; }; });
  box.fetch=(url, init)=>{
    const answer=resolver(String(url).split('?')[0], init || {});
    const body=answer.error?'{"ok":false,"error":"Fixture refused"}':(typeof answer.body==='string'?answer.body:JSON.stringify(answer.body));
    const status = answer.status || (answer.error ? 503 : 200);
    return Promise.resolve({ok:status>=200&&status<300,status,statusText:answer.error?'Unavailable':'OK',
      headers:{get:key=>(answer.headers||{})[key]||null},
      text:()=>Promise.resolve(body),json:()=>new Promise(resolve=>resolve(JSON.parse(body)))});
  };
  box.window=box;box.globalThis=box;vm.createContext(box);vm.runInContext('Intl=undefined;String.prototype.normalize=undefined;',box);
  return {box,byId,failures,descendants,settle:timers.settle,boot(){box.document.readyState='complete';(listeners.DOMContentLoaded||[]).forEach(fn=>fn());}};
}
function loadCatalog(box,domain,locale){vm.runInContext(fs.readFileSync(path.join(ROOT,'framework/localization/generated/browser',locale+'.'+domain+'.js'),'utf8'),box);}
function statusResponse(page,state,url){
  if(state==='error' && !/caching-proxy-service|host-network/.test(url))return {error:true};
  if(url==='runtime/status.json')return {body:state==='empty'?{}:statusDoc};
  if(url==='control/test-config')return {body:{language:'auto',logLevel:'Information',cycle:{cycleDelaySeconds:300},guestSequence:['guest.ubuntu.server.26']}};
  if(url==='control/config')return {body:[{id:'test-config',fileName:'test.config.yml',exists:true}]};
  if(url==='control/config/test-config')return {body:{id:'test-config',revision:'revision-1',
    document:{language:'auto',logLevel:'Information',cycle:{cycleDelaySeconds:300},guestSequence:['guest.ubuntu.server.26']},
    overrides:{},readOnly:{}}};
  if(url==='control/guest-folders')return {body:['guest.ubuntu.server.26']};
  if(url==='control/perf-aggregates')return {body:{generatedAtUtc:'2026-09-18T12:00:00Z',sequences:state==='empty'?{}:{'project.smoke':[{cycleStartedAtUtc:'2026-09-18T12:00:00Z',durationMs:1000,stepCount:1,steps:[{name:'Setup',durationMs:1000}]}]}}};
  if(url==='control/host-diagnostic')return {body:state==='empty'?'':'cafe\u0301 茶 😀 عربي <external detail>'};
  if(url==='control/runtime-env')return {body:{}};
  if(url==='control/runner-status')return {body:{running:true}};
  return {body:''};
}
async function checkStatus(){let checked=0;
  for(const locale of deliveredLocales)for(const page of ['index','config','performance','diagnostics','share-cycle'])for(const state of ['data','empty','error']){
    const html=fs.readFileSync(path.join(__dirname,page+'.html'),'utf8');const env=runtime(html,locale,url=>statusResponse(page,state,url));
    vm.runInContext(status,env.box,{filename:'yuruna.common.js'});if(locale!=='en-US')loadCatalog(env.box,'status',locale);env.boot();
    await env.settle();
    assert.deepStrictEqual(env.failures,[],page+'/'+locale+'/'+state+' catalog fallback');
    assert.strictEqual(env.box.YurunaI18n.locale(),locale);assert.strictEqual(env.box.document.documentElement.getAttribute('dir'),localeManifest.locales[locale].direction);
    const marker=env.box.YurunaFirstUsable;
    assert.ok(marker && marker.page==='framework/runner/status/'+page+'.html',page+'/'+locale+'/'+state+' did not finish actual page rendering: '+JSON.stringify(marker));
    const want=page==='share-cycle'?'static':state==='empty'&&page==='config'?'data':state;
    assert.strictEqual(marker.state,want,page+'/'+locale+'/'+state+' wrong renderer state');
    if(page==='index'&&state==='data')assert.ok(env.byId['sequence-list'].innerHTML.includes('project.smoke'));
    checked++;
  }
  console.log('PASS: '+checked+' status page/locale/state renders with Intl and normalize unavailable');
}
async function checkConfigEditing() {
  const html = fs.readFileSync(path.join(__dirname, 'config.html'), 'utf8');
  assert.match(html, /id="config-confirmation-keep"[^>]*>2 Keep my edits<\/button>/);

  function setup(resolver) {
    const calls = [];
    const returned = [];
    const env = runtime(html, 'en-US', (url, init) => {
      calls.push({url, init});
      return resolver(url, init) || statusResponse('config', 'data', url);
    });
    env.box.location.replace = url => { returned.push(url); };
    env.box.sessionStorage = {getItem: key => key === 'yurunaCtl' ? 'fixture-proof' : null};
    env.byId['config-confirmation'].hidden = true;
    // The editor associates both bare inputs and controls nested in switch wrappers with the visible key.
    const create = env.box.document.createElement;
    env.box.document.createElement = tag => {
      const node = create(tag);
      node.matches = selector => selector.split(', ').includes(tag);
      node.querySelectorAll = selector => env.descendants(node).filter(child => child.matches && child.matches(selector));
      return node;
    };
    vm.runInContext(status, env.box, {filename: 'yuruna.common.js'});
    // These assertions identify messages by catalog key and their arguments.
    env.box.YurunaI18n.t = (key, args) => key + (args ? ' ' + JSON.stringify(args) : '');
    env.boot();
    return Object.assign(env, {calls, returned});
  }

  function fire(node, event, fields) {
    const ev = Object.assign({preventDefault(){}, stopPropagation(){}}, fields);
    if (node['on' + event]) node['on' + event](ev);
    (node.listeners[event] || []).forEach(listener => listener(ev));
  }

  function controls(env) {
    return env.descendants(env.byId['config-tree']);
  }

  function byField(env, key) {
    const row = controls(env).find(node => node.className === 'tree-row' && node.children.some(child => child.title === key));
    assert.ok(row, 'row for ' + key);
    return row;
  }

  function fieldInput(env, key) {
    const input = env.descendants(byField(env, key)).find(node => node.tagName === 'INPUT');
    assert.ok(input, 'input for ' + key);
    return input;
  }

  function select(env, id) {
    const picker = env.byId['config-document-picker'];
    assert.strictEqual(picker.disabled, false);
    picker.value = id;
    fire(picker, 'change');
    return env.settle();
  }

  function change(input, value) {
    input.value = value;
    fire(input, 'input');
  }

  function revisioned(id, document, readOnly = {}, revision = 'rev-1', overrides = {}) {
    const headers = typeof revision === 'string' && revision !== 'absent' ? {ETag: '"' + revision + '"'} : {};
    return {body: {id, revision, document, overrides, readOnly}, headers};
  }

  const open = setup(url => {
    if (url === 'control/config') return {status: 403, body: {reason: 'proof-missing'}};
    if (url === 'control/config/test-config') return revisioned('test-config', {projectUrl: 'file:///operator'}, {}, null);
  });
  await open.settle();
  assert.strictEqual(open.byId['config-document-picker'].options.length, 1);
  assert.match(open.byId['config-document-note'].textContent, /status\.no_control_proof/);
  assert.match(open.byId['config-status'].textContent, /config_revision_missing/);
  assert.strictEqual(open.byId['config-save'].disabled, true);
  assert.strictEqual(fieldInput(open, 'projectUrl').value, 'file:///operator');
  assert.strictEqual(open.calls.find(call => call.url === 'control/config').init.headers['X-Yuruna-Control'], 'fixture-proof');

  const docs = [
    {id: 'test-config', fileName: 'operator.config.yml', exists: true},
    {id: 'users', fileName: 'users.yml', exists: true},
    {id: 'transports', fileName: 'transports.yml', exists: false},
    {id: 'extension:active-one', fileName: 'active-one.config.yml', exists: true}
  ];
  const list = {body: docs};
  const initial = {
    configurationService: {enabled: false, port: 8447},
    hostService: {enabled: true, port: 8183},
    cycle: {automaticRepair: {enabled: false, repairAttemptLimit: 0}, automaticHostRepairStallThreshold: 5,
      guestQuarantine: {enabled: true}, stepTimeoutSeconds: 217, stopOnFailure: false},
    networkStorage: {poolStorageMountPoint: '/pool', poolStorageNetworkPath: '//nas/pool', poolStorageSmbAccount: 'pool-user',
      stashStorageMountPoint: '/stash', stashStorageNetworkPath: '//nas/stash', stashStorageSmbAccount: 'stash-user'},
    pool: {enabled: false, configurationRepositoryUrl: 'file:///operator'},
    repositories: {gitHubToken: {secret: 'unset'}},
    vmCommunication: {delayBetweenCharactersMs: 8},
    vmImage: {refreshIntervalSeconds: 404},
    vmStart: {cachingProxyIPAddress: '192.0.2.7'},
    'hostService.enabled': false
  };
  let stored = initial;
  function editor(url, init) {
    if (url === 'control/config') return list;
    if (url === 'control/config/test-config' && init.method === 'POST') {
      stored = JSON.parse(init.body);
      return {body: {ok: true, revision: 'written'}};
    }
    if (url === 'control/config/test-config') return revisioned('test-config', stored, {
      secrets: {'repositories.gitHubToken': {defaultEntry: 'github-token', canSetReference: true}}
    });
    if (url === 'control/config/extension:active-one') {
      return revisioned('extension:active-one', {active: ['default']}, {
        framework: {hostService: {enabled: true, port: 5017}, cycle: {stepTimeoutSeconds: 30}}
      });
    }
  }
  function rowForLabel(env, label) {
    const fields = controls(env).filter(node => node.className === 'tree-key' && node.textContent === label);
    assert.strictEqual(fields.length, 1, label);
    return fields[0].parentNode;
  }
  function labeledInput(env, label) {
    const row = rowForLabel(env, label);
    const input = env.descendants(row).find(node => node.tagName === 'INPUT');
    const key = env.box.document.getElementById(input.getAttribute('aria-labelledby'));
    assert.strictEqual(key.textContent, label);
    assert.strictEqual(key.parentNode, row);
    return input;
  }
  const edit = setup(editor);
  await edit.settle();
  assert.strictEqual(labeledInput(edit, 'status.config_field_configurationservice_enabled').checked, false);
  const hostEnabled = labeledInput(edit, 'status.config_field_hostservice_enabled');
  assert.strictEqual(hostEnabled.checked, true);
  assert.strictEqual(labeledInput(edit, 'status.config_field_automaticrepair_enabled').checked, false);
  assert.strictEqual(labeledInput(edit, 'status.config_field_stoponfailure').checked, false);
  for (const [name, value] of Object.entries({
    hostservice_port: '8183', steptimeoutseconds: '217', maxattemptspercycle: '0', autorepairafterstalls: '5',
    poolstoragelocalpath: '/pool', poolstoragenetworkpath: '//nas/pool', poolstoragenetworkuser: 'pool-user',
    stashstoragelocalpath: '/stash', stashstoragenetworkpath: '//nas/stash', stashstoragenetworkuser: 'stash-user',
    configurationgiturl: 'file:///operator', chardelayms: '8', refreshseconds: '404', cachingproxyip: '192.0.2.7'
  })) assert.strictEqual(labeledInput(edit, 'status.config_field_' + name).value, value);
  assert.strictEqual(rowForLabel(edit, 'status.config_field_cycle').firstChild.getAttribute('aria-label'), 'status.config_field_cycle');
  assert.match(fieldInput(edit, 'gitHubToken').getAttribute('aria-label'), /status\.config_field_ghtoken/);
  assert.strictEqual(labeledInput(edit, 'hostService.enabled').checked, false);
  const limit = fieldInput(edit, 'repairAttemptLimit');
  limit.value = '1e';
  fire(limit, 'change');
  assert.strictEqual(limit.getAttribute('aria-invalid'), 'true');
  fire(limit, 'keydown', {key: 'Escape'});
  assert.strictEqual(limit.value, '0');
  hostEnabled.checked = false;
  fire(hostEnabled, 'change');
  fire(edit.byId['config-save'], 'click');
  await edit.settle();
  assert.deepStrictEqual(stored, {...initial, hostService: {enabled: false, port: 8183}});
  const reopened = setup(editor);
  await reopened.settle();
  assert.strictEqual(labeledInput(reopened, 'status.config_field_hostservice_enabled').checked, false);
  await select(reopened, 'extension:active-one');
  assert.ok(!envText(reopened, reopened.byId['config-tree']).includes('status.config_field_hostservice_enabled'));
  assert.match(envText(reopened, rowForLabel(reopened, 'stepTimeoutSeconds')), /30/);

  let reads = 0;
  const conflict = setup((url, init) => {
    if (url === 'control/config') return list;
    if (url === 'control/config/test-config' && init.method === 'POST') return {status: 409, body: {reason: 'config_revision_conflict'}};
    if (url === 'control/config/test-config') {
      reads++;
      return revisioned('test-config', {projectUrl: 'file:///stored-' + reads, repositories: {gitHubToken: {secret: 'dangling'}}},
        {secrets: {'repositories.gitHubToken': {entry: 'missing-token', defaultEntry: 'github-token', canSetReference: false}}},
        'rev-' + reads, {projectUrl: {source: 'pool-manifest', value: 'file:///effective'}});
    }
  });
  await conflict.settle();
  assert.strictEqual(conflict.byId['config-document-picker'].options[0].textContent, 'operator.config.yml');
  assert.match(envText(conflict, byField(conflict, 'projectUrl')), /file:\/\/\/effective/);
  assert.match(envText(conflict, byField(conflict, 'gitHubToken')), /status\.config_secret_dangling/);
  assert.match(envText(conflict, byField(conflict, 'gitHubToken')), /vault:missing-token/);
  assert.strictEqual(conflict.descendants(byField(conflict, 'gitHubToken')).some(node => node.tagName === 'INPUT'), false);
  change(fieldInput(conflict, 'projectUrl'), 'file:///my-edit');
  fire(conflict.byId['config-save-start'], 'click');
  await conflict.settle();
  assert.strictEqual(conflict.byId['config-confirmation'].hidden, false);
  assert.strictEqual(conflict.box.document.activeElement, conflict.byId['config-confirmation-keep']);
  assert.match(conflict.byId['config-confirmation-detail'].textContent, /"count":1/);
  assert.strictEqual(conflict.calls.filter(call => call.url === 'control/start-cycle').length, 0);
  const firstWrite = conflict.calls.find(call => call.init.method === 'POST');
  assert.strictEqual(firstWrite.init.headers['If-Match'], '"rev-1"');
  assert.strictEqual(JSON.parse(firstWrite.init.body).projectUrl, 'file:///my-edit');
  assert.deepStrictEqual(JSON.parse(firstWrite.init.body).repositories.gitHubToken, {secret: 'dangling'});
  fire(conflict.byId['config-confirmation-keep'], 'click');
  assert.strictEqual(conflict.byId['config-save'].disabled, true);
  assert.strictEqual(conflict.byId['config-save-start'].disabled, true);
  assert.strictEqual(fieldInput(conflict, 'projectUrl').value, 'file:///my-edit');
  fire(conflict.byId['config-save'], 'click');
  await conflict.settle();
  assert.strictEqual(conflict.calls.filter(call => call.init.method === 'POST').length, 1);
  assert.strictEqual(reads, 1);
  await select(conflict, 'users');
  assert.match(conflict.byId['config-confirmation-title'].textContent, /config_switch_title/);
  fire(conflict.byId['config-confirmation-keep'], 'click');
  assert.strictEqual(conflict.byId['config-document-picker'].value, 'test-config');
  assert.strictEqual(fieldInput(conflict, 'projectUrl').value, 'file:///my-edit');

  const reload = setup((url, init) => {
    if (url === 'control/config') return list;
    if (url === 'control/config/test-config' && init.method === 'POST') return {status: 409, body: {reason: 'config_revision_conflict'}};
    if (url === 'control/config/test-config') return revisioned('test-config', {projectUrl: 'file:///stored-' + (++reads)}, {}, 'rev-' + reads);
  });
  await reload.settle();
  change(fieldInput(reload, 'projectUrl'), 'file:///edit');
  fire(reload.byId['config-save'], 'click');
  await reload.settle();
  fire(reload.byId['config-confirmation-proceed'], 'click');
  await reload.settle();
  assert.strictEqual(fieldInput(reload, 'projectUrl').value, 'file:///stored-3');
  assert.strictEqual(reload.byId['config-save'].disabled, false);

  for (const refusal of [
    {status: 400, reason: 'config_leaf_readonly', canRetry: true},
    {status: 428, reason: 'config_revision_required', canRetry: false}
  ]) {
    const refused = setup((url, init) => {
      if (url === 'control/config') return list;
      if (url === 'control/config/test-config' && init.method === 'POST') {
        return {status: refusal.status, body: {reason: refusal.reason}};
      }
      if (url === 'control/config/test-config') return revisioned('test-config', {projectUrl: 'file:///stored'});
    });
    await refused.settle();
    change(fieldInput(refused, 'projectUrl'), 'file:///my-edit');
    fire(refused.byId['config-save'], 'click');
    await refused.settle();
    assert.match(refused.byId['config-status'].textContent, new RegExp('status\\.api_' + refusal.reason));
    assert.strictEqual(refused.byId['config-save'].disabled, !refusal.canRetry);
    assert.strictEqual(fieldInput(refused, 'projectUrl').value, 'file:///my-edit');
  }

  const transports = setup((url, init) => {
    if (url === 'control/config') return list;
    if (url === 'control/config/transports' && init.method === 'POST') return {body: {ok: true, revision: 'written'}};
    if (url === 'control/config/transports') return revisioned('transports', {
      transports: {resend: {apiKey: {secret: 'unset'}, fromEmail: 'operator@example.test'}},
      subscribers: {'cycle.failure': []}
    }, {secrets: {'transports.resend.apiKey': {defaultEntry: 'resend-api-key', canSetReference: true}}}, 'absent');
    if (url === 'control/start-cycle') return {body: {ok: true, action: 'spawned'}};
  });
  await transports.settle();
  await select(transports, 'transports');
  assert.match(transports.byId['config-status'].textContent, /status\.config_not_created/);
  assert.match(envText(transports, byField(transports, 'apiKey')), /status\.config_secret_unset/);
  const reference = fieldInput(transports, 'apiKey');
  assert.match(reference.getAttribute('aria-label'), /status\.config_field_apikey/);
  change(reference, 'vault:bad/reference');
  fire(transports.byId['config-save'], 'click');
  assert.strictEqual(reference.getAttribute('aria-invalid'), 'true');
  assert.strictEqual(transports.calls.filter(call => call.init.method === 'POST').length, 0);
  change(reference, 'vault:operator-resend');
  const subscriberAdd = controls(transports).find(node => node.className === 'tree-array-add');
  fire(subscriberAdd, 'click');
  change(fieldInput(transports, 'address'), 'subscriber@example.test');
  assert.strictEqual(labeledInput(transports, 'status.config_field_address').value, 'subscriber@example.test');
  fire(transports.byId['config-save-start'], 'click');
  await transports.settle();
  const writes = transports.calls.filter(call => call.init.method === 'POST');
  assert.deepStrictEqual(writes.map(call => call.url), ['control/config/transports', 'control/start-cycle']);
  assert.strictEqual(writes[0].init.headers['If-None-Match'], '*');
  assert.deepStrictEqual(JSON.parse(writes[0].init.body), {
    transports: {resend: {apiKey: 'vault:operator-resend', fromEmail: 'operator@example.test'}},
    subscribers: {'cycle.failure': [{transport: 'email', address: 'subscriber@example.test'}]}
  });

  const users = setup((url, init) => {
    if (url === 'control/config') return list;
    if (url === 'control/config/users' && init.method === 'POST') return {body: {ok: true, revision: 'written'}};
    if (url === 'control/config/users') return revisioned('users', {strict: false, users: {
      'operator.name': {localOSUser: 'operator', vaultKey: 'host-slot', localOSPasswordRef: 'host-os-slot'}
    }}, {hostOnlyPaths: [['users', '*', 'vaultKey'], ['users', '*', 'localOSPasswordRef']]});
  });
  await users.settle();
  await select(users, 'users');
  assert.strictEqual(labeledInput(users, 'status.config_field_localosuser').value, 'operator');
  assert.match(envText(users, byField(users, 'vaultKey')), /host-slot/);
  assert.strictEqual(users.descendants(byField(users, 'vaultKey')).some(node => node.tagName === 'INPUT'), false);
  const addUser = () => fire(controls(users).find(node => node.tagName === 'BUTTON' && node.textContent === 'status.config_add_user'), 'click');
  const newUser = users.box.document.getElementById('config-user-name');
  change(newUser, 'bad/name');
  addUser();
  assert.match(users.box.document.getElementById('config-add-user-error').textContent, /config_user_name_invalid/);
  change(newUser, 'Operator.Name');
  addUser();
  assert.match(users.box.document.getElementById('config-add-user-error').textContent, /config_user_name_in_use/);
  change(newUser, '__proto__');
  addUser();
  fire(users.byId['config-save'], 'click');
  await users.settle();
  const body = JSON.parse(users.calls.find(call => call.init.method === 'POST').init.body);
  assert.strictEqual(body.users['operator.name'].vaultKey, 'host-slot');
  assert.strictEqual(body.users['operator.name'].localOSPasswordRef, 'host-os-slot');
  assert.deepStrictEqual(body.users['__proto__'], {localOSUser: '', corporate: {domain: '', sam: '', upn: ''}, vaultKey: '', localOSPasswordRef: ''});
  assert.deepStrictEqual(users.returned, ['index.html']);

  const extension = setup((url, init) => {
    if (url === 'control/config') return list;
    if (url === 'control/config/extension:active-one' && init.method === 'POST') return {body: {ok: true, revision: 'written'}};
    if (url === 'control/config/extension:active-one') return revisioned('extension:active-one', {active: ['default']},
      {framework: {service: {port: 4884, hosts: ['host-one']}}});
  });
  await extension.settle();
  await select(extension, 'extension:active-one');
  assert.match(envText(extension, byField(extension, 'port')), /4884/);
  const frameworkNodes = extension.descendants(byField(extension, 'port'));
  assert.strictEqual(frameworkNodes.some(node => node.tagName === 'INPUT'), false);
  fire(extension.byId['config-save'], 'click');
  await extension.settle();
  assert.deepStrictEqual(JSON.parse(extension.calls.find(call => call.init.method === 'POST').init.body), {active: ['default']});

  function envText(env, node) {
    return env.descendants(node).map(child => child.textContent).join(' ');
  }

  console.log('PASS: document selection, revisions, conflict default, secret references, host-only leaves, and add-user');
}
async function checkGenerated(){let checked=0;
 for(const domain of ['cache','parser']){
  const service=domain==='cache'?'caching-proxy-service':'caching-proxy-parser-service';const source=fs.readFileSync(path.join(ROOT,'framework/runner/extension',service,domain==='cache'?'ui.go':'parse.go'),'utf8');const html=/const indexHTML = `([\s\S]*?)`/.exec(source)[1];
  const registry=fs.readFileSync(path.join(ROOT,'framework/runner/extension',service,'internal/catalog/registry.go'),'utf8');const kernel=JSON.parse(/^const BrowserKernel = (".*")$/m.exec(registry)[1]);const scripts=Array.from(html.matchAll(/<script>([\s\S]*?)<\/script>/g)).map(m=>m[1]);
  for(const locale of deliveredLocales)for(const state of ['data','empty','error']){
   const env=runtime(html,locale,()=>({body:{}}));vm.runInContext(kernel,env.box);if(locale!=='en-US'){loadCatalog(env.box,'status',locale);loadCatalog(env.box,domain,locale);}env.box.YurunaI18n.init(env.box.document);
   const adapter=fs.readFileSync(path.join(ROOT,'framework/runner/extension',service,'requestadapter.go'),'utf8');vm.runInContext(/const requestAdapterScript = `([\s\S]*?)`/.exec(adapter)[1],env.box);
   env.box.yurunaRequest=()=>state==='error'?Promise.reject(new Error('Fixture refused')):Promise.resolve(domain==='parser'?(state==='empty'?[]:[{ts:1724284800,client_ip:'茶',method:'GET',status:'TCP_HIT/200',bytes:1024,url:'https://example.test/😀',hierarchy:'DIRECT',mime:'text/plain'}]):{ok:true,mode:'local',squid:{reachable:true},switches:{offline:false,noUpstream:false},registry:{reachable:true,repositories:3},pool:{}});
   scripts.forEach(js=>vm.runInContext(js,env.box));env.boot();await env.settle(15);
   assert.deepStrictEqual(env.failures,[],domain+'/'+locale+'/'+state+' catalog fallback');
   const marker=env.box.YurunaFirstUsable; const wanted=state==='error'?'error':(domain==='parser'&&state==='empty'?'empty':'data');
   assert.ok(marker && marker.page===domain+'/index' && marker.state===wanted,domain+'/'+locale+'/'+state+' wrong actual readiness marker: '+JSON.stringify(marker));
   const error=env.byId.error||env.byId.err;
   if(state==='error')assert.ok(error && error.textContent.length > 0,domain+' error state was not rendered');
   else assert.ok(env.box.YurunaRenderMeasurements && env.box.YurunaRenderMeasurements.samples.length,domain+' data render not measured');
   checked++;
  }
 }
 console.log('PASS: '+checked+' generated page/locale/state renders');
}
module.exports = {runtime, statusResponse, statusDoc};
if (require.main === module) {
  const which = process.argv[2] || 'all';
  Promise.resolve()
    .then(() => which === 'all' || which === 'status' ? checkStatus() : null)
    .then(() => which === 'all' || which === 'config' ? checkConfigEditing() : null)
    .then(() => which === 'all' || which === 'generated' ? checkGenerated() : null)
    .catch(error => { console.error(error.stack || error); process.exit(1); });
}
