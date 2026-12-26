// Private, session-scoped control channel. Images travel over separate video and still channels.
ObjC.import('Foundation')
ObjC.import('AppKit')
ObjC.import('CoreGraphics')
const chrome=Application('com.google.Chrome')
const input=$.NSFileHandle.fileHandleWithStandardInput
const output=$.NSFileHandle.fileHandleWithStandardOutput
let slots=[],pid=0
function supported(w){
    return w.mode()==='normal' && !w.minimized() && w.visible() && w.resizable()
}
function windows(){
    return chrome.running() ? chrome.windows().filter(supported) : []
}
function same(a,b){return ['x','y','width','height'].every(k=>a[k]===b[k])}
function stack(){
    return ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0)))
        .filter(w=>w.kCGWindowLayer===0 && w.kCGWindowAlpha>0)
}
function matches(e,b){
    const r=e.kCGWindowBounds
    return e.kCGWindowOwnerPID===pid && r.X===b.x && r.Y===b.y && r.Width===b.width && r.Height===b.height
}
function restore(s){
    if(!s.applied) return
    const w=windows().find(w=>String(w.id())===s.id)
    if(w && same(w.bounds(),s.applied)) w.bounds=s.original
}
function release(){
    for(const s of slots) try{restore(s)}catch(e){}
    slots=[]
}
function move(s,b){
    if(!same(s.w.bounds(),b)) s.w.bounds=b
    s.applied=s.w.bounds()
}
function size(s,width,height){
    // Each stream gets the entire usable screen, independent of the other windows.
    const w=Math.min(2048,Math.max(540,width)),h=Math.min(slots.length===2?956:960,Math.max(340,height))
    move(s,{x:Math.floor((1920-w)/2),y:30+Math.floor((960-h)/2),width:w,height:h})
}
// Chrome may stop painting a tab that is completely occluded. Keep the
// smallest useful strip exposed when the virtual display has room.
function stagger(){
    if(slots.length!==2) return
    const a=slots[0].w.bounds(), b=slots[1].w.bounds()
    const dx=1920-Math.max(a.width,b.width),dy=960-Math.max(a.height,b.height)
    if(dx>=4){
        a.x=Math.floor((dx-4)/2)
        b.x=a.x+4+Math.max(0,a.width-b.width)
    } else if(dy>=4){
        a.y=30+Math.floor((dy-4)/2)
        b.y=a.y+4+Math.max(0,a.height-b.height)
    }
    move(slots[0],a);move(slots[1],b)
}
function focus(s){
    if(s.w.index()!==1) s.w.index=1
    chrome.activate()
    for(let i=0;i<12 && (!chrome.frontmost() || s.w.index()!==1);i++) delay(0.04)
}
// Chrome scripting IDs and WindowServer IDs are different. Bind only after
// a unique placement, then keep the same numeric window even at identical bounds.
function bind(s,index){
    focus(s)
    const b=s.original
    for(let n=0;n<4;n++){
        move(s,{x:24+index*43+n*9,y:48+index*17,width:Math.min(1700,b.width),height:Math.min(850,b.height)})
        delay(0.05)
        const rows=stack().filter(e=>matches(e,s.applied))
        if(rows.length===1 && s.w.index()===1 && String(s.w.id())===s.id){
            s.number=rows[0].kCGWindowNumber
            return
        }
    }
    throw Error('ambiguous')
}
function valid(s){
    if(!chrome.running() || String(s.w.id())!==s.id || s.w.minimized()) return false
    return true
}
function report(){
    const boxes=slots.map(s=>s.w.bounds())
    const rows=stack(),front=chrome.frontmost()
    const states=slots.map((s,i)=>{
        const box=boxes[i],k=rows.findIndex(e=>e.kCGWindowNumber===s.number && matches(e,box))
        if(k<0) throw Error('changed')
        const clear=!rows.slice(0,k).some(e=>{
            const r=e.kCGWindowBounds
            // macOS draws Chrome's three window controls on a separate layer.
            if(e.kCGWindowOwnerPID===pid && r.X===box.x+10 && r.Y===box.y+11 && r.Width===66 && r.Height===20) return false
            return r.X<box.x+box.width && r.X+r.Width>box.x && r.Y<box.y+box.height && r.Y+r.Height>box.y
        })
        return {id:s.id,number:s.number,pid,box,clear,focus:front && clear && s.w.index()===1}
    })
    return {states}
}
// Keep a geometry-only entry for every unsupported window. It can veto
// a preview without exposing a private window's title or identifier.
function previewWindows(items){
    const entries=[]
    let complete=true
    for(const w of chrome.windows()){
        let box
        try {box=w.bounds()} catch(e){complete=false;continue}
        if(!box || !['x','y','width','height'].every(k=>Number.isFinite(box[k]))){
            complete=false
            continue
        }
        const entry={box}
        entries.push(entry)
        try {
            if(!supported(w)) continue
            const id=w.id()
            if(id==null || !String(id)) continue
            if(items) items.push({id:String(id),title:w.name(),...box})
            const index=w.index()
            if(!Number.isInteger(index) || index<1) continue
            entry.id=String(id)
            entry.index=index
        } catch(e) { /* An incomplete entry excludes its entire group. */ }
    }
    return complete ? entries : null
}
// Chrome indices and WindowServer rows both run front to back. Match only
// complete groups with a one-to-one ordering, never by title or array index.
function previewGroup(box,entries,rows){
    const group=entries.filter(e=>same(e.box,box))
    const numbers=rows.filter(e=>matches(e,box)).map(e=>e.kCGWindowNumber)
    if(!group.length || group.length!==numbers.length || group.some(e=>!e.id) ||
       numbers.some(n=>!Number.isInteger(n) || n<=0) || new Set(numbers).size!==group.length ||
       new Set(group.map(e=>e.id)).size!==group.length ||
       new Set(group.map(e=>e.index)).size!==group.length) return null
    return group.sort((a,b)=>a.index-b.index).map((e,i)=>({id:e.id,index:e.index,number:numbers[i]}))
}
function listWindows(){
    const items=[]
    if(!chrome.running()) return {items}
    const first=previewWindows(items)
    if(!first || !items.length) return {items}
    try {
        const processID=()=>$.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.google.Chrome').firstObject.processIdentifier
        pid=processID()
        if(!Number.isInteger(pid) || pid<=0) return {items}
        const before=stack()
        const second=previewWindows()
        const after=stack()
        if(!second || processID()!==pid) return {items}
        for(const item of items){
            const a=previewGroup(item,first,before), b=previewGroup(item,second,after)
            if(!a || !b || a.length!==b.length ||
               !a.every((e,i)=>e.id===b[i].id && e.index===b[i].index && e.number===b[i].number)) continue
            const found=a.find(e=>e.id===item.id)
            if(found){item.number=found.number;item.pid=pid}
        }
    } catch(e) { /* A missing preview should not block window selection. */ }
    return {items}
}
function handle(q){
    if(q.op==='list'){
        release()
        return listWindows()
    }
    if(q.op==='release'){release();return {done:true}}
    if(q.op==='select'){
        const ws=windows()
        if(slots.length || ![1,2].includes(q.ids.length) || new Set(q.ids).size!==q.ids.length) return {error:'selection'}
        pid=$.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.google.Chrome').firstObject.processIdentifier
        slots=q.ids.map(id=>{
            const w=ws.find(w=>String(w.id())===id)
            if(!w) throw Error('gone')
            return {id,w,original:w.bounds()}
        })
        if(!slots.every(valid)) return {error:'gone'}
        for(let i=slots.length-1;i>=0;i--){
            const s=slots[i]
            bind(s,i)
            size(s,Math.min(s.original.width,q.width),Math.min(s.original.height,q.height))
        }
        if(new Set(slots.map(s=>s.number)).size!==slots.length) return {error:'duplicate'}
        stagger()
        delay(0.1)
    }
    if(!slots.length || !slots.every(valid)) return {error:'gone'}
    const i=slots.findIndex(s=>s.id===q.id)
    if(q.op==='drop' && i>=0 && slots.length===2){
        restore(slots[i]);slots.splice(i,1);focus(slots[0])
    }
    if(q.op==='pan' && i>=0 && Number.isInteger(q.x)){
        const s=slots[i],b=s.w.bounds()
        if(b.width>1920) move(s,{...b,x:Math.max(1920-b.width,Math.min(0,q.x))})
    }
    if(q.op==='focus' && i>=0) focus(slots[i])
    if(q.op==='size' && i>=0 && Number.isInteger(q.width) && Number.isInteger(q.height)){
        size(slots[i],q.width,q.height)
        stagger()
    }
    try{return report()}catch(e){delay(0.06);return report()}
}
let pending=''
try {
    while(true) {
        const data=input.availableData
        if(Number(data.length) === 0) break
        pending+=ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data,$.NSUTF8StringEncoding))
        while(pending.includes('\n')) {
            const n=pending.indexOf('\n')
            let result
            try {result=handle(JSON.parse(pending.slice(0,n)))}
            catch(e) {result={error:'automation'}}
            pending=pending.slice(n+1)
            output.writeData($(JSON.stringify(result)+'\n').dataUsingEncoding($.NSUTF8StringEncoding))
        }
    }
} finally {try{release()}catch(e){}}
