declare const React: typeof import('react');
declare const ReactDOM: typeof import('react-dom/client') & typeof import('react-dom');
type Entry = {path:string;name:string;is_dir:boolean;ext:string;size:number;modified:string;thumb_proxy?:string;has_nfo?:boolean;parent_path?:string};
type Op = 'open'|'inspect'|'rename'|'move'|'copy'|'delete'|'download'|'retry'|'hub';
type Pane = {
  items: Entry[]; selected: Set<string>; grid?:boolean; search?:boolean; loading?:boolean; error?:string;
  act:(op:Op,item?:Entry)=>void; select:(paths:Set<string>)=>void;
  icon:(item:Entry)=>{svg:string;color:string}; bytes:(size:number)=>string; date:(date:string)=>string;
  photo:(it:Entry)=>boolean; label:string;
  filter:string;order:string;kinds:string[][];sortLabels:Record<string,string>;
  arrange:(kind:string,order:string)=>void;
};
(() => {
  const {createElement:h,useState,useRef,useEffect} = React;
  const roots = new Map<Element,ReturnType<typeof ReactDOM.createRoot>>();
  function Explorer(p:Pane) {
    const [selected,setSelected] = useState(p.selected);
    const [menu,setMenu] = useState<{it:Entry;x:number;y:number;touch:boolean}|null>(null);
    const anchor=useRef(-1), press=useRef(0), suppress=useRef(0);
    const frame=useRef<HTMLDivElement>(null), popup=useRef<HTMLDialogElement>(null);
    const cancel=()=>window.clearTimeout(press.current);
    useEffect(()=>cancel,[]);
    useEffect(()=>{
      const clear=()=>setSelected(new Set<string>());
      const el=frame.current;
      el?.addEventListener('deselect',clear);
      return ()=>el?.removeEventListener('deselect',clear);
    },[]);
    function select(next:Set<string>){
      p.select(next);
      setSelected(next);
    }
    function mark(i:number,extend=false,toggle=false){
      const next=new Set<string>(toggle ? selected : []);
      const path=p.items[i].path;
      if(extend && anchor.current>=0) {
        for(let j=Math.min(anchor.current,i);j<=Math.max(anchor.current,i);j++)next.add(p.items[j].path);
      } else {
        if(next.has(path)) next.delete(path); else next.add(path);
        anchor.current=i;
      }
      select(next);
    }
    function openMenu(i:number,x:number,y:number,touch=false){
      cancel();
      if(touch)suppress.current=Date.now()+1200;
      const it=p.items[i];
      if(!selected.has(it.path)) mark(i);
      setMenu({it,x,y,touch});
    }
    React.useLayoutEffect(()=>{
      const d=popup.current;
      if(!d||!menu)return;
      d.showModal();
      if(!menu.touch) {
        d.style.left=Math.max(8,Math.min(menu.x,innerWidth-d.offsetWidth-10))+'px';
        d.style.top=Math.max(8,Math.min(menu.y,innerHeight-d.offsetHeight-10))+'px';
      }
      const close=()=>d.close();
      window.addEventListener('resize',close);
      return ()=>window.removeEventListener('resize',close);
    },[menu]);
    const all=()=>select(new Set(p.items.map(it=>it.path)));
    function key(e:React.KeyboardEvent<HTMLElement>,i:number){
      if(e.target!==e.currentTarget)return;
      const it=p.items[i];
      if(e.key==='Enter') p.act('open',it);
      else if(e.key===' ') mark(i,false,true);
      else if(e.key==='Escape') select(new Set());
      else if(e.key==='F2'){mark(i);p.act('rename',it)}
      else if((e.metaKey||e.ctrlKey)&&e.key.toLowerCase()==='a') all();
      else if(e.key==='ContextMenu'||(e.shiftKey&&e.key==='F10')){
        const r=e.currentTarget.getBoundingClientRect();openMenu(i,r.left+64,r.bottom);
      } else if(['ArrowUp','ArrowDown','ArrowRight','ArrowLeft'].includes(e.key)){
        const vertical=e.key==='ArrowUp'||e.key==='ArrowDown';
        const grid=e.currentTarget.parentElement;
        const step=p.grid&&vertical&&grid?getComputedStyle(grid).gridTemplateColumns.split(' ').length:1;
        const j=i+(['ArrowUp','ArrowLeft'].includes(e.key)?-step:step);
        if(p.items[j]){mark(j,e.shiftKey);frame.current?.querySelector<HTMLElement>('[data-fidx="'+j+'"]')?.focus()}
      } else return;
      e.preventDefault();
    }
    function row(it:Entry,i:number){
      const ic=p.icon(it), checked=selected.has(it.path);
      const stop=(e:React.MouseEvent)=>e.stopPropagation();
      const small=()=>matchMedia('(pointer:coarse), (max-width:639px)').matches;
      return h('div',{key:it.path,tabIndex:0,role:'group','aria-label':it.name,
        className:(p.grid?'file-card':'file-row')+' drive-item','data-fidx':i,'data-selected':checked,'data-folder':it.is_dir,
        onKeyDown:(e:React.KeyboardEvent<HTMLElement>)=>key(e,i),
        onContextMenu:(e:React.MouseEvent)=>{e.preventDefault();if(!popup.current?.open)openMenu(i,e.clientX,e.clientY,small())},
        onPointerDown:(e:React.PointerEvent)=>{
          cancel();suppress.current=0;
          if(e.pointerType==='mouse'||!e.isPrimary||(e.target as Element).closest('button,input,label'))return;
          const x=e.clientX,y=e.clientY;
          press.current=window.setTimeout(()=>{suppress.current=Date.now()+900;openMenu(i,x,y,true)},470);
          const el=e.currentTarget as HTMLElement;
          el.onpointermove=ev=>{if(Math.hypot(ev.clientX-x,ev.clientY-y)>10)cancel()};
        },onPointerUp:cancel,onPointerCancel:cancel,onPointerLeave:cancel,
        onClickCapture:(e:React.MouseEvent)=>{if(Date.now()<suppress.current){e.stopPropagation();e.preventDefault()}},
        onClick:(e:React.MouseEvent)=>{
          if(e.shiftKey||e.metaKey||e.ctrlKey)mark(i,e.shiftKey,e.metaKey||e.ctrlKey);
          else if(small() && selected.size)mark(i,false,true);
          else if(small()||p.photo(it)){if(e.detail<=1)p.act('open',it)}
          else mark(i);
        },
        onDoubleClick:(e:React.MouseEvent)=>{if(!small()&&!p.photo(it)&&!(e.target as Element).closest('button,label'))p.act('open',it)}
      },
      h('label',{className:'drive-check',onClick:stop},h('input',{type:'checkbox',className:'f-chk',checked,'aria-label':'选择 '+it.name,onChange:()=>mark(i,false,true)})),
      h('span',{className:'drive-thumb',style:{color:ic.color}},
        h('span',{dangerouslySetInnerHTML:{__html:ic.svg}}),
        it.thumb_proxy&&h('img',{src:it.thumb_proxy,loading:'lazy',alt:'',draggable:false,onError:(e:React.SyntheticEvent<HTMLImageElement>)=>{e.currentTarget.hidden=true}})),
      h('span',{className:'drive-name'},h('strong',{title:it.name},it.name),
        it.has_nfo&&h('span',{className:'pill pill-primary'},'NFO'),
        p.search&&h('small',null,it.parent_path)),
      h('small',{className:'drive-size'},it.is_dir?'文件夹':p.bytes(it.size)),
      !p.grid&&h('small',{className:'drive-date'},p.date(it.modified)),
      h('button',{type:'button',className:'f-inspect drive-icon',title:'显示详情','aria-label':'显示详情',onClick:(e:React.MouseEvent)=>{stop(e);p.act('inspect',it)}},'ⓘ'),
      h('button',{type:'button',className:'drive-more drive-icon','aria-label':'更多操作',onClick:(e:React.MouseEvent)=>{
        stop(e);const r=e.currentTarget.getBoundingClientRect();openMenu(i,r.left,r.bottom,small())
      }},'•••'));
    }
    function actions(){
      if(!menu)return null;
      const one=selected.size===1;
      const action=(op:Op,name:string)=>h('button',{type:'button','data-op':op,onClick:()=>{
        popup.current?.close();setMenu(null);p.act(op,menu.it)
      }},name);
      return h('dialog',{className:'drive-menu'+(menu.touch?' sheet':''),ref:popup,
        onPointerDownCapture:()=>{suppress.current=0},
        onClickCapture:ev=>{
          // Touch release can synthesize a backdrop click without another pointerdown.
          if(ev.detail>0 && Date.now()<suppress.current){ev.stopPropagation();ev.preventDefault()}
        },
        'aria-label':'文件操作',onClose:()=>setMenu(null),onClick:(e:React.MouseEvent)=>{if(e.target===e.currentTarget)popup.current?.close()},
        onKeyDown:(e:React.KeyboardEvent)=>{if(!['ArrowUp','ArrowDown'].includes(e.key))return;
          const buttons=Array.from(e.currentTarget.querySelectorAll('button'));
          const ix=buttons.indexOf(document.activeElement as HTMLButtonElement);
          buttons[(ix+buttons.length+(e.key==='ArrowDown'?1:-1))].focus();e.preventDefault()}
      },h('div',null,h('strong',null,one?menu.it.name:'已选择 '+selected.size+' 项'),
        one&&action('open',menu.it.is_dir?'打开文件夹':'打开'),one&&action('inspect','显示详情'),
        one&&(!menu.it.is_dir?action('download','下载'):action('hub','加入媒体库…')),
        h('hr'),one&&action('rename','重命名'),action('copy','复制到…'),action('move','移动到…'),
        h('hr'),action('delete','删除'),menu.touch&&h('button',{onClick:()=>popup.current?.close()},'取消')));
    }
    if(p.loading||p.error||(!p.items.length&&p.filter==='all'))return h('div',{className:'card empty-state',role:'status'},
      p.loading?'正在读取目录…':p.error||(p.search?'未找到匹配文件':'文件夹为空'),
      p.error&&h('button',{className:'btn',onClick:()=>p.act('retry')},'重试'));
    return h('div',{className:'drive-list',ref:frame,'aria-label':p.label},
      h('div',{className:'drive-head'},h('label',{className:'drive-check'},h('input',{type:'checkbox','aria-label':'全选',
        disabled:!p.items.length,checked:p.items.length>0&&selected.size===p.items.length,onChange:()=>selected.size===p.items.length?select(new Set()):all()})),
      h('div',{className:'drive-arrange'},
        h('select',{'aria-label':'按类型筛选',value:p.filter,onChange:(e:React.ChangeEvent<HTMLSelectElement>)=>p.arrange(e.target.value,p.order)},
          p.kinds.map(([key,label])=>h('option',{key,value:key},label))),
        h('select',{'aria-label':'排序方式',value:p.order,onChange:(e:React.ChangeEvent<HTMLSelectElement>)=>p.arrange(p.filter,e.target.value)},
          Object.entries(p.sortLabels).map(([key,label])=>h('option',{key,value:key},label)))),!p.grid&&h('span',{className:'drive-size'},'大小'),!p.grid&&h('span',{className:'drive-date'},'修改时间')),
      p.items.length?h('div',{className:p.grid?'drive-grid':''},p.items.map(row)):
        h('div',{className:'empty-state',role:'status'},'没有该类型的文件',
          h('button',{className:'btn btn-ghost',onClick:()=>p.arrange('all',p.order)},'显示全部')),actions());
  }
  function mount(el:Element,props:Pane){
    const root=ReactDOM.createRoot(el);roots.set(el,root);
    ReactDOM.flushSync(()=>root.render(h(Explorer,props)));
  }
  function dispose(){roots.forEach(r=>r.unmount());roots.clear()}
  Object.assign(window,{DriveUI:{mount,dispose}});
})();
