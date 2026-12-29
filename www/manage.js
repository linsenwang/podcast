const paths = {
  radio:'M2 10v4m4-8v12m4-16v20m4-17v14m4-10v6m4-5v4',
  back:'M19 12H5m6-6-6 6 6 6',
  sync:'M20 10a8 8 0 0 0-14-4L3 9m0-5v5h5m-4 5a8 8 0 0 0 14 4l3-3m0 5v-5h-5',
  feed:'M4 5a15 15 0 0 1 15 15M4 11a9 9 0 0 1 9 9M6 19a1 1 0 1 1-2 0 1 1 0 0 1 2 0',
  disk:'M3 14l3-10h12l3 10M3 14h18v6H3zM6 17h.1m3 0h.1',
  download:'M12 3v12m-5-5 5 5 5-5M4 15v5h16v-5',
  clock:'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v5l3 2',
  failed:'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v6m0 4v.1',
  done:'M4 13l5 5L20 6',pause:'M8 5v14M16 5v14',resume:'M6 4v16l13-8z',
  queue:'M4 6h16M4 12h13M4 18h9'
};
const icon=k=>`<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${paths[k]}"/></svg>`;
const text=(s,fallback='')=>typeof s==='string'?s:fallback;
const esc=s=>text(s).replace(/[&<>"']/g,x=>'&#'+x.charCodeAt(0)+';');
const num=n=>n.toLocaleString('zh-CN');
const size=n=>n>1073741824?(n/1073741824).toFixed(1)+' GiB':(n/1048576).toFixed(1)+' MiB';
const clock=new Intl.DateTimeFormat('zh-CN',{hour12:false,hour:'2-digit',minute:'2-digit',second:'2-digit'});
function time(s){
  if(typeof s!=='string'||s.startsWith('0001'))return '—';
  const timestamp=Date.parse(s);
  return Number.isFinite(timestamp)?clock.format(timestamp):'—';
}
const colors={checked:'green',unavailable:'orange',download:'blue',normalize:'violet',waiting:'violet',failed:'orange',done:'green'};
const names={checked:'已检查',unavailable:'抓取失败',download:'下载中',normalize:'均匀化中',waiting:'待均匀化',queued:'待下载',failed:'失败',done:'已完成'};
const platform={rss:'RSS',youtube:'YouTube',bilibili:'哔哩哔哩'};
// 来源图标使用本地 SVG，避免管理页请求第三方资源。
const sourceIcons={
  rss:'<circle cx="5" cy="19" r="2.3"/><path fill="none" stroke="currentColor" stroke-width="3" d="M3 11a10 10 0 0 1 10 10M3 4a17 17 0 0 1 17 17"/>',
  bilibili:'<path fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" d="m7 3 3 3m7-3-3 3M8 12v3m8-3v3"/><rect x="2" y="6.5" width="20" height="14" rx="4" fill="none" stroke="currentColor" stroke-width="2.6"/>',
  youtube:'<path fill-rule="evenodd" d="M12 4C2 4 1 4.6 1 12s1 8 11 8 11-.6 11-8S22 4 12 4ZM10 8.5v7l6-3.5z"/>'
};
function sourceIcon(provider){
  if(!Object.prototype.hasOwnProperty.call(sourceIcons,provider))return icon('radio');
  return `<svg class="${provider}" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">${sourceIcons[provider]}</svg>`;
}
const api=new URL('feeds/api/dashboard',document.baseURI);

// 老 WebKit 不一定支持 AbortSignal.timeout。计时覆盖完整的响应正文。
async function request(options,controller=new AbortController()){
  const timeout=setTimeout(()=>controller.abort(),12000);
  try{
    const response=await fetch(api,{...options,signal:controller.signal});
    if(!response.ok)throw Error('HTTP '+response.status);
    if(response.status===206||response.headers.has('Content-Range'))throw Error('响应数据不完整');
    return await response.json();
  }finally{clearTimeout(timeout)}
}

// 先验证整份清单，再替换上次成功的结果。部分服务版本省略空任务、错误明细、大小。
function dashboard(snapshot){
  const list=snapshot?.Channels;
  if(!Array.isArray(list))throw Error('订阅源列表格式有误');
  const ids=new Set();
  const count=value=>Number.isFinite(value)&&value>0?value:0;
  snapshot.Capacity=count(snapshot.Capacity);
  snapshot.Free=Math.min(snapshot.Capacity,count(snapshot.Free));
  for(const c of list){
    if(typeof c?.ID!=='string'||!c.ID.trim()||c.ID==='*'||ids.has(c.ID))throw Error('订阅源编号无效或重复');
    ids.add(c.ID);
    for(const field of ['Ready','Total','Pending','Failed','Size'])c[field]=count(c[field]);
    c.Provider=text(c.Provider,'其他');
    if(!Array.isArray(c.Errors))c.Errors=[];
  }
  for(const group of ['Tasks','Recent']){
    const jobs=snapshot[group];
    snapshot[group]=Array.isArray(jobs)?jobs.filter(t=>typeof t?.Stage==='string'):[];
  }
  for(const group of [list,snapshot.Tasks,snapshot.Recent]){
    for(const item of group)item.Title=text(item.Title,text(item.ID)).replace(/·/g,' ');
  }
  return snapshot;
}

export function mount(host,close,current=''){
  const root=host.attachShadow({mode:'open'});
  const $=s=>root.querySelector('#'+s);
  root.innerHTML=`<link rel="stylesheet" href="./manage.css">
  <header><div class="wrap flex">
    <button id="back" aria-label="返回播放">${icon('back')}<span class="wide">返回播放</span></button>
    <h1>订阅管理</h1><span id="connection">连接中</span>
    <button id="all" disabled>${icon('sync')}抓取全部</button>
  </div></header>
  <div class="wrap"><main>
  <p class="muted" id="stamp">正在读取任务</p>
  <p id="problem" role="alert" hidden></p>
  <div class="cards" id="cards"></div>
  <div class="grid">
    <section><div class="head"><h2>${icon('queue')}任务队列</h2><button id="pause" disabled>暂停历史补下载</button></div>
    <nav id="tabs" aria-label="任务类型"></nav><div id="jobs"></div></section>
    <section><div class="head"><h2>${icon('disk')}存储空间</h2></div><div id="disk" class="pad"></div></section>
  </div>
  <section id="sources"><div class="head"><h2>${icon('feed')}订阅源 <small id="matches"></small></h2>
  <div class="actions"><input type="search" id="query" aria-label="搜索订阅源" placeholder="搜索名称或 ID">
  <select id="filter" aria-label="筛选订阅源"><option value="">全部来源</option><option value="rss">RSS</option><option value="bilibili">哔哩哔哩</option><option value="youtube">YouTube</option><option value="failed">有失败</option><option value="busy">抓取中</option><option value="off">已停用</option></select></div></div>
  <div id="rows"></div></section>
  </main></div>
  <div id="notice" role="status" hidden></div>
  <dialog id="confirm"><h2 id="prompt"></h2><p id="detail"></p><div class="actions"><button id="cancel">取消</button><button id="yes">确认</button></div></dialog>`;
  let data,channels,tab='active',timer,flash,read,post,dead=false,ready=false,changed=false;
  function notify(text){
    clearTimeout(flash);$('notice').textContent=text;$('notice').hidden=false;
    flash=setTimeout(()=>$('notice').hidden=true,3400);
  }
  const content=new Map();
  function update(id,html){
    if(content.get(id)===html)return;
    content.set(id,html);
    $(id).innerHTML=html;
  }
  const unknown={};
  function state(id){
    const s=data.State?.[id];
    return typeof s?.Enabled==='boolean'&&typeof s.Busy==='boolean'?s:unknown;
  }
  const button=(id,label,action='refresh',disabled=false)=>`<button data-action="${action}" data-id="${esc(id)}" ${!ready||disabled?'disabled':''}>${label}</button>`;
  function render(){
    const list=data.Channels;
    const sum=k=>list.reduce((a,c)=>a+c[k],0);
    const enabled=list.filter(c=>state(c.ID).Enabled).length;
    const active=[],jobs=[];
    for(const task of data.Tasks){
      if(task.Stage==='download'||task.Stage==='normalize')active.push(task);
      else jobs.push(task);
    }
    const failed=list.filter(c=>c.Failed);
    const working=list.filter(c=>state(c.ID).Busy);
    $('stamp').textContent=`${time(data.Now)} 更新，每 5 秒自动刷新`;
    $('all').disabled=!ready||!enabled;
    $('pause').disabled=!ready||typeof data.Paused!=='boolean';
    const act=data.Paused?'resume':'pause';
    update('pause',icon(act)+(data.Paused?'恢复':'暂停')+'历史补下载');
    const cards=[
      ['feed','已启用订阅',enabled,`共 ${list.length} 个订阅源`],
      ['download','本地节目',num(sum('Ready')),size(sum('Size'))+' 音频'],
      ['radio','正在处理',active.length,`下载 ${active.filter(t=>t.Stage==='download').length}　均匀化 ${active.filter(t=>t.Stage==='normalize').length}`],
      ['clock','待处理',num(sum('Pending')),`另有 ${sum('Failed')} 集失败`]
    ];
    update('cards',cards.map(([i,label,n,sub])=>`<div class="stat"><span class="muted">${icon(i)}${label}</span><strong>${n}</strong><small>${sub}</small></div>`).join(''));
    const total=data.Capacity,free=data.Free,used=total-free,audio=sum('Size');
    const percent=total?100*used/total:0;
    const legend=(color,key,n)=>`<div class="flex legend"><span><i class="dot" style="color:var(--${color})"></i>${key}</span><b>${size(n)}</b></div>`;
    update('disk',total?`<div class="ring" style="background:conic-gradient(var(--blue) ${100*audio/total}%,var(--violet) 0 ${percent}%,var(--line) 0)"><div><b>${percent.toFixed(1)}%</b><small>已使用</small></div></div><div class="grow">${legend('blue','节目音频',audio)}${legend('violet','其他占用',Math.max(0,used-audio))}${legend('muted','可用空间',free)}</div>`:'暂时无法读取磁盘容量');
    const groups={active,queued:jobs,failed,recent:data.Recent||[]};
    update('tabs',Object.entries({active:'进行中',queued:'排队',failed:'失败源',recent:'最近'}).map(([k,label])=>`<button aria-pressed="${tab===k}" data-tab="${k}">${label} ${groups[k].length}</button>`).join(''));
    const now=Date.parse(text(data.Now));
    const job=t=>{
      const c=channels.get(t.Feed),s=Object.prototype.hasOwnProperty.call(names,t.Stage)?t.Stage:'other';
      const seconds=Math.max(0,Math.floor((now-Date.parse(text(t.Since)))/1000));
      const age=!Number.isFinite(seconds)?'—':seconds>=60?Math.floor(seconds/60)+' 分钟':seconds+' 秒';
      const bytes=Number.isFinite(t.Bytes)?Math.max(0,t.Bytes):0;
      const pct=Number.isFinite(t.Total)&&t.Total>0?Math.min(100,100*bytes/t.Total):null;
      const detail=tab==='recent'?time(t.Since):age+(bytes?'　'+size(bytes):'');
      return `<div class="line" style="--tone:var(--${colors[s]||'muted'})">
      <span class="mark">${icon(({checked:'done',unavailable:'failed',queued:'clock',waiting:'clock',normalize:'radio',other:'radio'})[s]||s)}</span>
      <div class="grow"><span class="name" title="${esc(t.Title)}">${esc(t.Title)}</span><span class="sub name">${esc(c?.Title||t.Feed)}　${detail}</span>
      ${pct===null?'':`<div class="track"><i style="width:${pct}%"></i></div>`}</div>
      <span class="tag">${names[s]||esc(t.Stage)}${pct===null?'':' '+Math.floor(pct)+'%'}</span></div>`;
    };
    const failure=c=>`<div class="line"><div class="grow"><b>${esc(c.Title)}（${c.Failed} 集失败）</b>${c.Errors.map(e=>`<span class="sub name" title="${esc(e)}">${esc(e)}</span>`).join('')}</div>${button(c.ID,state(c.ID).Busy?'处理中':'重试','retry',!state(c.ID).Enabled||state(c.ID).Busy)}</div>`;
    const hint={active:working.length?`${working.length} 个订阅源正在排队或检查更新`:'当前没有下载或均匀化任务',queued:'暂无排队任务',failed:'暂无失败节目',recent:'服务启动后暂无完成记录'};
    update('jobs',groups[tab].map(tab==='failed'?failure:job).join('')||`<div class="empty">${icon('done')}${hint[tab]}</div>`);
    renderRows();
  }
  function renderRows(){
    if(!data)return;
    const q=$('query').value.trim().toLowerCase(),f=$('filter').value;
    const list=data.Channels.filter(c=>(!q||(c.Title+' '+c.ID).toLowerCase().includes(q))&&(!f||f===c.Provider||({busy:state(c.ID).Busy,failed:c.Failed,off:state(c.ID).Enabled===false})[f]));
    list.sort((a,b)=>Number(b.ID===current)-Number(a.ID===current)||b.Pending-a.Pending);
    $('matches').textContent=list.length;
    const html=list.map(c=>{
      const s=state(c.ID),selected=current===c.ID;
      const busy=s.Busy,disabled=!s.Enabled;
      const status=s===unknown?'状态未知':disabled?'已停用':busy?'抓取中':'抓取';
      const rate=c.Total?Math.min(100,100*c.Ready/c.Total):0;
      return `<div class="line${selected?' current':''}"><span class="mark">${sourceIcon(c.Provider)}</span>
      <div class="grow"><span class="name">${esc(c.Title)}</span><span class="sub name">${esc(platform[c.Provider]||c.Provider)}　${esc(c.ID)}${selected?'　当前':''}${c.Failed?`　${c.Failed} 失败`:''}</span><span class="sub narrow">本地 ${c.Ready}　待处理 ${c.Pending}</span></div>
      <div class="count">${c.Ready} / ${c.Total} 集<div class="track" style="margin-top:6px"><i style="width:${rate}%"></i></div></div>
      <div class="when"><small>下次计划</small><br>${time(s.Next)}</div>
      ${button(c.ID,status,'refresh',busy||disabled)}</div>`;
    }).join('');
    update('rows',html||'<div class="empty">没有匹配的订阅源</div>');
  }
  function cancelRead(){
    clearTimeout(timer);
    read?.abort();
    read=null;
  }
  function disableActions(){
    if(!ready)return;
    ready=false;
    render();
  }
  async function load(){
    if(dead||post||read||document.hidden)return;
    clearTimeout(timer);
    if(!ready&&data)$('connection').textContent='正在刷新…';
    const controller=read=new AbortController();
    try{
      const snapshot=await request({cache:'no-store'},controller);
      if(controller!==read)return;
      data=dashboard(snapshot);
      channels=new Map(data.Channels.map(c=>[c.ID,c]));
      ready=true;
      render();
      $('connection').textContent='已连接';$('connection').style.color='';
      $('problem').hidden=true;
    }catch(e){
      if(controller!==read)return;
      disableActions();
      $('connection').textContent='连接中断';$('connection').style.color='var(--orange)';
      $('problem').textContent='无法更新管理数据，正在重连。'+e.message;$('problem').hidden=false;
    }finally{
      if(controller===read){read=null;timer=setTimeout(load,5000)}
    }
  }
  function send(Action,Feed){
    if(dead||!ready||post)return;
    if(Action==='pause'||Action==='resume'){
      if(data.Paused!==(Action==='resume'))return;
    }else if(Feed==='*'){
      if($('all').disabled)return;
    }else{
      const s=state(Feed);
      if(!channels.has(Feed)||!s.Enabled||s.Busy)return;
    }
    // 停掉旧轮询，直到提交后重新读到服务器状态之前都不能重复提交。
    cancelRead();
    disableActions();
    $('connection').textContent='正在提交…';
    post=request({method:'POST',headers:{'Content-Type':'application/json','X-Podcast-Action':'manage'},body:JSON.stringify({Action,Feed})})
      .then(({accepted})=>{
        if(Action==='refresh'||Action==='retry'){
          if(!Number.isSafeInteger(accepted)||accepted<0)throw Error('回执格式有误');
          if(accepted>0)changed=true;
        }
        if(!dead)notify(Action==='pause'?'已暂停新的历史下载，当前任务将继续':Action==='resume'?'已恢复，后续抓取会继续补下载':accepted?`${accepted} 个订阅源已加入${Action==='retry'?'重试':'抓取'}队列`:'订阅源正在处理或已停用');
      })
      .catch(e=>{if(!dead)notify('请求未确认，请检查任务状态。'+e.message)})
      .finally(()=>{post=null;load()});
  }
  function confirmAction(title,detail,action,id){
    $('prompt').textContent=title;$('detail').textContent=detail;
    $('yes').onclick=()=>{$('confirm').close();send(action,id)};
    $('confirm').showModal();
  }
  $('cancel').onclick=()=>$('confirm').close();
  $('all').onclick=()=>confirmAction('抓取全部订阅？','将请求所有已启用的上游订阅源。正在抓取的会跳过，频繁抓取可能触发源站限流。','refresh','*');
  $('pause').onclick=()=>data.Paused?send('resume'):confirmAction('暂停历史补下载？','本次服务运行期间暂停下载发布超过 48 小时的 RSS 节目。新节目和手动重试不受影响。','pause');
  $('query').oninput=$('filter').onchange=renderRows;
  root.addEventListener('click',e=>{
    const b=e.target.closest('button');
    if(!b||b.disabled)return;
    if(b.dataset.tab){tab=b.dataset.tab;render();$('jobs').scrollTop=0}
    if(b.dataset.action)send(b.dataset.action,b.dataset.id);
  });
  $('back').onclick=close;
  // 后台听播时不继续轮询。回到前台先读一次，避免按过期状态下发命令。
  function visibilityChanged(){
    if(document.hidden){cancelRead();disableActions()}
    else load();
  }
  document.addEventListener('visibilitychange',visibilityChanged);
  load();
  return ()=>{
    dead=true;
    document.removeEventListener('visibilitychange',visibilityChanged);
    cancelRead();
    clearTimeout(flash);
    // 已点击提交的动作只等待这一次结果。面板关闭后不再更新界面或启动轮询。
    return post?post.then(()=>changed):changed;
  };
}
