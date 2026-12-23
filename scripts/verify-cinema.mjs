// Executed with the packaged runtime, against an isolated OpenList Local mount.
import assert from 'node:assert/strict'
import {spawn,execFileSync} from 'node:child_process'
import {once} from 'node:events'
import {createServer} from 'node:net'
import {readFileSync,writeFileSync,mkdirSync,mkdtempSync,existsSync,rmSync} from 'node:fs'
import {join} from 'node:path'
import {pathToFileURL} from 'node:url'
import {tmpdir} from 'node:os'
import {setTimeout as wait} from 'node:timers/promises'

const [home,bin]=process.argv.slice(2)
const {Cinema}=await import(pathToFileURL(join(home,'catalog.mjs')))
const {play}=await import(pathToFileURL(join(home,'player.mjs')))
const tmp=mkdtempSync(join(tmpdir(),'drive-live-')),data=join(tmp,'data'),mount=join(tmp,'videos')
mkdirSync(data);mkdirSync(mount)
const tcp=createServer()
tcp.listen(0,'127.0.0.1')
await once(tcp,'listening')
const port=tcp.address().port
tcp.close()
const password=crypto.randomUUID()+'!Ab4'
const url='http://127.0.0.1:'+port
const env={...process.env,OPENLIST_ADMIN_PASSWORD:password}
execFileSync(bin,['admin','set',password,'--data',data],{env,cwd:tmp,stdio:'ignore',timeout:20000})
const cfg=join(data,'config.json')
const settings=JSON.parse(readFileSync(cfg))
Object.assign(settings.scheme,{address:'127.0.0.1',http_port:port,https_port:-1})
writeFileSync(cfg,JSON.stringify(settings))
const server=spawn(bin,['server','--data',data],{env,cwd:tmp,stdio:'ignore'})
let app
try {
    for(let i=0;i<100;i++) {
        try {if((await fetch(url+'/ping')).ok)break} catch {}
        await wait(150)
    }
    async function post(route,body,token=''){
        const response=await fetch(url+'/api/'+route,{method:'POST',headers:{Authorization:token,'Content-Type':'application/json'},body:JSON.stringify(body)})
        const result=await response.json()
        assert.equal(result.code,200,route+' failed: '+result.code)
        return result.data
    }
    const {token}=await post('auth/login',{username:'admin',password})
    execFileSync(join(home,'ffmpeg',process.platform==='win32'?'ffmpeg.exe':'ffmpeg'),
        ['-v','error','-f','lavfi','-i','testsrc2=size=320x180:rate=12','-t','3','-c:v','mpeg4',
        '-metadata','creation_time=2024-06-18T12:30:00Z',join(mount,'测试片.2024.mp4')],{timeout:20000})
    await post('admin/storage/create',{mount_path:'/Media',driver:'Local',cache_expiration:0,
        addition:JSON.stringify({root_folder_path:mount})},token)
    const site={id:'test',url,token,root:'/',user:'admin',name:'test',protected:[]}
    const q={sites:[site],site:'test',db:tmp,op:'add',path:'/Media',sync:true}
    app=new Cinema(q)
    const result=await app.execute()
    assert.equal(result.total,1)
    const id=result.items[0].id
    const row=app.find(id)
    console.log('Verified real OpenList scan')
    let ended=false
    await play(site,row,(pos,duration,eof)=>{ if(eof)ended=true },true)
    assert.ok(ended,'Expected mpv EOF via Lua')
    console.log('Verified packaged mpv playback and progress via private proxy')
    const info=join(mount,'测试片.2024.nfo'),poster=join(mount,'测试片.2024-poster.jpg')
    assert.ok(existsSync(info)&&existsSync(poster),result.message)
    assert.match(readFileSync(info,'utf8'),/<width>320<\/width>/)
    assert.equal(readFileSync(poster).readUInt16BE(),0xffd8)
    writeFileSync(info,'<movie><title>保留我的标题</title></movie>')
    app.q={...q,op:'rescan',id:result.roots[0].id}
    const again=await app.execute()
    assert.equal(again.items[0].id,id)
    assert.equal(again.items[0].title,'保留我的标题')
    assert.equal(readFileSync(info,'utf8'),'<movie><title>保留我的标题</title></movie>')
    console.log('Verified FFprobe, FFmpeg JPEG, OpenList sidecar upload and preserved NFO')
} finally {
    app?.db.close()
    if(server.exitCode===null){const closed=once(server,'exit');server.kill();await closed}
    rmSync(tmp,{recursive:true,force:true,maxRetries:4})
}
