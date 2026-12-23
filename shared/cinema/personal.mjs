import {execFile} from 'node:child_process'
import {promisify} from 'node:util'
import {join,posix as p} from 'node:path'
import {writeFileSync,existsSync,readFileSync} from 'node:fs'
import {field,hash,stem,video,nfo} from './match.mjs'
import {gateway} from './player.mjs'
import {api,listing,inside,checked} from './network.mjs'

const exec=promisify(execFile)
const fold=name=>name.normalize('NFC').toLowerCase()
export const same=(a,b)=>fold(a)===fold(b)
export const fingerprint=f=>[f.name,f.size,f.modified].join('|')
const date=s=>s?.match(/^\d{4}-\d{2}-\d{2}/)?.[0]||''
const num=s=>Number.isFinite(+s)&&+s>0?+s:undefined
// Each listing is an immutable snapshot. Build its name index once per scan batch.
const indexes=new WeakMap()
export function sidecars(files,file,personal) {
    if(!indexes.has(files)){
        const names=new Map(),stems=new Map()
        let videos=0
        for(const f of files){
            if(f.is_dir)continue
            names.set(fold(f.name),f)
            if(!video.test(f.name))continue
            videos++
            const k=fold(stem(f.name))
            stems.set(k,(stems.get(k)||0)+1)
        }
        indexes.set(files,{names,stems,videos})
    }
    const {names,stems,videos}=indexes.get(files)
    const name=stem(file),single=videos===1,ambiguous=stems.get(fold(name))>1
    const find=options=>options.map(n=>names.get(fold(n))).find(Boolean)
    const bases=[...['-poster','.poster','_poster','','-thumb'].map(x=>name+x),
        ...(single||!personal?['poster','cover','folder']:[])]
    return {ambiguous,info:find([name+'.nfo',...(single?['movie.nfo']:[])]),
        local:find(bases.flatMap(b=>['.jpg','.jpeg','.png','.webp'].map(ext=>b+ext)))}
}

export function personalMeta(file,xml) {
    const v=field(xml,'video'),a=field(xml,'audio'),recorded=field(xml,'recordedat')
    const day=date(recorded)||date(field(xml,'premiered'))||date(field(xml,'dateadded'))
    return {type:'personal',title:field(xml,'title')||stem(file),plot:field(xml,'plot'),poster:'',
        year:field(xml,'year')||day.slice(0,4),date:day,recorded,
        codec:field(v,'codec'),width:num(field(v,'width')),height:num(field(v,'height')),
        seconds:num(field(v,'durationinseconds'))||num(field(xml,'runtime'))*60||undefined,
        fps:num(field(v,'framerate')),audio:field(a,'codec'),channels:num(field(a,'channels'))}
}

async function tool(name,args) {
    const bin=join(import.meta.dirname,'ffmpeg',name+(process.platform==='win32'?'.exe':''))
    const {stdout}=await exec(bin,['-v','error',...args],{windowsHide:true,encoding:'buffer',
        timeout:30000,killSignal:'SIGKILL',maxBuffer:6*1024*1024})
    return stdout
}

// Only direct media containers. Never resolve playlists or external file references.
const input=['-protocol_whitelist','http,tcp','-format_whitelist','mov,matroska,webm,avi,mpegts,mpeg,mpegvideo,asf,flv,rm,mxf,3gp,3g2,mj2,mp4,m4a',
    '-rw_timeout','12000000','-probesize','5000000','-analyzeduration','5000000']
