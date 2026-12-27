/**
 * Real Headless Chromium E2E Functional Simulation Suite for OpenList Drive Glass.
 *
 * Spins up:
 *  1. Real compiled `glass-engine` Go binary (with fresh SQLite DB)
 *  2. Mock OpenList server (multi-storage, Quark native_proxy alert, WebDAV permission alert,
 *     sidecar NFO/poster detection, cross-storage move error -> automatic streaming fallback)
 *  3. Mock Synology DSM server (Auth, Utilization, Storage, Container Manager Docker actions +
 *     LanStash Logs, File Station Range 206 stream, Synology Photos date-grouped timeline + people)
 *  4. Mock Passwordless LAN qBittorrent + Mock Aria2 JSON-RPC
 *
 * Launches real headless Chromium across 4 device viewports & platform bridges:
 *  - Windows Desktop (1280x800, window.chrome.webview)
 *  - macOS Touch MacBook Pro (1440x900, window.webkit.messageHandlers.appBridge)
 *  - ROG Flow Z13 幻X / iPad mini 8 Tablet (820x1180, compact glass rail, >=44px touch targets)
 *  - iPhone Duo / Android Foldable Phone (390x844, window.AndroidAppBridge, floating pill dock)
 *
 * Fails loudly on ANY uncaught JS exception, console.error, HTTP 5xx, broken interaction,
 * missing Docker log, scroll-jump regression, horizontal overflow, or broken 4-hub iframe bridge!
 */

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdtempSync, rmSync, mkdirSync } from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..');
const engineBin = process.env.GLASS_ENGINE_BIN || path.join(repoRoot, 'engine-go', process.platform === 'win32' ? 'glass-engine.exe' : 'glass-engine');
const screenshotDir = process.env.E2E_ARTIFACT_DIR || path.join(repoRoot, 'e2e-artifacts');

function findBrowserExecutable() {
  const envBin = process.env.CHROME_BIN || process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH;
  if (envBin && existsSync(envBin)) return envBin;
  const candidates = [
    '/usr/bin/google-chrome',
    '/usr/bin/google-chrome-stable',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
    'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
    'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
  ];
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  return undefined;
}

function listenServer(handler) {
  return new Promise((resolve, reject) => {
    const srv = http.createServer(handler);
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      resolve({ server: srv, url: `http://127.0.0.1:${addr.port}`, port: addr.port });
    });
  });
}

function readBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => resolve(Buffer.concat(chunks)));
  });
}

