import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { generatePolicy } from './generate-sync-policy.mjs';

test('All 72 desktop sync policy states agree with the canonical planner', () => {
  for (const [path, expected] of Object.entries(generatePolicy())) {
    const actual = readFileSync(new URL('../'+path, import.meta.url), 'utf8').replaceAll('\r\n','\n');
    assert.equal(actual, expected, 'Run node scripts/generate-sync-policy.mjs');
  }
});

const read = (rel) => readFileSync(new URL('../' + rel, import.meta.url), 'utf8');

const appHtml = read('engine-go/internal/api/app_ui.html');
const cinemaHtml = read('engine-go/internal/api/cinema_ui.html');
const photosHtml = read('engine-go/internal/api/photos_ui.html');
const musicHtml = read('engine-go/internal/api/music_ui.html');
const booksHtml = read('engine-go/internal/api/books_ui.html');

const winShell = read('windows/src/OpenListDrive.App/Views/UnifiedShellPage.xaml.cs');
const macShell = read('Sources/OpenListDriveApp/Views/MainWindowView.swift');
const iosShell = read('mobile/ios/UnifiedShellView.swift');
const androidShell = read('mobile/android/src/main/java/io/openlistdrive/mobile/UnifiedShellScreen.kt');

test('Unified app_ui.html and all 4 embedded hubs parse cleanly with zero JS syntax errors', () => {
  for (const [name, html] of [
    ['app_ui.html', appHtml],
    ['cinema_ui.html', cinemaHtml],
    ['photos_ui.html', photosHtml],
    ['music_ui.html', musicHtml],
    ['books_ui.html', booksHtml],
  ]) {
    const scripts = [...html.matchAll(/<script(?:\s+[^>]*)?>([\s\S]*?)<\/script>/g)];
    assert.ok(scripts.length > 0, `${name} should contain inline script`);
    for (let i = 0; i < scripts.length; i++) {
      const check = spawnSync(process.execPath, ['--check'], { input: scripts[i][1] });
      assert.equal(check.status, 0, `${name} script #${i} syntax error:\n${check.stderr.toString()}`);
    }
  }
});

test('All 4 existing media hubs forward emitHost/postBridge messages through window.parent.__glassHubBridge when embedded', () => {
  for (const [name, html, hubId] of [
    ['cinema_ui.html', cinemaHtml, 'cinema'],
    ['photos_ui.html', photosHtml, 'photos'],
    ['music_ui.html', musicHtml, 'music'],
    ['books_ui.html', booksHtml, 'books'],
  ]) {
    assert.ok(
      html.includes(`window.parent.__glassHubBridge('${hubId}'`),
      `${name} must relay embedded hub messages via window.parent.__glassHubBridge('${hubId}', ...)`
    );
  }
  assert.ok(appHtml.includes('window.__glassHubBridge = function'), 'app_ui.html must expose window.__glassHubBridge');
});

test('Unified app_ui.html obeys ui-ux-pro-max design discipline (zero external CDNs, zero emojis in chrome, reduced motion & transparency)', () => {
  assert.ok(!/https?:\/\/(cdn\.|fonts\.googleapis|unpkg\.com|cdnjs\.)/i.test(appHtml), 'app_ui.html must be 100% offline-ready with zero external CDN links');
  assert.ok(appHtml.includes('prefers-reduced-motion: reduce'), 'app_ui.html must respect prefers-reduced-motion');
  assert.ok(appHtml.includes('prefers-reduced-transparency: reduce'), 'app_ui.html must respect prefers-reduced-transparency');
  assert.ok(appHtml.includes('focus-visible'), 'app_ui.html must preserve visible keyboard focus rings');
  // Ensure no emoji characters are used as structural navigation icons in topbar/sidebar/mobile dock
  const chromeSegment = appHtml.slice(appHtml.indexOf('<header class="topbar">'), appHtml.indexOf('<!-- Drag & Drop'));
  assert.ok(!/[\u{1F300}-\u{1FAFF}]/u.test(chromeSegment), 'Navigation chrome must use crisp vector SVGs, never emojis');
});

