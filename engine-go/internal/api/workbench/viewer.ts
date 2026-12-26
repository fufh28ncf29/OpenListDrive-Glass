// React and Entry declarations live in files.ts.
(() => {
  const {createElement:h,useState,useRef}=React;
  type Gallery={rows:Entry[];start:number;url:(it:Entry)=>string;close:()=>void};
  function Viewer(p:Gallery) {
    const [idx,setIndex]=useState(p.start);
    const [status,setStatus]=useState('loading');
    const [fallback,setFallback]=useState(false);
    const [attempt,retry]=useState(0);
    const [zoom,setZoom]=useState(1);
    const [offset,pan]=useState([0,0]);
    const pointers=useRef(new Map<number,number[]>()).current;
    const gesture=useRef<number[]>([]);
    const dlg=useRef<HTMLDialogElement>(null);
    const row=p.rows[idx];
    const clamp=(n:number,min:number,max:number)=>Math.min(max,Math.max(min,n));
    React.useLayoutEffect(()=>{dlg.current?.showModal()},[]);
    function scale(n:number){setZoom(clamp(n,1,6));pan([0,0])}
    function go(delta:number){
      const next=idx+delta;
      if(!p.rows[next])return;
      setIndex(next);setFallback(false);setStatus('loading');scale(1);pointers.clear();retry(attempt+1);
    }
    function distance(){
      const [a,b]=Array.from(pointers.values());
      return Math.max(1,Math.hypot(a[0]-b[0],a[1]-b[1]));
    }
    function down(e:React.PointerEvent<HTMLDivElement>){
      e.currentTarget.setPointerCapture(e.pointerId);pointers.set(e.pointerId,[e.clientX,e.clientY]);
      gesture.current=[e.clientX,e.clientY,offset[0],offset[1],zoom,pointers.size===2?distance():0];
    }
    function move(e:React.PointerEvent<HTMLDivElement>){
      if(!pointers.has(e.pointerId))return;
      pointers.set(e.pointerId,[e.clientX,e.clientY]);
      const [x,y,a,b,z,d]=gesture.current;
      if(d&&pointers.size===2)scale(z*distance()/d);
      else if(!d&&zoom>1){
        const w=e.currentTarget.clientWidth*(zoom-1)/2,ht=e.currentTarget.clientHeight*(zoom-1)/2;
        pan([clamp(a+e.clientX-x,-w,w),clamp(b+e.clientY-y,-ht,ht)]);
      }
    }
    function up(e:React.PointerEvent<HTMLDivElement>){
      if(!pointers.delete(e.pointerId))return;
      const [x,y,,,z,d]=gesture.current;
      const dx=e.clientX-x;
      if(!d&&z===1&&Math.abs(dx)>55&&Math.abs(dx)>1.5*Math.abs(e.clientY-y))go(dx<0?1:-1);
    }
    function button(label:string,value:string,fn:()=>void,disabled=false){
      return h('button',{type:'button','aria-label':label,title:label,onClick:fn,disabled},value);
    }
    return h('dialog',{ref:dlg,className:'drive-viewer','aria-label':'图片预览',onClose:p.close,
      onKeyDown:(e:React.KeyboardEvent)=>{
        if(e.key==='ArrowRight')go(1);else if(e.key==='ArrowLeft')go(-1);
        else if(e.key==='+'||e.key==='=')scale(zoom*1.3);else if(e.key==='-')scale(zoom/1.3);else if(e.key==='0')scale(1);
      }},
      h('header',null,h('strong',null,row.name),h('small',null,(idx+1)+' / '+p.rows.length),button('关闭预览','×',()=>dlg.current?.close())),
      h('div',{className:'drive-canvas',onPointerDown:down,onPointerMove:move,onPointerUp:up,
        onPointerCancel:()=>pointers.clear(),onWheel:(e:React.WheelEvent)=>scale(zoom*(e.deltaY>0?.85:1.15)),onDoubleClick:()=>scale(zoom>1?1:2)},
        status!=='error'&&h('img',{key:attempt+'-'+fallback,alt:row.name,draggable:false,
          style:{transform:'translate('+offset[0]+'px,'+offset[1]+'px) scale('+zoom+')'},
          src:fallback?row.thumb_proxy:p.url(row),onLoad:()=>setStatus('ready'),
          onError:()=>{if(!fallback&&row.thumb_proxy)setFallback(true);else setStatus('error')}}),
        status!=='ready'&&h('div',{role:'status'},status==='loading'?'正在载入图片…':'图片加载失败或格式不受支持',
          status==='error'&&button('重试','重试',()=>go(0))),
        fallback&&status==='ready'&&h('small',null,'原图暂不可用，正在显示缩略图')),
      h('footer',null,button('上一张','‹',()=>go(-1),idx===0),button('缩小','−',()=>scale(zoom/1.3),zoom===1),
        button('适应窗口',zoom===1?'适应':Math.round(zoom*100)+'%',()=>scale(1)),button('放大','+',()=>scale(zoom*1.3),zoom>=6),
        button('下一张','›',()=>go(1),idx===p.rows.length-1)));
  }
  function pictures(rows:Entry[],item:Entry,url:Gallery['url']){
    const el=document.body.appendChild(document.createElement('div'));
    const root=ReactDOM.createRoot(el);
    const close=()=>{root.unmount();el.remove()};
    root.render(h(Viewer,{rows,start:rows.indexOf(item),url,close}));
  }
  Object.assign(window,{pictures});
})();
