import {posix as p} from 'node:path'
import {norm} from './match.mjs'

export function checked(path) {
    if(!path.startsWith('/') || /[\x00-\x1f\\]/.test(path) || path.split('/').some(part=>part==='.'||part==='..'))
        throw Error('无效的媒体目录')
    return p.resolve('/',path)
}
export const inside=(path,root)=>root==='/'||path===root||path.startsWith(root+'/')
export async function api(site,method,args,bytes,signal) {
    const headers={Authorization:site.token || ''}
    if(bytes) Object.assign(headers,{'File-Path':encodeURIComponent(checked(args.path)),'As-Task':'false','Content-Type':'application/octet-stream'})
    else headers['Content-Type']='application/json'
    const res=await fetch(new URL('/api/fs/'+method,site.url),{method:bytes?'PUT':'POST',headers,
        body:bytes||JSON.stringify(args),redirect:'error',signal:signal||AbortSignal.timeout(90000)})
    if(!res.ok) throw Error('OpenList HTTP '+res.status)
    const data=await res.json()
    if(data.code!==200) throw Error('OpenList '+method+' 失败，状态码 '+data.code+'。请检查连接、权限或路径')
    return data.data
}
export async function listing(site,path,refresh=false) {
    const files=[],seen=new Set()
    for(let page=1; ;page++) {
        const r=await api(site,'list',{path:checked(path),page,per_page:250,refresh:refresh&&page===1,password:''})
        if(!r || (!Array.isArray(r.content)&&r.total!==0)) throw Error('目录内容不完整')
        for(const f of r.content||[]) {
            if(!f.name||/[/\\\x00-\x1f]/.test(f.name)||['.','..'].includes(f.name)||seen.has(f.name))
                throw Error('目录分页重复或包含不安全文件名')
            seen.add(f.name)
            files.push(f)
        }
        if(files.length>=r.total || (r.total==null && r.content.length<250))return {files,write:r.write===true}
        if(!r.content?.length) throw Error('目录分页缺失，保留上次索引')
    }
}
// Let OpenList enforce driver policies. Never forward the site credential to a CDN.
// Drivers like Quark/UC/Baidu/115 require OpenList's internal Cookie/Referer/UA headers
// on download URLs (otherwise CDN responds HTTP 412/403); route those via /p/?force=1&d=1.
const needsProxy=provider=>/^(quark$|quarkoruc$|uc$|baidunetdisk|115)/i.test(provider||'')
export async function stream(site,path,range,signal,head=false) {
    const encoded=checked(path).split('/').map(encodeURIComponent).join('/')
    const siteOrigin=new URL(site.url).origin
    for(let retry=0;retry<2;retry++) {
        const info=await api(site,'get',{path:checked(path),password:'',refresh:!!retry},null,signal)
        const proxyTarget=new URL('/p'+encoded,site.url)
        proxyTarget.searchParams.set('force','1')
        proxyTarget.searchParams.set('d','1')
        if(info.sign)proxyTarget.searchParams.set('sign',info.sign)
        let target=proxyTarget
        if(!retry && info.raw_url && !needsProxy(info.provider)) {
            const raw=new URL(info.raw_url,site.url)
            target=raw
        }
        if(!['https:','http:'].includes(target.protocol)) throw Error('不支持的播放协议')
        const headers=range?{Range:range}:{}
        if(target.origin===siteOrigin && site.token) headers.Authorization=site.token
        const response=await fetch(target,{method:head?'HEAD':'GET',headers,signal})
        if(retry||![401,403,404,410,412].includes(response.status)) return response
        await response.body?.cancel()
    }
}
export async function small(res,max) {
    if(!res.ok||Number(res.headers.get('content-length'))>max) { await res.body?.cancel(); throw Error('附属文件不可用或过大') }
    let n=0,parts=[]
    for await(const chunk of res.body) {
        if((n+=chunk.length)>max)throw Error('超过大小限制')
        parts.push(chunk)
    }
    return Buffer.concat(parts)
}
export async function tmdb(m,key,override='') {
    if(!key)return m
    const route=async endpoint=>{
        const url=new URL('https://api.themoviedb.org/3/'+endpoint)
        url.searchParams.set('language','zh-CN')
        const headers={}
        if(key.includes('.'))headers.Authorization='Bearer '+key
        else url.searchParams.set('api_key',key)
        const res=await fetch(url,{headers,redirect:'error',signal:AbortSignal.timeout(10000)})
        if(!res.ok) throw Error('TMDB 请求失败 '+res.status)
        return res.json()
    }
    let data
    const id=override||m.tmdb
    if(id) {
        if(!/^\d+$/.test(id))throw Error('请输入数字 TMDB ID')
        data=await route(m.type+'/'+id)
    } else {
        const result=await route('search/'+m.type+'?query='+encodeURIComponent(m.title))
        const exact=result.results.filter(x=>[x.title,x.name,x.original_title,x.original_name].some(t=>t&&norm(t)===norm(m.title)) &&
            (!m.year||(x.release_date||x.first_air_date||'').startsWith(m.year)))
        if(exact.length!==1)return m
        data=exact[0]
    }
    return {...m,tmdb:String(data.id),title:data.title||data.name||m.title,
        year:(data.release_date||data.first_air_date||'').slice(0,4)||m.year,
        plot:(!override && m.plot)||data.overview||'',rating:data.vote_average?.toFixed(1)||'',
        image:/^\/[\w.-]+\.jpg$/.test(data.poster_path)?data.poster_path:''}
}
