import {Cinema} from './catalog.mjs'
let engine
try {
    const parts=[]
    for await(const chunk of process.stdin)parts.push(chunk)
    engine=new Cinema(JSON.parse(Buffer.concat(parts).toString()))
    process.stdout.write(JSON.stringify(await engine.execute()))
} catch(e) {
    process.stdout.write(JSON.stringify({error:e.message||'媒体服务出错'}))
} finally { engine?.db.close() }