test('All 4 native thin shells connect to /v1/app-ui with derived glass-app SHA-256 key and correct JS bridge channel', () => {
  assert.ok(winShell.includes('/v1/app-ui#key=') && winShell.includes('"glass-app:"'), 'Windows shell must load /v1/app-ui with glass-app key');
  assert.ok(macShell.includes('/v1/app-ui#key=') && macShell.includes('"glass-app:"') && macShell.includes('"appBridge"'), 'macOS shell must load /v1/app-ui with appBridge');
  assert.ok(iosShell.includes('/v1/app-ui#key=') && iosShell.includes('"glass-app:"') && iosShell.includes('"appBridge"'), 'iOS shell must load /v1/app-ui with appBridge');
  assert.ok(androidShell.includes('/v1/app-ui#key=') && androidShell.includes('"glass-app:"') && androidShell.includes('"AndroidAppBridge"'), 'Android shell must load /v1/app-ui with AndroidAppBridge');
});

function protocol(PLATFORM) {
  const code = appHtml.split('// BEGIN native protocol')[1].split('// END native protocol')[0];
  return runInNewContext(code + '\n({nativeEnvelope,common,commonActions,messagesByPlatform,actionsByPlatform})',
    { PLATFORM, SITE_ID: 'site1', URL });
}

test('Every advertised v1 capability has a matching native branch', () => {
  for (const [os, src] of Object.entries({windows: winShell, macos: macShell, ios: iosShell, android: androidShell})) {
    const p = protocol(os);
    assert.ok(src.includes('"bridge_version"'), os);
    for (const name of [...p.common, ...p.messagesByPlatform[os], ...p.commonActions, ...p.actionsByPlatform[os]]) {
      assert.ok(src.includes('"'+name+'"'), os+' missing '+name);
    }
    const send = p.nativeEnvelope;
    const desktop = os === 'macos' || os === 'windows';
    assert.equal(!!send({type:'cancel_transfer',id:'t'}, 'app'), desktop);
    assert.equal(!!send({type:'clear_completed_transfers'}, 'app'), desktop);
    assert.equal(!!send({type:'host_action',action:'mount_disk'}, 'app'), desktop);
    assert.equal(!!send({type:'host_action',action:'open_cfapi'}, 'app'), os === 'windows');
    const first = send({type:'play', remote_path:'/video', hub:'app'}, 'cinema');
    assert.equal(first.hub, 'cinema');
    assert.equal(first.site_id, 'site1');
    assert.equal(first.bridge_version, 1);
    assert.notEqual(first.request_id, send({type:'seek',position_sec:0}, 'music').request_id);
    assert.ok(send({type:'play_queue',start_path:'/t',tracks:[{remote_path:'/t'}]}, 'music'));
    assert.ok(send({type:'open_stream_url',url:'http://127.0.0.1:3000/file'}, 'app'));
    for (const invalid of [
      null, {}, {type:'unknown'}, {type:'play'}, {type:'play',remote_path:'   '},
      {type:'play_queue',start_path:'/t',tracks:[{remote_path:'/u'}]},
      {type:'toggle_play',bridge_version:2}, {type:'next',site_id:'other'},
      {type:'open_external_url',url:'file:///tmp/example'}, {type:'host_action',action:'unknown'},
      {type:'seek',position_sec:-1}, {type:'set_volume',volume:NaN}, {type:'set_volume',volume:2}
    ]) assert.equal(send(invalid, 'app'), null);
    assert.equal(send({type:'host_action',action:'restart_service'}, 'music'), null);
  }
});

test('Core cross-platform bridge actions are handled consistently across Windows, macOS, iOS, and Android', () => {
  const requiredAllPlatforms = [
    'open_video',
    'download',
    'download_file',
    'play',
    'open_stream_url',
    'play_audio',
    'play_queue',
    'toggle_play',
    'next',
    'prev',
    'seek',
    'set_volume',
    'toggle_shuffle',
    'cycle_repeat',
    'open_book',
    'open_cloud_book',
    'select_site',
    'add_site',
    'copy_text',
    'open_external_url',
    'host_action',
    'export_diagnostics',
    'restart_service',
    'open_native_settings',
  ];

  const platforms = [
    ['Windows', winShell],
    ['macOS', macShell],
    ['iOS', iosShell],
    ['Android', androidShell],
  ];

  for (const [platformName, src] of platforms) {
    for (const action of requiredAllPlatforms) {
      assert.ok(
        src.includes(`"${action}"`),
        `${platformName} thin shell is missing bridge handler for "${action}"`
      );
    }
  }
});