async function probe(url) {
    const {streams=[],format={}}=JSON.parse(await tool('ffprobe',[...input,'-show_entries',
        'format=duration:format_tags=creation_time,com.apple.quicktime.creationdate:stream=codec_type,codec_name,width,height,duration,avg_frame_rate,channels:stream_tags=creation_time:stream_disposition=attached_pic',
        '-of','json',url]))
    const v=streams.find(s=>s.codec_type==='video'&&!s.disposition?.attached_pic)
    if(!v)throw Error('无视频轨')
    const a=streams.find(s=>s.codec_type==='audio')
    const [n,d]=(v.avg_frame_rate||'').split('/')
    const time=format.tags?.['com.apple.quicktime.creationdate']||format.tags?.creation_time||v.tags?.creation_time
    const recorded=time&&date(time)&&Number.isFinite(Date.parse(time))?time:''
    const duration=num(format.duration)||num(v.duration)
    return {width:v.width,height:v.height,codec:v.codec_name,audio:a?.codec_name,channels:a?.channels,
        seconds:duration?Math.max(1,Math.round(duration)):undefined,
        fps:num(Math.round(n/d*100)/100),recorded,date:date(recorded),year:recorded.slice(0,4)}
}
async function frame(url,seconds) {
    for(const at of seconds>2?[Math.min(seconds*0.12,30),0]:[0]){
        try {
            const jpg=await tool('ffmpeg',['-nostdin',...input,...(at?['-ss',String(at)]:[]),'-threads','2','-i',url,
                '-map','0:V:0','-map_metadata','-1','-an','-sn','-dn','-frames:v','1',
                '-vf',"scale=w='min(iw,960)':h='min(ih,960)':force_original_aspect_ratio=decrease",
                '-threads','2','-c:v','mjpeg','-q:v','3','-f','image2pipe','pipe:1'])
            if(jpg[0]===255&&jpg[1]===216)return jpg
        }catch{ /* Some drivers cannot seek. Try the first frame. */ }
    }
    throw Error('无法截帧')
}

export async function complete(app,site,path,f,m,{info,local,ambiguous},write) {
    if(info&&local)return
    const root=app.active,dir=p.dirname(path),name=stem(path)
    const dest=join(app.dir,hash(JSON.stringify([root.id,path,fingerprint(f)]))+'-frame.jpg')
    if(!local&&existsSync(dest))m.poster=dest
    const warn=msg=>app.warnings.push(msg)
    let metadata
    if(!info||(!local&&!m.poster)){
        const {urls,close}=await gateway(site,[path])
        try{
            if(!info) {
                try{metadata=await probe(urls[0]);Object.assign(m,metadata)}
                catch{warn('部分视频无法读取技术信息，已保留文件名')}
            }
            if(!local&&!m.poster) {
                try{writeFileSync(dest,await frame(urls[0],m.seconds));m.poster=dest}
                catch{warn('部分视频无法生成封面')}
            }
        }finally{close()}
    }
    if(!root.sync)return
    if(ambiguous){warn('存在同名的不同格式视频，已跳过同步');return}
    const pending=[]
    if(!info&&metadata)pending.push(['nfo',name+'.nfo',Buffer.from(nfo(m))])
    if(!local&&m.poster)pending.push(['poster',name+'-poster.jpg',readFileSync(m.poster)])
    for(const [kind,file,bytes] of pending){
        const target=p.join(dir,file)
        const protectedPath=x=>(site.protected||[]).some(r=>inside(x.normalize('NFC').toLowerCase(),checked(r).normalize('NFC').toLowerCase()))
        if(!write||!inside(target,root.path)||protectedPath(path)||protectedPath(target)){
            warn('只读目录，生成结果仅保存在本机');return
        }
        try{
            const fresh=await listing(site,dir,true)
            const source=fresh.files.find(x=>x.name===f.name&&!x.is_dir)
            const sides=sidecars(fresh.files,f.name,true)
            if(!fresh.write||!source||fingerprint(source)!==fingerprint(f)||sides.ambiguous||
                fresh.files.some(x=>same(x.name,file))||(kind==='nfo'?sides.info:sides.local)||
                !app.rows('SELECT 1 FROM roots WHERE id=? AND stamp=?',root.id,root.stamp).length){
                warn('目录已变化，已跳过冲突项');continue
            }
            await api(site,'put',{path:target},bytes)
            app.run('INSERT INTO changes VALUES (?,?,?,?,?)',Date.now(),root.id,kind,path,target)
        }catch{warn('部分资料未能同步，请检查目录权限和网络后重扫');return}
    }
}