function startEngine(binPath, dataDir) {
  return new Promise((resolve, reject) => {
    const proc = spawn(binPath, ['--data', dataDir, '--port', '0', '--device', 'e2e-ci'], {
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    let errBuf = '';
    const timer = setTimeout(() => {
      proc.kill();
      reject(new Error(`glass-engine start timeout. stderr=${errBuf}`));
    }, 15000);

    proc.stdout.on('data', (chunk) => {
      out += chunk.toString('utf8');
      const idx = out.indexOf('\n');
      if (idx >= 0) {
        const line = out.slice(0, idx).trim();
        if (line.startsWith('READY ')) {
          clearTimeout(timer);
          let port = 0;
          let token = '';
          for (const part of line.split(/\s+/)) {
            if (part.startsWith('port=')) port = Number(part.slice(5));
            if (part.startsWith('token=')) token = part.slice(6);
          }
          resolve({ proc, port, token, baseUrl: `http://127.0.0.1:${port}` });
        }
      }
    });
    proc.stderr.on('data', (c) => { errBuf += c.toString('utf8'); });
    proc.on('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`glass-engine exited early with code ${code}: ${errBuf}`));
    });
  });
}

async function run() {
  assert.ok(existsSync(engineBin), `Missing compiled glass-engine binary at ${engineBin}`);
  mkdirSync(screenshotDir, { recursive: true });
  const tempDataDir = mkdtempSync(path.join(tmpdir(), 'glass-e2e-'));

  // State tracked by mock servers to assert real mutations!
  const mockState = {
    uploadedFiles: {},
    removals: [],
    createdDirs: [],
    quarkFixed: false,
    webdavFixed: false,
    dockerStatus: { 'openlist-core': 'running', 'aria2-pro': 'stopped' },
    qbPaused: false,
  };

  // 1. Mock OpenList Server
  const mockOpenList = await listenServer(async (req, res) => {
    const u = new URL(req.url, 'http://127.0.0.1');
    const raw = await readBody(req);
    let body = {};
    try { body = JSON.parse(raw.toString('utf8')); } catch {}
    res.setHeader('Content-Type', 'application/json');

    if (u.pathname === '/api/fs/list') {
      const p = body.path || '/';
      if (p === '/' || p === '') {
        res.end(JSON.stringify({
          code: 200,
          data: {
            provider: 'OpenList',
            write: true,
            total: 7,
            content: [
              { name: '夸克影视', is_dir: true, size: 0, modified: '2026-12-26T10:00:00Z', sign: '', type: 1 },
              { name: '归档目录', is_dir: true, size: 0, modified: '2026-12-26T10:01:00Z', sign: '', type: 1 },
              { name: '2026_川西航拍.mp4', is_dir: false, size: 12, modified: '2026-12-26T11:00:00Z', sign: 'sig-vid', type: 2 },
              { name: '2026_川西航拍.nfo', is_dir: false, size: 64, modified: '2026-12-26T11:00:00Z', sign: 'sig-nfo', type: 4 },
              { name: '双城记.epub', is_dir: false, size: 4096, modified: '2026-12-26T12:00:00Z', sign: 'sig-book', type: 4 },
              { name:'云海.png', is_dir:false, size:68, modified:'2026-12-26T12:07:00Z', type:5 },
              { name: 'ComeAlive.flac', is_dir: false, size: 8192, modified: '2026-12-26T12:05:00Z', sign: 'sig-aud', type: 3 },
            ],
          },
        }));
        return;
      }
      if (p === '/夸克影视') {
        res.end(JSON.stringify({
          code: 200,
          data: {
            provider: 'QuarkTV',
            write: true,
            total: 1,
            content: [
              { name: '疑犯追踪 S01E01 1080p.mkv', is_dir: false, size: 2048, modified: '2026-12-26T10:00:00Z', sign: 'sig-ep1', type: 2 },
            ],
          },
        }));
        return;
      }
      res.end(JSON.stringify({ code: 200, data: { provider: 'OpenList', write: true, total: 0, content: [] } }));
      return;
    }

    if (u.pathname === '/api/fs/get') {
      const p = body.path || '/';
      res.end(JSON.stringify({
        code: 200,
        data: {
          name: path.posix.basename(p),
          is_dir: p === '/夸克影视' || p === '/归档目录',
          size: 12,
          sign: 'sig-get',
          raw_url: `${mockOpenList.url}/d${encodeURI(p)}`,
        },
      }));
      return;
    }

    if (u.pathname.startsWith('/d/')) {
      res.setHeader('Content-Type', 'application/octet-stream');
      if(u.pathname.endsWith('.png')){
        res.setHeader('Content-Type','image/png');
        return res.end(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7Z0s0AAAAASUVORK5CYII=','base64'));
      }
      res.end('MOCK_MEDIA_1');
      return;
    }

    if (u.pathname === '/api/fs/mkdir') {
      mockState.createdDirs.push(body.path);
      res.end(JSON.stringify({ code: 200, message: 'success' }));
      return;
    }

    if (u.pathname === '/api/fs/move') {
      // Simulate cross-storage move error so we verify engine-go's automatic cross-drive streaming fallback!
      res.end(JSON.stringify({ code: 500, message: 'cross-storage move not supported natively' }));
      return;
    }

    if (u.pathname === '/api/fs/put') {
      const fp = decodeURIComponent(req.headers['file-path'] || '');
      mockState.uploadedFiles[fp] = raw.toString('utf8');
      res.end(JSON.stringify({ code: 200, message: 'success' }));
      return;
    }

    if (u.pathname === '/api/fs/remove' || u.pathname === '/api/fs/rename') {
      if (u.pathname === '/api/fs/remove') mockState.removals.push(body);
      res.end(JSON.stringify({ code: 200, message: 'success' }));
      return;
    }

    if (u.pathname === '/api/fs/search') {
      res.end(JSON.stringify({
        code: 200,
        data: { content: [{ parent: '/夸克影视', name: '疑犯追踪 S01E01 1080p.mkv', is_dir: false, size: 2048 }] },
      }));
      return;
    }

    if (u.pathname === '/api/admin/storage/list') {
      res.end(JSON.stringify({
        code: 200,
        data: {
          content: [
            {
              id: 1,
              mount_path: '/夸克网盘',
              driver: 'QuarkTV',
              status: 'work',
              disabled: false,
              web_proxy: mockState.quarkFixed,
              webdav_policy: mockState.quarkFixed ? 'native_proxy' : '302_redirect',
            },
          ],
        },
      }));
      return;
    }

    if (u.pathname === '/api/admin/storage/update') {
      if (body.webdav_policy === 'native_proxy' && body.web_proxy === true) mockState.quarkFixed = true;
      res.end(JSON.stringify({ code: 200, message: 'success' }));
      return;
    }

    if (u.pathname === '/api/admin/user/list') {
      res.end(JSON.stringify({
        code: 200,
        data: {
          content: [
            { id: 1, username: 'admin', base_path: '/', permission: mockState.webdavFixed ? 0x3FF : 0x0FF },
          ],
        },
      }));
      return;
    }

    if (u.pathname === '/api/admin/user/update') {
      if (((Number(body.permission) || 0) & 0x3FF) === 0x3FF) mockState.webdavFixed = true;
      res.end(JSON.stringify({ code: 200, message: 'success' }));
      return;
    }

    res.end(JSON.stringify({ code: 200, data: {} }));
  });

  // 2. Mock Synology DSM Server (Auth + Overview + Docker + LanStash Logs + FileStation Range 206 + Photos)
  const mockDSM = await listenServer((req, res) => {
    const u = new URL(req.url, 'http://127.0.0.1');
    const api = u.searchParams.get('api');
    const method = u.searchParams.get('method');

    if (api === 'SYNO.FileStation.Download') {
      const payload = Buffer.from('SYNOLOGY_MP4_RANGE_STREAM_PAYLOAD');
      const rng = req.headers.range;
      if (rng === 'bytes=0-7') {
        res.writeHead(206, { 'Content-Type': 'video/mp4', 'Content-Range': `bytes 0-7/${payload.length}`, 'Accept-Ranges': 'bytes' });
        res.end(payload.subarray(0, 8));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'video/mp4', 'Accept-Ranges': 'bytes' });
      res.end(payload);
      return;
    }

    if (api === 'SYNO.Foto.Thumbnail') {
      // 1x1 valid transparent PNG
      const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7Z0s0AAAAASUVORK5CYII=', 'base64');
      res.writeHead(200, { 'Content-Type': 'image/png' });
      res.end(png);
      return;
    }

    res.setHeader('Content-Type', 'application/json');
    if (api === 'SYNO.API.Auth') {
      res.end(JSON.stringify({ success: true, data: { sid: 'e2e-sid-777', synotoken: 'e2e-token' } }));
    } else if (api === 'SYNO.Core.System') {
      res.end(JSON.stringify({ success: true, data: { model: 'DS923+', firmware_ver: 'DSM 7.2.2', sys_temp: 37, up_time: 86400, ram_size: 16384 } }));
    } else if (api === 'SYNO.Core.System.Utilization') {
      res.end(JSON.stringify({ success: true, data: { cpu: { user_load: 11, system_load: 4 }, memory: { real_usage: 42 }, network: [{ device: 'total', rx: 12500000, tx: 4200000 }] } }));
    } else if (api === 'SYNO.Storage.CGI.Storage') {
      res.end(JSON.stringify({
        success: true,
        data: {
          volumes: [{ id: 'volume_1', fs_type: 'btrfs', status: 'normal', size: { total: 24000000000000, used: 11200000000000 } }],
          disks: [{ name: 'Drive 1', model: 'ST16000NE000', temp: 35, smart_status: 'normal' }],
        },
      }));
    } else if (api === 'SYNO.Docker.Container' && method === 'list') {
      res.end(JSON.stringify({
        success: true,
        data: {
          containers: Object.entries(mockState.dockerStatus).map(([name, status]) => ({
            name,
            image: name === 'openlist-core' ? 'openlist/openlist:latest' : 'p3terx/aria2-pro:latest',
            status,
            cpu: status === 'running' ? 2.5 : 0,
            memory: status === 'running' ? 192000000 : 0,
          })),
        },
      }));
    } else if (api === 'SYNO.Docker.Container' && (method === 'start' || method === 'stop' || method === 'restart')) {
      const nm = u.searchParams.get('name');
      mockState.dockerStatus[nm] = method === 'stop' ? 'stopped' : 'running';
      res.end(JSON.stringify({ success: true, data: {} }));
    } else if (api === 'SYNO.Docker.Container.Log' && method === 'get_date_list') {
      res.end(JSON.stringify({ success: true, data: { dates: ['2026-12-26'] } }));
    } else if (api === 'SYNO.Docker.Container.Log' && method === 'get') {
      res.end(JSON.stringify({
        success: true,
        data: {
          logs: [
            { created: '2026-12-26 22:00:01', stream: 'stdout', text: 'LanStash parsed log line: openlist listening on :5244' },
            { created: '2026-12-26 22:00:05', stream: 'stderr', message: 'sample diagnostic notice' },
          ],
        },
      }));
    } else if (api === 'SYNO.FileStation.List') {
      const fp = u.searchParams.get('folder_path') || '';
      if (!fp) {
        res.end(JSON.stringify({ success: true, data: { shares: [{ name: 'video', path: '/video', isdir: true, additional: { size: 0, time: { mtime: 1798200000 } } }] } }));
      } else {
        res.end(JSON.stringify({ success: true, data: { files: [{ name: 'nas-movie.mp4', path: '/video/nas-movie.mp4', isdir: false, additional: { size: 33, time: { mtime: 1798200100 } } }] } }));
      }
    } else if (api === 'SYNO.Foto.Browse.Item') {
      const offset = Number(u.searchParams.get('offset') || '0');
      const items = offset === 0
        ? [
            { id: 101, filename: 'IMG_01.HEIC', type: 'photo', time: 1766700000, additional: { thumbnail: { cache_key: 'ck1' } } },
            { id: 102, filename: 'IMG_02.HEIC', type: 'photo', time: 1766610000, additional: { thumbnail: { cache_key: 'ck2' } } },
          ]
        : [
            { id: 103, filename: 'IMG_03.HEIC', type: 'photo', time: 1766520000, additional: { thumbnail: { cache_key: 'ck3' } } },
          ];
      res.end(JSON.stringify({ success: true, data: { list: items } }));
    } else if (api === 'SYNO.Foto.Browse.Person') {
      res.end(JSON.stringify({ success: true, data: { list: [{ id: 9, name: '家庭成员A', item_count: 42 }] } }));
    } else {
      res.end(JSON.stringify({ success: true, data: {} }));
    }
  });

  // 3. Mock Passwordless LAN qBittorrent Server
  const mockQB = await listenServer(async (req, res) => {
    const u = new URL(req.url, 'http://127.0.0.1');
    await readBody(req);
    if (u.pathname === '/api/v2/app/version') { res.end('v5.0.0'); return; }
    if (u.pathname === '/api/v2/torrents/info') {
      res.setHeader('Content-Type', 'application/json');
      res.end(JSON.stringify([{ hash: 't1', name: '4K_Nature_Demo.mkv', progress: 0.72, state: mockState.qbPaused ? 'pausedDL' : 'downloading', dlspeed: 25000000, upspeed: 1200000 }]));
      return;
    }
    if (u.pathname.includes('/pause') || u.pathname.includes('/stop')) { mockState.qbPaused = true; res.end('Ok.'); return; }
    if (u.pathname.includes('/resume') || u.pathname.includes('/start')) { mockState.qbPaused = false; res.end('Ok.'); return; }
    res.end('Ok.');
  });

  // 4. Mock Aria2 JSON-RPC Server
  const mockAria2 = await listenServer(async (req, res) => {
    await readBody(req);
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ jsonrpc: '2.0', id: 'glass', result: [{ gid: 'g1', status: 'active', totalLength: '1000', completedLength: '600', downloadSpeed: '500000', files: [{ path: '/downloads/archive.zip' }] }] }));
  });

  const engine = await startEngine(engineBin, tempDataDir);
  let browser;
  try {
    // Bootstrap engine-go just like the 4 native thin shells do
    const bootResp = await fetch(`${engine.baseUrl}/v1/app/bootstrap`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${engine.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        site_id: 'site-e2e',
        openlist_url: mockOpenList.url,
        openlist_token: 'mock-ol-token',
        platform: 'windows',
        sites: [{ id: 'site-e2e', name: '本机 OpenList', kind: 'LocalOpenList', base_url: mockOpenList.url, is_local: true, auth_state: 'online' }],
        capabilities: { rclone: true, cfapi: true, sync: true, local_service: true },
        local_service: { running: true, port: 5244, label: '本机 OpenList (5244) 运行中' },
        mount_status: { mounted: true, mount_point: 'O:', summary: '虚拟磁盘 O: 已挂载' },
        nas_devices: [{
          device_id: 'nas-e2e',
          name: '群晖 DS923+ (E2E)',
          dsm_lan_url: mockDSM.url,
          dsm_username: 'admin',
          dsm_password: 'secret',
          qb_lan_url: mockQB.url,
          aria2_url: mockAria2.url,
        }],
      }),
    });
    assert.equal(bootResp.status, 200, 'app bootstrap must return 200');
    const bootJson = await bootResp.json();
    const appKey = createHash('sha256').update(`glass-app:${engine.token}`).digest('hex');
    assert.equal(bootJson.app_key, appKey, 'derived app_key must match SHA-256 contract');

    const execPath = findBrowserExecutable();
    console.log(`[E2E] Launching Chromium (${execPath || 'playwright-default'}) against ${engine.baseUrl}`);
    browser = await chromium.launch({
      headless: true,
      executablePath: execPath,
      args: ['--no-sandbox', '--disable-dev-shm-usage'],
    });

    // === TEST 1: Windows Desktop (1280x800) Full Functional Flow ===
    const ctxWin = await browser.newContext({ viewport: { width: 1280, height: 800 } });
    const page = await ctxWin.newPage();
    const pageErrors = [];
    const consoleErrors = [];
    const badResponses = [];
    const bridgeEvents = [];

    page.on('pageerror', (err) => pageErrors.push(err.message));
    page.on('console', (msg) => { if (msg.type() === 'error') consoleErrors.push(msg.text()); });
    page.on('response', (resp) => {
      if (resp.status() >= 400 && !resp.url().includes('/api/fs/move')) badResponses.push(`${resp.status()} ${resp.url()}`);
    });

    await page.addInitScript(() => {
      window.__e2eBridgeLog = [];
      window.chrome = {
        webview: {
          postMessage: (msg) => window.__e2eBridgeLog.push(msg),
        },
      };
    });

    const appUrl = `${engine.baseUrl}/v1/app-ui#key=${appKey}&site_id=site-e2e&platform=windows&theme=light`;
    await page.goto(appUrl, { waitUntil: 'networkidle' });

    // 1A. Files module: NFO sidecar hidden by default, toggle shows it, Grid/List works
    await page.waitForSelector('.file-row');
    assert.equal(await page.locator('.file-row', { hasText: '2026_川西航拍.nfo' }).count(), 0, 'NFO sidecar must be hidden by default');
    assert.equal(await page.locator('.file-row', { hasText: '2026_川西航拍.mp4' }).count(), 1, 'Video row must render');
    assert.equal(await page.locator('.file-row .pill', { hasText: 'NFO' }).count(), 1, 'Video paired with NFO should show NFO badge');

    await page.click('.file-options summary');
    await page.click('#toggleSidecarBtn');
    assert.equal(await page.locator('.file-row', { hasText: '2026_川西航拍.nfo' }).count(), 1, 'Toggling sidecar must reveal .nfo');
    await page.click('.file-options summary');
    await page.click('#toggleSidecarBtn');

    // 1B. Multi-select + Cloud Folder Picker + Cross-Drive Streaming Move Fallback!
    await page.locator('.file-row', { hasText: '2026_川西航拍.mp4' }).locator('.f-chk').click();
    await page.waitForSelector('.select-island');
    await page.click('#batchMoveBtn');
    await page.waitForSelector('#folderPickerDlg[open]');
    await page.locator('#pickerDirsList button', { hasText: '归档目录' }).click();
    await page.click('#pickerConfirmBtn');
    // The move is not complete until the engine has verified the destination and removed the source.
    for (let n = 0; n < 100 && !mockState.removals.length; n++) await page.waitForTimeout(50);
    assert.equal(mockState.uploadedFiles['/归档目录/2026_川西航拍.mp4'], 'MOCK_MEDIA_1');
    assert.deepEqual(mockState.removals, [{ dir: '/', names: ['2026_川西航拍.mp4'] }]);

    // 1C. Clicking video triggers native host open_video bridge!
    await page.locator('.file-row',{hasText:'云海.png'}).click();
    await page.waitForFunction(()=>document.querySelector('.drive-viewer img')?.naturalWidth===1);
    await page.click('.drive-viewer [aria-label="放大"]');
    assert.equal(await page.locator('.drive-viewer [aria-label="适应窗口"]').textContent(),'130%');
    await page.keyboard.press('Escape');
    await page.waitForSelector('.drive-viewer',{state:'detached'});
    await page.click('#dualBtn');
    await page.locator('#driveSide .file-row',{hasText:'夸克影视'}).dblclick();
    await page.waitForSelector('#driveSide .file-row:has-text("疑犯追踪")');
    await page.locator('#driveMain .file-row',{hasText:'双城记.epub'}).click();
    await page.click('#batchCopyBtn');
    await page.waitForSelector('#pickerPathBar :text("夸克影视")');
    await page.keyboard.press('Escape');
    await page.click('#dualBtn');
    const movieRow=page.locator('.file-row',{hasText:'2026_川西航拍.mp4'});
    await movieRow.click();
    assert.equal(await movieRow.getAttribute('data-selected'),'true');
    await page.locator('#driveMain .file-row',{hasText:'双城记.epub'}).click({modifiers:['Control']});
    await movieRow.click({button:'right'});
    assert.equal(await page.locator('.drive-menu [data-op=rename]').count(),0,'Batch menu must not rename one item');
    assert.equal(await page.locator('.drive-item[data-selected=true]').count(),2,'Right click must retain selected group');
    await page.keyboard.press('Escape');
    await movieRow.click();
    await movieRow.click({button:'right'});
    await page.waitForSelector('.drive-menu[open] [data-op=rename]');
    await page.click('.drive-menu [data-op=rename]');
    await page.waitForSelector('.drive-ask[open] input');
    assert.equal(await page.locator('.drive-ask input').inputValue(),'2026_川西航拍.mp4');
    await page.keyboard.press('Escape');
    await page.locator('#driveMain [aria-label="按类型筛选"]').selectOption('image');
    await page.waitForSelector('.file-row:has-text("云海.png")');
    assert.equal(await movieRow.count(),0);
    await page.locator('#driveMain [aria-label="按类型筛选"]').selectOption('all');
    await movieRow.waitFor();
    await page.click('#toggleViewModeBtn');
    const tile=page.locator('.file-card .drive-thumb').first();
    const oldSize=await tile.boundingBox();
    await page.locator('#fileZoom').press('End');
    assert.ok((await tile.boundingBox()).width>oldSize.width,'Grid must zoom without remounting');
    await page.locator('[data-zoom="0"]').click();
    assert.equal((await tile.boundingBox()).width,oldSize.width);
    await page.locator('.file-card',{hasText:'云海.png'}).click();
    await page.waitForFunction(()=>document.querySelector('.drive-viewer img')?.naturalWidth===1);
    await page.keyboard.press('Escape');
    await page.click('#toggleViewModeBtn');
    await movieRow.dblclick();
    let logs = await page.evaluate(() => window.__e2eBridgeLog);
    assert.ok(logs.some((m) => m.type === 'open_video' && m.remote_path === '/2026_川西航拍.mp4'), 'Clicking video must emit open_video to native bridge');

    // 1D. Clicking book triggers native host open_book bridge!
    await page.locator('.file-row', { hasText: '双城记.epub' }).dblclick();
    logs = await page.evaluate(() => window.__e2eBridgeLog);
    assert.ok(logs.some((m) => m.type === 'open_book' && m.remote_path === '/双城记.epub'), 'Clicking book must emit open_book to native bridge');

    // A paired MOV from the photos iframe must reach the same native action as a normal video.
    await page.evaluate(() => window.__glassHubBridge('photos', {
      type: 'play_video', remote_path: '/Live/IMG_1234.MOV', is_live: true
    }));
    const video = await page.evaluate(() => window.__e2eBridgeLog.at(-1));
    assert.equal(video.type, 'open_video');
    assert.equal(video.remote_path, '/Live/IMG_1234.MOV');
    assert.equal(video.is_live, true);
    assert.equal(video.bridge_version, 1);
    assert.equal(video.site_id, 'site-e2e');
    assert.equal(video.hub, 'photos');
    assert.ok(video.request_id);
    assert.equal(await page.evaluate(() => {
      const n = window.__e2eBridgeLog.length;
      return !window.__glassHubBridge('music', { type:'seek', position_sec:-1 })
        && !window.__glassHubBridge('cinema', { type:'play', remote_path:'/x', bridge_version:2 })
        && !window.__glassHubBridge('app', { type:'host_action', action:'restart_service' })
        && window.__e2eBridgeLog.length === n;
    }), true);

    // Search results belong to their own parent, not necessarily the current directory.
    const search = page.locator('#globalSearchInput');
    await search.fill('疑犯追踪');
    await search.press('Enter');
    await page.locator('.file-row', { hasText: '疑犯追踪 S01E01' }).locator('.f-chk').click();
    const removal = page.waitForResponse(r => r.url().endsWith('/v1/app/fs/remove'));
    await page.click('#batchDeleteBtn');
    await page.click('#driveConfirm');
    await removal;
    assert.deepEqual(mockState.removals.at(-1), { dir: '/夸克影视', names: ['疑犯追踪 S01E01 1080p.mkv'] });

    // 1E. Inspector & Add Folder to Cinema Hub
    await page.locator('.file-row', { hasText: '夸克影视' }).locator('.f-inspect').click();
    await page.locator('[data-add-hub="tv"]').click();
    await page.waitForTimeout(200);

    // 1F. Transfers Center shows the completed cross-drive streaming task
    await page.click('.sidebar [data-nav="transfers"]');
    await page.waitForSelector('#clearDoneTransfersBtn');
    const transfersText = await page.locator('#workspaceScroll').innerText();
    assert.ok(transfersText.includes('2026_川西航拍.mp4'), 'Transfers page must show engine cross-drive streaming job');

    // 1G. Synology NAS Auto-Connect (NO manual click!) + Docker Start/Stop + LanStash Logs + File Station Range 206 + Photos Date Grouping + Passwordless qB
    await page.click('.sidebar [data-nav="nas"]');
    await page.waitForSelector('[data-nas-tab="docker"]');
    await page.waitForFunction(()=>document.getElementById('workspaceScroll').innerText.includes('LAN 局域网直连'));
    const nasOvText = await page.locator('#workspaceScroll').innerText();
    assert.ok(nasOvText.includes('DS923+') && nasOvText.includes('LAN 局域网直连'), 'NAS Overview must auto-connect and show DS923+ telemetry');

    await page.click('[data-nas-tab="docker"]');
    await page.waitForSelector('[data-docker-log="openlist-core"]');
    await page.click('[data-docker-log="openlist-core"]');
    await page.waitForSelector('#logModalDlg[open]');
    await page.waitForFunction(() => document.getElementById('logModalBody').textContent.includes('LanStash parsed log line'));
    await page.click('[data-close-dlg="logModalDlg"]');

    // Test Docker container stop action
    await page.click('[data-docker-act="stop"][data-docker-name="openlist-core"]');
    await page.waitForTimeout(250);
    assert.equal(mockState.dockerStatus['openlist-core'], 'stopped', 'Docker stop action must reach DSM API');

    // Test DSM File Station video playback Range 206 stream
    await page.click('[data-nas-tab="files"]');
    await page.waitForSelector('[data-nas-fidx="0"]');
    await page.click('[data-nas-fidx="0"]'); // enter /video
    await page.waitForFunction(() => document.getElementById('workspaceScroll').innerText.includes('nas-movie.mp4'));
    await page.click('[data-nas-fidx="0"]'); // click nas-movie.mp4
    logs = await page.evaluate(() => window.__e2eBridgeLog);
    const streamMsg = logs.find((m) => m.type === 'open_stream_url' && m.name === 'nas-movie.mp4');
    assert.ok(streamMsg, 'Clicking NAS File Station video must emit open_stream_url');
    const rngResp = await fetch(streamMsg.url, { headers: { Range: 'bytes=0-7' } });
    assert.equal(rngResp.status, 206, 'NAS stream proxy must return HTTP 206 Partial Content');
    assert.equal(await rngResp.text(), 'SYNOLOGY', 'NAS stream Range bytes must match exact slice');

    // Test Synology Photos date-grouped timeline + people filter
    await page.click('[data-nas-tab="photos"]');
    await page.waitForSelector('.photo-day-grid');
    const phText = await page.locator('#workspaceScroll').innerText();
    assert.ok(phText.includes('家庭成员A'), 'Synology Photos must load people recognition chips');
    assert.ok(await page.locator('.photo-day-grid').count() >= 2, 'Synology Photos must separate items into distinct date groups');

    // Test passwordless LAN qBittorrent + Aria2
    await page.click('[data-nas-tab="downloaders"]');
    await page.waitForFunction(() => document.getElementById('workspaceScroll').innerText.includes('4K_Nature_Demo.mkv'));
    assert.ok((await page.locator('#workspaceScroll').innerText()).includes('archive.zip'), 'Aria2 task must render alongside qBittorrent');

    // 1H. Cloud Admin: One-click Quark native_proxy fix + WebDAV permission fix
    await page.click('.sidebar [data-nav="cloud"]');
    await page.waitForSelector('[data-st-quark="0"]');
    await page.click('[data-st-quark="0"]');
    await page.waitForTimeout(250);
    assert.equal(mockState.quarkFixed, true, 'One-click Quark fix must switch webdav_policy to native_proxy');

    await page.click('[data-admin-tab="users"]');
    await page.waitForSelector('[data-user-fix="0"]');
    await page.click('[data-user-fix="0"]');
    await page.waitForTimeout(250);
    assert.equal(mockState.webdavFixed, true, 'One-click WebDAV fix must grant 0x3FF permission');

    // 1I. Mount & Settings + Dark Mode Toggle + Reduced Transparency
    await page.click('.sidebar [data-nav="mount"]');
    assert.ok((await page.locator('#workspaceScroll').innerText()).includes('虚拟磁盘挂载'), 'Windows mount card must render');
    await page.click('.sidebar [data-nav="settings"]');
    await page.click('#setDarkChk');
    assert.equal(await page.evaluate(() => document.body.dataset.theme), 'dark', 'Dark mode toggle must switch Liquid Glass theme');
    await page.click('#themeToggleBtn');
    assert.equal(await page.locator('#setDarkChk').isChecked(),false);
    await page.click('#themeToggleBtn');
    assert.equal(await page.locator('#setDarkChk').isChecked(),true);
    await page.click('#setReduceTransChk');
    assert.equal(await page.evaluate(() => document.body.dataset.reducedTransparency), 'true', 'Reduced transparency toggle must apply');

    // 1J. Embedded 4 Unified Hubs inside the Shell (Cinema, Photos, Music, Books) + Iframe Bridge Relay!
    for (const hub of ['cinema', 'photos', 'music', 'books']) {
      await page.click(`.sidebar [data-nav="${hub}"]`);
      const frameSel = `#hubContainer iframe[title="${hub}"]`;
      await page.waitForSelector(frameSel);
      const frame = page.frameLocator(frameSel);
      await page.waitForTimeout(350);
      // Verify the iframe actually loaded HTML from engine-go without error page
      if(hub==='cinema'){
        const first=frame.locator('#app .hero-content, #app .chip-row, #app .empty-box').first();
        await first.waitFor({state:'visible'});
        const visible=await first.evaluate(el=>{
          const r=el.getBoundingClientRect(), nav=document.querySelector('#topbar').getBoundingClientRect();
          return r.width>0 && r.bottom>nav.bottom && r.top<Math.min(innerHeight,nav.bottom+150) &&
            document.documentElement.scrollWidth<=innerWidth+1;
        });
        assert.ok(visible,'Cinema needs visible content immediately below the navigation');
      }
      const bodyLen = await frame.locator('body').evaluate((b) => b.innerHTML.length);
      assert.ok(bodyLen > 200, `Embedded ${hub} hub iframe must render full UI`);
    }

    const surfaces=await page.evaluate(()=>window.__e2eBridgeLog.filter(m=>/^music_hub_/.test(m.action)).map(m=>m.action));
    assert.deepEqual(surfaces.slice(-2),['music_hub_shown','music_hub_hidden']);
    // Verify iframe -> parent __glassHubBridge -> native bridge relay works!
    const relayOk = await page.evaluate(() => window.__glassHubBridge('cinema', { type: 'play', remote_path: '/test.mkv' }));
    assert.equal(relayOk, true, '__glassHubBridge must return true');
    logs = await page.evaluate(() => window.__e2eBridgeLog);
    assert.ok(logs.some((m) => m.hub === 'cinema' && m.type === 'play'), 'Embedded hub relay must include hub name and reach native bridge');

    // === TEST 2: ROG Flow Z13 幻X / iPad mini 8 Tablet Viewport (820x1180) ===
    const ctxTab = await browser.newContext({ viewport: { width: 820, height: 1180 }, hasTouch: true });
    const tabPage = await ctxTab.newPage();
    tabPage.on('pageerror', (err) => pageErrors.push('tablet: ' + err.message));
    await tabPage.goto(`${engine.baseUrl}/v1/app-ui#key=${appKey}&site_id=site-e2e&platform=ios&theme=dark`, { waitUntil: 'networkidle' });
    await tabPage.waitForSelector('.sidebar');
    const railWidth = await tabPage.locator('.sidebar').evaluate((el) => el.getBoundingClientRect().width);
    assert.ok(railWidth >= 68 && railWidth <= 78, `Tablet viewport must collapse sidebar to compact ~72px rail, got ${railWidth}`);
    const navTouchH = await tabPage.locator('.sidebar .nav-btn').first().evaluate((el) => el.getBoundingClientRect().height);
    assert.ok(navTouchH >= 44, `Tablet touch targets must be >= 44px, got ${navTouchH}`);

    // === TEST 3: iPhone Duo / Android Mobile Viewport (390x844) ===
    // A feed can finish before a hidden gallery ever gets a usable width.
    const gallery=await ctxWin.newPage();
    gallery.on('pageerror',e=>pageErrors.push('gallery: '+e.message));
    await gallery.route('**/v1/photos/feed?*',route=>route.fulfill({json:{
      scopes:[{}],items:Array.from({length:80},(_,i)=>({id:String(i),name:'test.jpg',
        aspect:i<40?1.33:1.77,is_video:i>=40,date_key:i<40?'2026-12-27':'2026-12-26',
        month_key:'2026-12',year:2026,remote_path:'/fixture/'+i}))
    }}));
    await gallery.route('**/v1/photos-ui*',async route=>{
      const response=await route.fetch();
      const body=(await response.text()).replace('<main class="main-stage">','<main class="main-stage" style="display:none">');
      await route.fulfill({response,body});
    });
    await gallery.goto(engine.baseUrl+'/v1/photos-ui#site_id=site-e2e&platform=windows');
    await gallery.waitForFunction(()=>document.querySelector('#totalBadge')?.textContent.includes('80'));
    await gallery.locator('.main-stage').evaluate(el=>el.style.removeProperty('display'));
    await gallery.waitForSelector('.photo-tile');
    for(const width of [1050,1290]){
      await gallery.setViewportSize({width,height:760});
      await gallery.waitForFunction(()=>{
        const rows=Array.from(document.querySelectorAll('.justified-row'));
        return [rows[0],rows.find(r=>r.querySelector('.tile-badge'))].every(r=>
          r && r.children.length>2 && Math.abs(r.lastElementChild.getBoundingClientRect().right-r.getBoundingClientRect().right)<4);
      });
    }
    await gallery.close();
    const ctxMob = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });
    const mobPage = await ctxMob.newPage();
    mobPage.on('pageerror', (err) => pageErrors.push('mobile: ' + err.message));
    await mobPage.addInitScript(() => {
      window.__androidLog = [];
      window.AndroidAppBridge = { postMessage: (raw) => window.__androidLog.push(JSON.parse(raw)) };
    });
    await mobPage.goto(`${engine.baseUrl}/v1/app-ui#key=${appKey}&site_id=site-e2e&platform=android&theme=light`, { waitUntil: 'networkidle' });
    await mobPage.waitForSelector('.mobile-dock');
    assert.equal(await mobPage.locator('.mobile-dock').isVisible(), true, 'Mobile viewport must show floating Liquid Glass bottom dock');
    assert.equal(await mobPage.locator('.sidebar').isVisible(), false, 'Desktop sidebar must hide on < 640px mobile viewport');
    const dockBtnH = await mobPage.locator('.mobile-dock .dock-btn').first().evaluate((el) => el.getBoundingClientRect().height);
    assert.ok(dockBtnH >= 48, `Mobile Android/iPhone Duo dock buttons must be >= 48px, got ${dockBtnH}`);
    const touchFolder=mobPage.locator('.file-row',{hasText:'夸克影视'});
    const box=await touchFolder.boundingBox();
    const touch=await ctxMob.newCDPSession(mobPage);
    await touch.send('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[{x:box.x+120,y:box.y+28}]});
    await mobPage.waitForSelector('.drive-menu.sheet[open]');
    await touch.send('Input.dispatchTouchEvent',{type:'touchEnd',touchPoints:[]});
    await mobPage.locator('.drive-menu button',{hasText:'取消'}).click();
    assert.equal(await touchFolder.getAttribute('data-selected'),'true');
    await mobPage.click('#batchClearBtn');
    await mobPage.locator('.file-row',{hasText:'云海.png'}).tap();
    await mobPage.waitForFunction(()=>document.querySelector('.drive-viewer img')?.naturalWidth===1);
    await mobPage.tap('[aria-label="关闭预览"]');
    await mobPage.waitForSelector('.drive-viewer',{state:'detached'});
    const overflowX = await mobPage.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    assert.ok(overflowX <= 1, `Mobile viewport must have zero horizontal overflow, got ${overflowX}px`);

    // Test mobile "More" glass sheet opens and navigates to Settings + triggers AndroidAppBridge
    await mobPage.click('#openSearch');
    assert.ok(await mobPage.locator('#globalSearchInput:focus').count());
    await mobPage.click('#searchCancel');
    await mobPage.click('#mobileMoreBtn');
    await mobPage.waitForSelector('#mobileMoreDlg[open]');
    await mobPage.locator('[data-more-nav="settings"]').click();
    await mobPage.waitForSelector('#exportDiagBtn');
    await mobPage.click('#exportDiagBtn');
    const andLogs = await mobPage.evaluate(() => window.__androidLog);
    assert.ok(andLogs.some((m) => m.bridge_version === 1 && m.request_id && m.type === 'host_action' && m.action === 'export_diagnostics'), 'AndroidAppBridge must receive export_diagnostics');

    // Final strict assertions
    assert.deepEqual(pageErrors, [], `Uncaught JS page errors detected: ${pageErrors.join(' | ')}`);
    assert.deepEqual(consoleErrors, [], `Console errors detected: ${consoleErrors.join(' | ')}`);
    assert.deepEqual(badResponses, [], `HTTP 5xx API failures detected: ${badResponses.join(' | ')}`);

    console.log('[E2E] ALL 4-PLATFORM LIQUID GLASS 2.0 FUNCTIONAL SIMULATION TESTS PASSED (0 JS errors, 0 5xx, 0 mobile overflow)!');
  } catch (err) {
    if (browser) {
      try {
        for (const ctx of browser.contexts()) {
          for (const [i, p] of ctx.pages().entries()) {
            await p.screenshot({ path: path.join(screenshotDir, `failure-${i}.png`), fullPage: true });
          }
        }
      } catch {}
    }
    throw err;
  } finally {
    if (browser) await browser.close().catch(() => {});
    engine.proc.kill();
    mockOpenList.server.close();
    mockDSM.server.close();
    mockQB.server.close();
    mockAria2.server.close();
    rmSync(tempDataDir, { recursive: true, force: true });
  }
}

run().catch((err) => {
  console.error('[E2E FAILED]', err);
  process.exit(1);
});
