import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { runInNewContext } from 'node:vm'
import test from 'node:test'
import { Overlayer } from '../shared/book-reader/overlayer.js'

const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8')
const html = read('shared/book-reader/glass-reader.html')
const moduleBody = html.split('<script type="module">')[1].split('</script>')[0]

test('Reader uses one source tree and parses as a module', () => {
  assert.ok(read('windows/src/OpenListDrive.App/OpenListDrive.App.csproj').includes('shared\\book-reader\\**\\*'))
  assert.ok(read('mobile/android/build.gradle.kts').includes('../../shared/book-reader'))
  for (const script of ['mobile/ios/build.sh', 'scripts/build.sh']) {
    assert.ok(read(script).includes('shared/book-reader'))
  }
  const check = spawnSync(process.execPath, ['--input-type=module', '--check'], {input: moduleBody})
  assert.equal(check.status, 0, check.stderr.toString())
})

test('Annotations restore only on their section and do not overwrite host progress', async () => {
  const listeners = {}, sent = [], paints = []
  const foliateView = {
    addEventListener: (type, cb) => { listeners[type] = cb },
    getCFI: (i, r) => i + ':' + r.toString(),
    resolveCFI: cfi => ({index:Number(cfi.split(':')[0])}),
    addAnnotation: async a => { paints.push(a) }
  }
  const ctx = {foliateView, notes: [{range:true,cfi:'3:excerpt',color:'green'}, {range:true,cfi:'4:next'}],
    window:{chrome:{webview:{postMessage:x=>sent.push(JSON.parse(x))}}}, Overlayer, queueMicrotask}
  runInNewContext(moduleBody.slice(moduleBody.indexOf('const ink ='), moduleBody.indexOf('function openDrawer(')), ctx)
  runInNewContext(moduleBody.match(/function emitHostMessage[\s\S]*?\n}/)[0], ctx)
  ctx.emitHostMessage({type:'highlight'})
  ctx.emitHostMessage({type:'progress',fraction:0.4})
  assert.deepEqual(sent,[{type:'progress',fraction:0.4}])
  const doc = {getSelection:()=>({rangeCount:1,getRangeAt:()=> 'excerpt'})}
  assert.equal(ctx.captureSelection(doc,3).cfi,'3:excerpt')
  ctx.bindAnnotations(foliateView)
  listeners['create-overlay']({detail:{index:3}})
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(paints.length,1)
  listeners['draw-annotation']({detail:{annotation:paints[0],draw:(fn,opts)=>{
    assert.equal(fn,Overlayer.highlight)
    assert.equal(opts.color,'#4ade80')
  }}})
})
