import { readFileSync } from 'node:fs'
import { posix as p } from 'node:path'
import { createHash } from 'node:crypto'
const rules = JSON.parse(readFileSync(new URL('rules.json', import.meta.url))).map(r => new RegExp(r.pattern,'i'))
export const hash = s => createHash('sha256').update(s).digest('hex')
export const video = /\.(mkv|mp4|m4v|avi|ts|mov|m2ts|webm|wmv|mpg|mpeg|flv|rmvb|mts|3gp|3g2|mxf)$/i
export const stem = s => p.basename(s,p.extname(s))
export const norm = s => s.toLowerCase().replace(/[\s._:·\-()（）]/g,'')
const clean = s => s.replace(/^\[[^\]]+\]\s*/,'').split(/(?:[ ._[(\-])(?:19\d{2}|20\d{2}|2160p|1080[pi]|720p|4k|uhd|blu.?ray|web.?dl|remux|x26[45]|hdr|hevc|tmdb)\b/i)[0].replace(/[._]+/g,' ').replace(/[\s\[(\-]+$/,'').trim()
export const field = (x,k) => {
    const text = x.match(new RegExp('<'+k+'(?:\\s[^>]*)?>([\\s\\S]*?)</'+k+'>','i'))?.[1] || ''
    return text.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g,'$1').replaceAll('&lt;','<').replaceAll('&gt;','>').replaceAll('&quot;','"').replaceAll('&apos;',"'").replaceAll('&amp;','&').trim()
}
export function identify(path,xml='',show='') {
    const file = stem(path), parent = p.basename(p.dirname(path))
    const series = parent.match(/^(?:S(?:eason)?[ ._-]*0*(\d{1,2})|第(\d+)季)(?:\D|$)/i)
    const folder = series ? p.basename(p.dirname(p.dirname(path))) : parent
    const se = file.match(/(?:^|[ ._\-\[])S(\d{1,2})[ ._-]*E(\d{1,4})|第(\d+)季[ ._-]*第?(\d+)集|(?:^|[ ._-])(\d{1,2})x(\d{1,3})\b/i)
    const ep = file.match(/^(?:E(?:P)?|第)?(\d{1,3})(?:集|话|$|[ ._-])/i) || file.match(/第(\d{1,4})[集话]/)
    const rule = rules.map(r=>r.exec(file)?.groups).find(Boolean)
    const year = file.match(/(?:^|[\s.(\[])(19\d\d|20\d\d)(?!\d)/)?.[1]
    const nfoMovie=/<movie[\s>]/i.test(xml)
    const episode = nfoMovie?0:Number(field(xml,'episode') || se?.[2] || se?.[4] || se?.[6] || (!year||series ? ep?.[1] : null) || (year?null:rule?.episode) || 0)
    const season = Number(field(xml,'season') || se?.[1] || se?.[3] || se?.[5] || series?.[1] || series?.[2] || 1)
    const tv = episode>0 || /<episodedetails/i.test(xml)
    const title = tv ? field(xml,'showtitle') || field(show,'title') || clean(se ? file.slice(0,se.index) : (rule?.episode ? rule.title : (ep?.index ? file.slice(0,ep.index) : ''))) || clean(folder)
                     : field(xml,'title') || clean(rule?.title||file)
    const n = tv ? show : xml
    const tmdb = field(n,'tmdbid') || n.match(/<uniqueid[^>]*type=["']tmdb["'][^>]*>(\d+)/i)?.[1] ||
        (tv?folder:file).match(/tmdb[-= ](\d+)/i)?.[1] || ''
    return {title:title||file, year:field(n,'year')||rule?.year||year||'', type:tv?'tv':'movie',
        episode,season,subtitle:tv?field(xml,'title'):'',tmdb, plot:field(xml,'plot')||field(n,'plot'),
        rating:field(n,'rating'), poster:'', manual:false}
}
export function key(m) {
    return m.type+':'+(m.tmdb ? 'tmdb-'+m.tmdb : norm(m.title)+':'+m.year)
}
export function label(m) {
    return m.type!=='tv'?'':`S${String(m.season).padStart(2,'0')}E${String(m.episode).padStart(2,'0')}`
}
const tagRaw=(name,xml)=>xml?'<'+name+'>'+xml+'</'+name+'>':''
export function nfo(m) {
    const tag=(k,v)=>v!=null&&v!==''?`<${k}>${String(v).replace(/[\x00-\x08\x0b\x0c\x0e-\x1f]/g,'').replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;')}</${k}>`:''
    if(m.type==='personal'){
        const video=tag('codec',m.codec)+tag('width',m.width)+tag('height',m.height)+tag('durationinseconds',m.seconds)+tag('framerate',m.fps)
        const audio=tag('codec',m.audio)+tag('channels',m.channels)
        return '<?xml version="1.0" encoding="utf-8"?>\n<movie>\n'+tag('title',m.title)+tag('plot',m.plot)+
            tag('year',m.year)+tag('premiered',m.date)+tag('recordedat',m.recorded)+
            '<fileinfo><streamdetails>'+tagRaw('video',video)+tagRaw('audio',audio)+'</streamdetails></fileinfo>\n</movie>\n'
    }
    const tv=m.type==='tv',root=tv?'episodedetails':'movie'
    return `<?xml version="1.0" encoding="utf-8"?>\n<${root}>`+
        tag('title',m.subtitle||m.title)+(tv?tag('showtitle',m.title)+tag('season',m.season)+tag('episode',m.episode):tag('tmdbid',m.tmdb))+
        tag('year',m.year)+tag('plot',m.plot)+tag('rating',m.rating)+`</${root}>\n`
}
export function preferredName(m,path) {
    const safe = (m.title+(m.year?' ('+m.year+')':'')+(label(m)?' '+label(m):''))
        .replace(/[<>:"/\\|?*\x00-\x1f]/g,' ').trim().replace(/[. ]+$/,'')
    if(!safe||safe.startsWith('.')||/^(aux|con|prn|nul|com\d|lpt\d)$/i.test(safe)||Buffer.byteLength(safe)>210) throw Error('目标名称无效或过长，请先纠正片名')
    return safe+p.extname(path)
}
