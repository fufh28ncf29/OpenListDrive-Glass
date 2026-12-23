import {createServer} from 'node:http'
import {randomBytes} from 'node:crypto'
import {readFileSync,existsSync} from 'node:fs'
import {join,basename,extname} from 'node:path'
import {spawn} from 'node:child_process'
import {once} from 'node:events'
import {pipeline} from 'node:stream/promises'
import {stream} from './network.mjs'

export async function gateway(site,paths) {
    const ticket=randomBytes(32).toString('hex')
    const routes=new Map(paths.map((path,i)=>['/'+ticket+'/'+i+extname(path),path]))
    const server=createServer(async (req,res)=>{
        const controller=new AbortController()
        res.on('close',()=>controller.abort())
        const path=routes.get(req.url)
        if(!path || !['HEAD','GET'].includes(req.method) || req.headers.host!==server.address().address+':'+server.address().port ||
            req.headers.origin || req.headers['sec-fetch-site'] || (req.headers.range&&!/^bytes=\d*-\d*$/.test(req.headers.range))) {
            res.writeHead(404).end()
            return
        }
        try {
            const response=await stream(site,path,req.headers.range,controller.signal,req.method==='HEAD')
            for(const h of ['content-type','content-length','accept-ranges','content-range','last-modified'])
                if(response.headers.has(h))res.setHeader(h,response.headers.get(h))
            res.writeHead(response.status)
            if(response.body)await pipeline(response.body,res)
            else res.end()
        } catch {
            if(!res.headersSent)res.writeHead(502)
            res.end()
        }
    })
    server.listen(0,'127.0.0.1')
    await once(server,'listening')
    return {urls:[...routes.keys()].map(k=>'http://127.0.0.1:'+server.address().port+k),
        close:()=>{server.close(); server.closeAllConnections()}}
}

export async function play(site,row,save,headless=false) {
    const dir=import.meta.dirname
    const exe=join(dir,readFileSync(join(dir,'player-path.txt'),'utf8').trim())
    if(!existsSync(exe))throw Error('未找到内置 mpv')
    const {urls,close}=await gateway(site,[row.path,...row.m.subs])
    try {
        const args=['--config-dir='+join(dir,'ui'),'--no-terminal','--osc=no',
            '--force-media-title='+row.m.title.replace(/[\r\n]/g,' ').slice(0,200),'--autofit=85%x85%','--force-window=yes','--hwdec=auto-safe',
            '--input-default-bindings=yes','--sub-auto=no','--ytdl=no',
            ...(process.platform==='win32'&&!headless?['--border=no','--snap-window=yes']:[]),
            ...(headless?['--vo=null','--ao=null','--force-window=no','--speed=4']:[]),
            '--slang=zh,chi,zho,chs,eng','--alang=zh,chi,zho,jpn,eng','--cache=yes',
            '--script='+join(dir,'watch.lua'),'--start='+Math.max(0,row.done?0:row.position-2),
            ...urls.slice(1).map(url=>'--sub-file='+url),'--',urls[0]]
        const child=spawn(exe,args,{windowsHide:true,cwd:dir,stdio:['ignore','pipe',headless?'inherit':'ignore']})
        let pending='',seen=false
        child.stdout.setEncoding('utf8')
        child.stdout.on('data',chunk=>{
            pending+=chunk
            const lines=pending.split('\n')
            pending=lines.pop().slice(-256)
            for(const line of lines) {
                const match=/^OLD_PROGRESS (\d+) (\d+) ([01])/.exec(line)
                if(match) {
                    seen=true
                    save(+match[1],+match[2],match[3]==='1')
                }
            }
        })
        const [code]=await once(child,'close')
        if(code || !seen)throw Error('播放未开始或中断，请检查网盘连接和音视频格式')
    } finally { close() }
}
