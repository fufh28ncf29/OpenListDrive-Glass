import {posix as p} from 'node:path'
import {readFileSync,existsSync} from 'node:fs'
import {Scanner,same,jpeg,siteKey} from './scan.mjs'
import {stem,label,key,preferredName,nfo} from './match.mjs'
import {api,inside,checked,listing,tmdb,stream} from './network.mjs'
import {play} from './player.mjs'
const encode=JSON.stringify
const clock=s=>s?[...(s>=3600?[Math.floor(s/3600)]:[]),Math.floor(s/60)%60,Math.floor(s%60)].map(n=>String(n).padStart(2,'0')).join(':'):''
const pretty=n=>n>1073741824?(n/1073741824).toFixed(1)+' GB':Math.round(n/1048576)+' MB'
export class Cinema extends Scanner {
    // Keep manual source selection. Resolve a replacement only when the selected
    // version is unreachable; do not stitch bytes from different encodes together.
    async playable(row) {
        const options=[row]
        if(row.m.type!=='personal'&&(row.m.tmdb||row.m.year)) {
            const others=this.rows('SELECT s.id,s.meta,r.site FROM sources s JOIN roots r ON r.id=s.root WHERE s.id<>?',row.id)
                .filter(r=>this.sites.has(r.site))
                .map(r=>({id:r.id,m:JSON.parse(r.meta)}))
                .filter(r=>key(r.m)===key(row.m)&&label(r.m)===label(row.m))
                .sort((a,b)=>b.m.size-a.m.size)
            options.push(...others.map(r=>this.find(r.id)))
        }
        if(options.length===1)return row
        for(const item of options) {
            try{
                const response=await stream(item.site,item.path,'bytes=0-0',AbortSignal.timeout(8000))
                await response.body?.cancel()
                if(!response.ok)continue
                if(item.id!==row.id)this.warnings.push('原来源不可用，已切换到 '+item.site.name)
                return item
            }catch{ /* try the next indexed version */ }
        }
        throw Error('所有已连接来源均无法读取，请检查站点登录状态或重新扫描')
    }
    list(message='',next='',plan='') {
        const q=this.q
        const buckets=new Map(), roots=this.roots().map(r=>({id:r.id,personal:!!r.personal,sync:!!r.sync,path:r.path,site:this.sites.get(r.site).id,title:this.sites.get(r.site).name+'  ·  '+r.path,
            count:this.rows('SELECT count(*) n FROM queue WHERE root=?',r.id)[0].n}))
        const items=[]
        for(const row of this.rows(`SELECT s.*,r.site FROM sources s JOIN roots r ON r.id=s.root
            ORDER BY played DESC,added DESC`)){
            const site=this.sites.get(row.site)
            if(!site)continue
            const m=JSON.parse(row.meta),personal=m.type==='personal',group=personal?'personal:'+row.id:key(m)
            if(q.group && q.group!==group)continue
            if(!q.group){
                if(q.query && ![row.path,site.name,m.title,m.year,m.plot].join(' ').toLowerCase().includes(q.query.toLowerCase().trim()))continue
                if(q.filter==='个人视频'&&!personal||q.filter==='电影'&&m.type!=='movie'||q.filter==='剧集'&&m.type!=='tv'||q.filter==='收藏'&&!row.fav||
                  q.filter==='继续观看'&&(!row.played||row.done)||q.filter==='历史'&&!row.played||q.filter==='未匹配'&&(personal||m.tmdb))continue
            }
            if(!buckets.has(group))buckets.set(group,[])
            buckets.get(group).push({...row,m,site})
        }
        for(const [group,rows] of buckets) {
            const versions=new Map(),episodes=new Map()
            for(const {m} of rows){
                const ep=label(m)
                versions.set(ep,1+(versions.get(ep)||0))
                if(m.episode){
                    if(!episodes.has(m.season))episodes.set(m.season,new Set())
                    episodes.get(m.season).add(m.episode)
                }
            }
            let gaps=[]
            for(const [s,eps] of episodes)for(let i=1;i<Math.min(2000,Math.max(...eps));i++)if(!eps.has(i))gaps.push('S'+s+'E'+i)
            const dup=rows.length-versions.size
            if(!q.group&&(q.filter==='多版本'&&!dup||q.filter==='缺集'&&!gaps.length))continue
            for(const row of q.group?rows:[rows[0]]) {
                const {m,site}=row
                const expand=!q.group&&(rows.length>1||m.type==='tv')
                const source=[site.name,pretty(m.size),row.path.match(/(?:^|[^a-z0-9])(2160p|1080p|4k|720p|remux|hdr)(?![a-z0-9])/i)?.[1]].filter(Boolean).join(' · ')
                const personal=m.type==='personal',seconds=m.seconds||row.duration
                const resolution=m.width&&m.height?m.width+' × '+m.height:''
                const quality=m.width>=3800||m.height>=2000?'4K':m.width>=2500||m.height>=1400?'2K':m.width>=1900||m.height>=1000?'1080P':m.width>=1200||m.height>=700?'720P':(row.path.match(/(?:^|[^a-z0-9])(2160p|1080p|4k|720p|remux|hdr)(?![a-z0-9])/i)?.[1]||'').toUpperCase()
                const technical=[resolution,m.fps&&m.fps+' fps',m.codec?.toUpperCase(),m.audio?.toUpperCase(),m.channels&&m.channels+' 声道'].filter(Boolean).join(' · ')
                const info=personal?[m.date||m.year||m.modified?.slice(0,10),resolution||site.name,pretty(m.size)].filter(Boolean).join(' · '):[m.year,expand&&episodes.size?episodes.size+' 季 '+versions.size+' 集':label(m),expand?dup?'多 '+dup+' 个版本':'':source,
                    row.done?'已看':row.played?Math.floor(row.position/60)+' 分钟':'',row.fav?'♥':''].filter(Boolean).join(' · ')
                const detail=personal?[m.recorded?'录制时间  '+m.recorded:m.date||m.year,technical,clock(seconds),m.plot,site.name+' · '+pretty(m.size),row.path].filter(Boolean).join('\n'):[m.title+' '+label(m)+' '+(m.subtitle||''),m.tmdb?'TMDB '+m.tmdb+(m.rating?'   ★ '+m.rating:''):'未关联 TMDB',
                    gaps.length?'可能缺集 '+gaps.slice(0,20).join('、'):'',m.plot,source,row.path].filter(Boolean).join('\n')
                items.push({title:q.group?[label(m),m.title,m.subtitle].filter(Boolean).join(' '):m.title,
                    personal,time:clock(seconds),favorite:!!row.fav,progress:row.done?100:seconds?Math.min(100,Math.round(row.position/seconds*100)):0,
                    id:row.id,poster:m.poster||'',info,detail,group:expand?group:'',sort:m.season*100000+m.episode,
                    badge:quality||(expand&&m.type==='tv'?episodes.size+'季':dup?dup+1+'版本':''),
                    codec:m.codec?m.codec.toUpperCase():'',
                    audio:[m.audio?.toUpperCase(),m.channels?m.channels+'声道':''].filter(Boolean).join(' · '),
                    fps:m.fps?m.fps+' fps':'',
                    resolution,
                    date:m.date||m.year||m.modified?.slice(0,10)||'',
                    recorded:m.recorded||'',
                    plot:m.plot||'',
                    site:site.name,
                    siteId:site.id,
                    path:row.path,
                    size:pretty(m.size),
                    played:row.played||0})
            }
        }
        if(q.group)items.sort((a,b)=>a.sort-b.sort)
        const offset=q.offset||0
        return {items:items.slice(offset,offset+60),total:items.length,roots,message:[message,...new Set(this.warnings)].filter(Boolean).join(' · '),next,plan}
    }
    async organize(rows,mode,confirm) {
        if(!['nfo','rename','poster'].includes(mode)||!rows.length||rows.length>60)throw Error('请选择本页的影片或版本')
        const changes=[],listingCache=new Map(),targets=new Set()
        for(const row of rows) {
            const {site,path,m}=row,dir=p.dirname(path)
            if(!inside(path,checked(site.root||'/'))||site.protected.some(r=>inside(path.normalize('NFC').toLowerCase(),checked(r).normalize('NFC').toLowerCase())))throw Error('目录已设置为只读')
            const k=siteKey(site)+dir
            if(!listingCache.has(k))listingCache.set(k,await listing(site,dir,true))
            const {files,write}=listingCache.get(k)
            if(!write)throw Error('没有目录写入权限')
            const current=files.find(f=>f.name===p.basename(path))
            if(!current||current.size!==m.size||(current.modified||'')!==m.modified)throw Error('源文件已变化，请重新扫描')
            const name=mode==='rename'?preferredName(m,path):stem(path)+(mode==='nfo'?'.nfo':'-poster.jpg')
            if(mode==='rename'&&name===p.basename(path))continue
            if(mode==='rename'&&files.some(f=>f!==current&&f.name.toLowerCase().startsWith(stem(path).toLowerCase())&&/\.(ass|srt|ssa|vtt|nfo|jpg|png|jpeg|webp)$/i.test(f.name)))
                throw Error('存在配套文件，请保留原名或先单独整理配套文件')
            const target=p.join(dir,name)
            if(files.some(f=>same(f.name,name))||targets.has(k+'/'+name.toLowerCase()))throw Error('重名，已阻止覆盖 '+target)
            targets.add(k+'/'+name.toLowerCase())
            if(mode==='poster'&&(!m.poster||!existsSync(m.poster)||!jpeg(readFileSync(m.poster))))throw Error('请先获取 JPEG 海报')
            changes.push({site,path,target,name,row})
        }
        if(!changes.length)throw Error('没有需要更改的文件')
        const plan=changes.map(x=>x.site.name+'  '+x.path+' → '+x.target).join('\n')
        if(!confirm)return plan
        if(plan!==confirm)throw Error('变更与预览不一致，请重新预览')
        let completed=0
        for(const {site,path,target,name,row} of changes) {
            try {
                const fresh=await listing(site,p.dirname(path),true)
                const source=fresh.files.find(f=>f.name===p.basename(path))
                if(!fresh.write || !source || source.size!==row.m.size || (source.modified||'')!==row.m.modified ||
                    fresh.files.some(f=>same(f.name,name)))throw Error('目录已变化或出现同名文件')
                if(mode==='rename'){
                    await api(site,'rename',{path,name})
                    this.run('UPDATE sources SET path=?,signature=? WHERE id=?',target,'',row.id)
                } else await api(site,'put',{path:target},mode==='poster'?readFileSync(row.m.poster):Buffer.from(nfo(row.m)))
                this.run('INSERT INTO changes VALUES (?,?,?,?,?)',Date.now(),row.root,mode,path,target)
                completed++
            }catch(e){throw Error('已完成 '+completed+' 项，后续已停止。请重新扫描核对。'+e.message)}
        }
        return ''
    }
    async execute(){
        const q=this.q
        let next='',message='',plan=''
        switch(q.op) {
        case 'add':
        case 'scan':{
            const id=q.op==='add'?this.begin():q.id
            await this.scan(id)
            const count=this.rows('SELECT count(*) n FROM queue WHERE root=?',id)[0].n
            if(count)next=id
            for(const warning of new Set(this.warnings))this.run('INSERT OR IGNORE INTO scanWarnings VALUES (?,?)',id,warning)
            this.warnings=this.rows('SELECT message FROM scanWarnings WHERE root=?',id).map(r=>r.message)
            message=count?'待扫描 '+count+' 个目录':'扫描完成'
            break
        }
        case 'rescan':{
            const root=this.roots().find(r=>r.id===q.id)
            if(!root)throw Error('找不到媒体库')
            this.site=this.sites.get(root.site)
            q.path=root.path
            this.q={...q,op:'add',kind:root.personal?'personal':'film',sync:!!root.sync}
            return this.execute()
        }
        case 'remove':
            if(!this.roots().some(r=>r.id===q.id))throw Error('找不到媒体库')
            this.tx(()=>{
                this.run('DELETE FROM sources WHERE root=?',q.id)
                this.run('DELETE FROM series WHERE root=?',q.id)
                this.run('DELETE FROM queue WHERE root=?',q.id)
                this.run('DELETE FROM scanWarnings WHERE root=?',q.id)
                this.run('DELETE FROM preferences WHERE root=?',q.id)
                this.run('DELETE FROM roots WHERE id=?',q.id)
            })
            message='已移除本地索引，网盘文件未改动'
            break
        case 'fav':
            this.find(q.id)
            this.run('UPDATE sources SET fav=1-fav WHERE id=?',q.id)
            break
        case 'match':{
            const row=this.find(q.id)
            if(row.m.type==='personal')throw Error('个人视频不使用在线匹配')
            const value=q.value.trim()
            if(!value)throw Error('请输入片名或 TMDB ID')
            let m={...row.m,poster:'',image:'',plot:'',rating:'',year:'',tmdb:''}
            if(/^\d+$/.test(value)){
                if(!q.token)throw Error('请填写 TMDB Key')
                m=await tmdb(m,q.token,value)
                await this.cover(m)
            }else m={...m,title:value,poster:row.m.poster}
            this.run('UPDATE sources SET meta=? WHERE id=?',encode({...m,manual:true}),q.id)
            message='已锁定匹配，后续扫描保留'
            break
        }
        case 'play':{
            const row=await this.playable(this.find(q.id))
            await play(row.site,row,(pos,duration,end)=>{
                this.run('UPDATE sources SET played=?,position=?,duration=?,done=? WHERE id=?',
                    Date.now(),pos,duration,Number(end||duration>0&&pos/duration>=0.95),row.id)
            })
            message='观看记录已保存'
            break
        }
        case 'organize':
            plan=await this.organize([...new Set(q.ids)].map(id=>this.find(id)),q.value,q.confirm)
            if(!plan)message='操作完成，请重新扫描以更新目录'
            break
        case 'list':break
        default:throw Error('未知请求')
        }
        return this.list(message,next,plan)
    }
}
