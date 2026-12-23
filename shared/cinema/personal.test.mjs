import test from 'node:test'
import assert from 'node:assert/strict'
import {execFileSync} from 'node:child_process'
import {createServer} from 'node:http'
import {once} from 'node:events'
import {mkdtempSync,rmSync,existsSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join,posix} from 'node:path'
import {pathToFileURL} from 'node:url'
import {personalMeta,sidecars} from './personal.mjs'
import {nfo} from './match.mjs'

const home=process.env.CINEMA_TEST_HOME||import.meta.dirname
const {Cinema}=await import(pathToFileURL(join(home,'catalog.mjs')))
const ff=join(home,'ffmpeg',process.platform==='win32'?'ffmpeg.exe':'ffmpeg')
test('personal metadata and poster variants',()=>{
    const m=personalMeta('img.mov','<movie><title><![CDATA[旅行 & 周末]]></title><premiered>2024-06-18</premiered></movie>')
    assert.equal(personalMeta('x.mp4',nfo({...m,width:320})).width,320)
    assert.equal(personalMeta('x.mp4',nfo(m)).title,'旅行 & 周末')
    const files=['IMG.mov','IMG.mp4','poster.jpg','IMG.poster.PNG'].map(name=>({name}))
    assert.ok(sidecars(files,'IMG.mov',true).ambiguous)
    assert.equal(sidecars(files,'IMG.mov',true).local.name,'IMG.poster.PNG')
    assert.equal(sidecars(files.slice(0,3),'IMG.mov',true).local,undefined)
})

async function setup(t,files) {
    const db=mkdtempSync(join(tmpdir(),'drive-media-'))
    const puts=[],reads=[]
    const site={id:'test',name:'Cloud',user:'test',root:'/',protected:[]}
    const srv=createServer(async(req,res)=>{
        const chunks=[]
        for await(const c of req)chunks.push(c)
        const body=Buffer.concat(chunks)
        const send=data=>res.end(JSON.stringify({data,code:200}))
        if(req.method==='PUT'){
            const path=decodeURIComponent(req.headers['file-path'])
            puts.push(path)
            files[path]=body
            return send({})
        }
        if(req.method==='POST'){
            const {path}=JSON.parse(body)
            if(req.url.endsWith('/get'))return send({raw_url:site.url+encodeURI(path)})
            const content=Object.keys(files).filter(x=>posix.dirname(x)===path).map(x=>({name:posix.basename(x),size:files[x].length}))
            return send({content,write:true,total:content.length})
        }
        const path=decodeURI(req.url),b=files[path]
        reads.push(path)
        const start=parseInt(req.headers.range?.split('=')[1])||0
        res.setHeader('Accept-Ranges','bytes')
        if(req.headers.range){
            res.statusCode=206
            res.setHeader('Content-Range','bytes '+start+'-'+(b.length-1)+'/'+b.length)
        }
        res.setHeader('Content-Length',b.length-start)
        res.end(b.subarray(start))
    })
    srv.listen(0,'127.0.0.1')
    await once(srv,'listening')
    site.url='http://127.0.0.1:'+srv.address().port
    const input={sites:[site],site:'test',path:'/A',op:'add',sync:true,db,token:'must-not-be-used'}
    const app=new Cinema(input)
    const original=globalThis.fetch,external=[]
    globalThis.fetch=(url,options)=>{
        if(new URL(url).origin!==site.url){external.push(url);throw Error('Unexpected online request')}
        return original(url,options)
    }
    t.after(()=>{globalThis.fetch=original;app.db.close();srv.close();rmSync(db,{recursive:true,force:true});assert.deepEqual(external,[])})
    const run=async overrides=>{
        app.cache.clear()
        app.warnings=[]
        app.q={...input,...overrides}
        return await app.execute()
    }
    return {app,run,site,puts,reads}
}
test('existing sidecars skip video and TMDB, modes and same filenames preserve independent progress',async t=>{
    const files={}
    for(const dir of ['/A/','/B/']){
        files[dir+'sample.2024.mov']=Buffer.from('unread')
        files[dir+'sample.2024.NFO']=Buffer.from('<movie><title>旅行</title></movie>')
        files[dir+'sample.2024-poster.JPG']=Buffer.from([255,216,255,217])
    }
    const {run,app,reads,puts}=await setup(t,files)
    const a=await run({})
    const id=a.items[0].id
    await run({op:'fav',id})
    const b=await run({path:'/B'})
    assert.equal(b.total,2)
    assert.equal(b.items.filter(x=>x.favorite).length,1)
    assert.equal(b.items[0].title,'旅行')
    await run({op:'rescan',id:a.roots[0].id,kind:'film',sync:false})
    assert.equal(app.find(id).m.type,'personal')
    assert.equal(reads.length,4)
    files['/A/trip.mp4']=files['/A/sample.2024.mov']
    files['/A/trip.nfo']=files['/A/sample.2024.NFO']
    await run({kind:'film'})
    assert.equal(puts.length,0)
    assert.ok(!reads.some(x=>x.endsWith('.mov')))
})
test('real video, missing files only, read-only and ambiguous stems',{skip:!existsSync(ff)},async t=>{
    const data=execFileSync(ff,['-v','error','-f','lavfi','-i','testsrc2=size=320x180:rate=12','-t','3',
        '-metadata','creation_time=2024-06-18T12:30:00Z','-c:v','mpeg4','-movflags','frag_keyframe+empty_moov','-f','mp4','pipe:1'])
    const files={'/A/IMG_001.mov':data}
    const {run,app,reads,puts,site}=await setup(t,files)
    const cached=await run({sync:false})
    assert.equal(puts.length,0)
    assert.ok(existsSync(cached.items[0].poster))
    assert.equal((await run({sync:false})).total,1)
    assert.equal(puts.length,0)
    const first=await run({})
    assert.deepEqual(puts,['/A/IMG_001.nfo','/A/IMG_001-poster.jpg'],first.message)
    const row=app.find(first.items[0].id)
    assert.equal(row.m.width,320)
    assert.equal(row.m.date,'2024-06-18')
    assert.equal(row.m.seconds,3)
    assert.equal(files[puts[1]].readUInt16BE(),0xffd8)
    const scan=()=>run({op:'rescan',id:first.roots[0].id})
    reads.length=0
    await scan()
    assert.ok(!reads.includes('/A/IMG_001.mov'))
    assert.equal(puts.length,2)
    delete files[puts[0]]
    await scan()
    assert.deepEqual(puts.slice(2),[puts[0]])
    delete files[puts[1]]
    await scan()
    assert.deepEqual(puts.slice(3),[puts[1]])
    site.protected=['/A']
    delete files[puts[0]]
    assert.match((await scan()).message,/只读/)
    site.protected=[]
    files['/A/IMG_001.mp4']=data
    assert.match((await scan()).message,/同名/)
    assert.equal(puts.length,4)
    delete files['/A/IMG_001.mp4']
    const original=app.readMeta.bind(app)
    app.readMeta=async (...args)=>{
        files['/A/IMG_001.NFO']=Buffer.from('<movie><title>其他设备</title></movie>')
        return original(...args)
    }
    assert.match((await scan()).message,/冲突/)
    assert.equal(puts.length,4)
})
