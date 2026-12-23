import {DatabaseSync} from 'node:sqlite'
import {posix as p,join} from 'node:path'
import {mkdirSync,existsSync,writeFileSync} from 'node:fs'
import {setTimeout as sleep} from 'node:timers/promises'
import {identify,video,hash,stem,key} from './match.mjs'
import {inside,checked,listing,stream,tmdb,small} from './network.mjs'

import {same,fingerprint,sidecars,personalMeta,complete} from './personal.mjs'
export {same}
const encode=JSON.stringify
export const jpeg=b=>b[0]===255&&b[1]===216
export const siteKey=s=>hash(encode([s.id,new URL(s.url).origin,s.user,s.root]))
export class Scanner {
    constructor(input) {
        this.q={...input}
        this.sites=new Map(input.sites.map(s=>[siteKey(s),s]))
        this.site=input.sites.find(s=>s.id===input.site)
        this.dir=join(input.db,'Cinema')
        mkdirSync(this.dir,{recursive:true,mode:0o700})
        this.db=new DatabaseSync(join(this.dir,'catalog.sqlite'))
        this.db.exec(`PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS roots (id TEXT PRIMARY KEY,site TEXT,path TEXT,stamp TEXT);
            CREATE TABLE IF NOT EXISTS preferences (root TEXT PRIMARY KEY,personal INTEGER,sync INTEGER);
            CREATE TABLE IF NOT EXISTS series (root TEXT,path TEXT,stamp TEXT,data TEXT,PRIMARY KEY(root,path));
            CREATE TABLE IF NOT EXISTS queue (root TEXT,path TEXT,PRIMARY KEY(root,path));
            CREATE TABLE IF NOT EXISTS sources (
              id TEXT PRIMARY KEY,root TEXT,path TEXT,stamp TEXT,signature TEXT,meta TEXT,
              position INTEGER DEFAULT 0,duration INTEGER DEFAULT 0,done INTEGER DEFAULT 0,
              played INTEGER DEFAULT 0,added INTEGER,fav INTEGER DEFAULT 0,
              UNIQUE(root,path));
            CREATE INDEX IF NOT EXISTS byRoot ON sources(root,stamp);
            CREATE TABLE IF NOT EXISTS scanWarnings (root TEXT,message TEXT,PRIMARY KEY(root,message));
            CREATE TABLE IF NOT EXISTS changes (at INTEGER,root TEXT,action TEXT,path TEXT,target TEXT);`)
        this.warnings=[]
        this.cache=new Map()
    }
    run(s,...a){return this.db.prepare(s).run(...a)}
    rows(s,...a){return this.db.prepare(s).all(...a)}
    tx(f){
        this.db.exec('BEGIN IMMEDIATE')
        try { f(); this.db.exec('COMMIT') }
        catch(e) {this.db.exec('ROLLBACK');throw e}
    }
    roots(){return this.rows('SELECT r.*,coalesce(p.personal,0) personal,coalesce(p.sync,0) sync FROM roots r LEFT JOIN preferences p ON r.id=p.root').filter(r=>this.sites.has(r.site))}
    find(id){
        const row=this.rows('SELECT s.*,r.site FROM sources s JOIN roots r ON r.id=s.root WHERE s.id=?',id)[0]
        if(!row||!this.sites.has(row.site))throw Error('来源已断开，请重新选择')
        return {...row,m:JSON.parse(row.meta),site:this.sites.get(row.site)}
    }
    begin(){
        const s=this.site
        if(!s)throw Error('请先在文件页连接 OpenList 站点')
        const path=checked(this.q.path)
        if(!inside(path,checked(s.root||'/')))throw Error('目录超出站点范围')
        const site=siteKey(s),id=hash(site+path)
        if(this.roots().some(r=>r.site===site&&r.id!==id&&(inside(r.path,path)||inside(path,r.path))))
            throw Error('该目录与已有媒体库重叠，请先移除重叠目录')
        this.tx(()=>{
            this.run('INSERT INTO roots VALUES (?,?,?,?) ON CONFLICT(id) DO UPDATE SET stamp=excluded.stamp',id,site,path,crypto.randomUUID())
            const personal=this.q.kind!=='film'
            this.run('INSERT OR REPLACE INTO preferences VALUES (?,?,?)',id,+personal,Number(personal&&this.q.sync===true))
            this.run('DELETE FROM scanWarnings WHERE root=?',id)
            this.run('DELETE FROM series WHERE root=?',id)
            this.run('DELETE FROM queue WHERE root=?',id)
            this.run('INSERT INTO queue VALUES (?,?)',id,path)
        })
        return id
    }
    async readMeta(site,path,files,f,write) {
        const name=stem(f.name),find=a=>a.map(n=>files.find(x=>same(x.name,n)&&!x.is_dir)).find(Boolean)
        const personal=!!this.active.personal
        const sides=sidecars(files,f.name,personal)
        const {local,info}=sides
        const parent=p.dirname(path)
        const show=personal?undefined:find(['tvshow.nfo']) || (/^(?:season[ ._-]*\d+|s\d+|第\d+季)$/i.test(p.basename(path)) &&
            inside(parent,this.active.path) ? this.rows('SELECT data FROM series WHERE root=? AND path=? AND stamp=?',this.active.id,parent,this.active.stamp)
              .map(r=>JSON.parse(r.data))[0] : undefined)
        const subs=files.filter(x=>!x.is_dir&&/\.(srt|ass|ssa|vtt)$/i.test(x.name)&&x.name.toLowerCase().startsWith(name.toLowerCase()+'.')).map(x=>p.join(path,x.name))
        const full=p.join(path,f.name)
        const signature=hash(encode([personal,this.active.sync,sides.ambiguous])+encode([f,info,show,local].map(x=>x&&fingerprint(x)))+encode(subs))
        const old=this.rows('SELECT * FROM sources WHERE root=? AND path=?',this.active.id,full)[0]
        const prev=old&&JSON.parse(old.meta)
        const online=!personal&&!local&&!info&&!show&&this.q.token
        if(old?.signature===signature && (prev.manual||!online||prev.image) && (!(local||prev.image||prev.poster)||existsSync(prev.poster)))return {signature,m:prev}
        const text=async x=>{
            if(!x)return ''
            const resource=p.join(x.parent||path,x.name)
            if(!this.cache.has(resource))this.cache.set(resource,(await small(await stream(site,resource,null,AbortSignal.timeout(15000)),1048576)).toString())
            return this.cache.get(resource)
        }
        let m
        let retry=false
        try {m=personal?personalMeta(full,await text(info)):identify(full,await text(info),await text(show))}
        catch {retry=true;this.warnings.push('部分 NFO 无法读取');m=personal?personalMeta(full,''):identify(full)}
        if(prev?.manual&&!personal&&!info&&!show)m={...prev,poster:local?'':prev.poster}
        else if(online){
            const k=key(m)
            try {
                if(!this.cache.has(k)) {
                    this.cache.set(k,await tmdb(m,this.q.token))
                    await sleep(180)
                }
                const x=this.cache.get(k)
                m={...m,title:x.title,year:x.year,tmdb:x.tmdb,image:x.image||'',plot:m.plot||x.plot,rating:m.rating||x.rating}
            } catch(e){this.warnings.push(e.message);if(prev&&prev.type!=='personal')m=prev}
        }
        m.subs=subs.slice(0,32)
        m.size=f.size
        m.modified=f.modified||''
        if(local) {
            try {
                const dest=join(this.dir,hash(this.active.site+path+'/'+fingerprint(local))+p.extname(local.name).toLowerCase())
                if(!existsSync(dest)){
                    const b=await small(await stream(site,p.join(path,local.name),null,AbortSignal.timeout(15000)),8*1024*1024)
                    if(jpeg(b)||b.subarray(1,4).toString()==='PNG'||b.subarray(8,12).toString()==='WEBP')writeFileSync(dest,b)
                    else throw Error()
                }
                if(existsSync(dest))m.poster=dest
            }catch{retry=true;this.warnings.push('部分海报不可用')}
        }
        if(personal){
            const before=this.warnings.length
            await complete(this,site,full,f,m,sides,write)
            if(this.warnings.length!==before||this.active.sync&&(!info||!local))retry=true
        }else if(!local&&!info&&!show)await this.cover(m)
        return {signature:retry?'':signature,m}
    }
    async cover(m){
        if(!m.image||m.poster)return
        const dest=join(this.dir,hash(m.image)+'.jpg')
        try {
            if(!existsSync(dest)){
                const b=await small(await fetch('https://image.tmdb.org/t/p/w342'+m.image,{signal:AbortSignal.timeout(12000)}),6*1024*1024)
                if(!jpeg(b))throw Error()
                writeFileSync(dest,b)
            }
            m.poster=dest
        }catch{this.warnings.push('TMDB 海报下载失败')}
    }
    async scan(id){
        const root=this.active=this.roots().find(r=>r.id===id)
        if(!root)throw Error('站点不可用')
        const site=this.sites.get(root.site)
        const start=Date.now()
        for(let i=0;i<15;i++) {
            const dir=this.rows('SELECT path FROM queue WHERE root=? ORDER BY rowid LIMIT 1',id)[0]?.path
            if(!dir)break
            const {files,write}=await listing(site,dir,true)
            const children=files.filter(f=>f.is_dir)
            const show=files.find(f=>!f.is_dir&&same(f.name,'tvshow.nfo'))
            if(!root.personal&&show)this.run('INSERT OR REPLACE INTO series VALUES (?,?,?,?)',id,dir,root.stamp,
                encode({name:show.name,parent:dir,size:show.size,modified:show.modified}))
            for(const f of files.filter(f=>!f.is_dir&&video.test(f.name)&&(root.personal||!/^sample\b/i.test(f.name)))) {
                const path=p.join(dir,f.name)
                if(this.rows('SELECT 1 FROM sources WHERE root=? AND path=? AND stamp=?',id,path,root.stamp).length)continue
                const {signature,m}=await this.readMeta(site,dir,files,f,write)
                this.tx(()=>{
                    if(this.rows('SELECT stamp FROM roots WHERE id=?',id)[0]?.stamp!==root.stamp)throw Error('扫描任务已更新')
                    this.run(`INSERT INTO sources (id,root,path,stamp,signature,meta,added)
                        VALUES (?,?,?,?,?,?,?) ON CONFLICT(root,path) DO UPDATE SET
                        stamp=excluded.stamp,signature=excluded.signature,meta=excluded.meta`,
                        crypto.randomUUID(),id,path,root.stamp,signature,encode(m),Date.now())
                })
                if(Date.now()-start>4500)return
            }
            this.tx(()=>{
                if(this.rows('SELECT stamp FROM roots WHERE id=?',id)[0]?.stamp!==root.stamp)throw Error('扫描任务已更新')
                for(const f of children)this.run('INSERT OR IGNORE INTO queue VALUES (?,?)',id,p.join(dir,f.name))
                this.run('DELETE FROM queue WHERE root=? AND path=?',id,dir)
                if(!this.rows('SELECT 1 FROM queue WHERE root=? LIMIT 1',id).length)
                    this.run('DELETE FROM sources WHERE root=? AND stamp<>?',id,root.stamp)
            })
            if(Date.now()-start>3000)break
            await sleep(100)
        }
    }
}