test('Desktop OS-specific mount capabilities are bridged cleanly on Windows & macOS', () => {
  for (const act of ['open_mount', 'mount_disk', 'unmount_disk', 'manage_sync', 'rebuild_index', 'open_cfapi']) {
    assert.ok(winShell.includes(`"${act}"`), `Windows thin shell missing OS capability "${act}"`);
  }
  for (const act of ['open_mount', 'mount_disk', 'unmount_disk', 'manage_sync', 'rebuild_index']) {
    assert.ok(macShell.includes(`"${act}"`), `macOS thin shell missing OS capability "${act}"`);
  }
});

test('All 4 native shells forward real-time music playback state via __glassAppMusicState', () => {
  assert.ok(appHtml.includes('window.__glassAppMusicState'), 'app_ui.html must expose __glassAppMusicState');
  for (const [name, src] of [['Windows', winShell], ['macOS', macShell], ['iOS', iosShell], ['Android', androidShell]]) {
    assert.ok(src.includes('__glassAppMusicState'), `${name} shell must push playback updates to __glassAppMusicState`);
  }
});

test('Windows exports diagnostics without navigating to native settings', () => {
  assert.match(winShell,/case "export_diagnostics":\s*_ = ExportDiagnosticsAsync\(\);\s*break;/);
  assert.match(winShell,/await _coordinator\.ExportDiagnosticBundleToDesktopAsync\(\)/);
});

test('Windows keeps one active playback surface and reserves native player height', () => {
  const source = read('windows/src/OpenListDrive.App/MainWindow.xaml.cs');
  const layout = read('windows/src/OpenListDrive.App/MainWindow.xaml');
  assert.ok(source.includes('_immersiveReaderActive || _musicHubVisible'));
  assert.ok(layout.includes('x:Name="AudioMiniPlayerBar" Grid.Row="1"'));
  for(const action of ['music_hub_shown','music_hub_hidden']){
    assert.ok(protocol('windows').nativeEnvelope({type:'host_action',action},'app'));
    assert.equal(protocol('ios').nativeEnvelope({type:'host_action',action},'app'),null);
  }
});

test('Cinema bulk rename precedes scraping, partial failures stop and background paths never rename', async () => {
  const start = cinemaHtml.indexOf('async function runRichScrape(');
  const end = cinemaHtml.indexOf('\n  }', start);
  assert.ok(start > 0 && end > start);
  const calls = [], messages = [];
  let failed = 0;
  const state = { scraping: false };
  const run = runInNewContext('(' + cinemaHtml.slice(start, end + 4) + ')', {
    state, SITE_ID: 'fixture', renderTopbar() {}, toast() {}, loadHome() {},
    emitHost: event => messages.push(event.type),
    api: async (path, opts) => {
      calls.push([path, opts.body.auto_rename]);
      return path.endsWith('sync-scope') ? { rename_failed: failed, affected_dirs: ['/Movies'] } : {};
    }
  });
  const scrape = ['/v1/cinema/scrape-rich', undefined];
  const sync = ['/v1/cinema/sync-scope', true];
  await run('', false, true);
  assert.deepEqual(calls.splice(0), [sync, scrape]);
  assert.deepEqual(messages, ['cloud_files_updated']);
  failed = 1;
  await run('', false, true);
  assert.deepEqual(calls.splice(0), [sync]);
  assert.equal(state.scraping, false);
  await run('', false);
  await run('one', true, true);
  assert.deepEqual(calls, [scrape, scrape]);
});

test('File filtering respects hidden metadata and keeps each pane independent', () => {
  const source = appHtml.slice(appHtml.indexOf('const kindLabels ='), appHtml.indexOf('async function inspectItem('));
  const project = runInNewContext(source + '\nfileProjection', {
    state:{hideSidecar:true}, IMAGE_EXTS:new Set(['jpg']), VIDEO_EXTS:new Set(['mp4']),
    AUDIO_EXTS:new Set(), BOOK_EXTS:new Set(['pdf']), TEXT_EXTS:new Set()
  });
  const files=[{name:'10.jpg',size:4},{name:'a.pdf',size:9},{name:'2.JPG',size:2},
    {name:'folder',is_dir:true},{name:'poster.jpg',is_sidecar:true}];
  const left = project({files,fileKind:'image',fileSort:'name'});
  assert.deepEqual(left.items.map(f=>f.name),['2.JPG','10.jpg']);
  assert.equal(left.counts.all,4);
  assert.equal(left.counts.image,2);
  const right = project({files,fileKind:'all',fileSort:'largest'});
  assert.deepEqual(right.items.map(f=>f.name),['folder','a.pdf','10.jpg','2.JPG']);
  assert.equal(files[0].name,'10.jpg');
});
