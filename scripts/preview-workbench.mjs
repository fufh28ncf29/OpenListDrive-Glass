// Use the real offline shell and file pane, with isolated read-only fixture data.
import {readFileSync,writeFileSync} from 'node:fs';
const read=name=>readFileSync(new URL('../engine-go/internal/api/'+name,import.meta.url),'utf8');
const js=['react.min','react-dom.min','files'].map(n=>read('workbench/'+n+'.js')).join('\n;');
function preview(){
  const rows=['家庭影像','旅行归档','工作文档','2026_川西航拍.mp4','云海.jpg','双城记.epub','海岸线.flac','照片索引.pdf','冬日.png'];
  window.fetch=async (url,init)=>{
    const path=JSON.parse(init?.body||'{}').path||'/';
    const items=(path==='/'?rows:rows.slice(3)).map((name,i)=>({
      name,path:(path==='/'?'':path)+'/'+name,ext:name.split('.').pop(),is_dir:!name.includes('.'),
      size:3870000*(i+1),modified:'2026-12-25T11:34:00Z',has_nfo:name.endsWith('mp4')
    }));
    const data=String(url).includes('/fs/list')?{items}:String(url).includes('/state')?{host:{}}:{ok:false,error:'交互预览不写入文件'};
    return new Response(JSON.stringify(data),{headers:{'Content-Type':'application/json'}});
  };
}
const html=read('app_ui.html').replace('<!--WORKBENCH-->',()=>'<style>'+read('workbench/files.css')+'</style><script>'+js+'\n;('+preview+')()</script>');
writeFileSync(process.argv[2]||'preview.html',html);
