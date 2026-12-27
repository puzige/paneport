// Private, session-scoped control channel. Images travel over separate video and still channels.
ObjC.import('Foundation')
ObjC.import('AppKit')
ObjC.import('CoreGraphics')
// Do not resolve the scripting dictionary on a native-only Mac. Avoid
// Apple Events entirely until the host asks and Chrome is already running.
let chrome=null
function running(){
    const apps=$.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.google.Chrome')
    if(Number(apps.count)===0 || !apps.firstObject || !(apps.firstObject.processIdentifier>0)) return false
    if(!chrome) chrome=Application('com.google.Chrome')
    return chrome.running()
}
const input=$.NSFileHandle.fileHandleWithStandardInput
const output=$.NSFileHandle.fileHandleWithStandardOutput
let slots=[],pid=0,confirmed=null,directInput=false
function processID(){
    return $.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.google.Chrome').firstObject.processIdentifier
}
function supported(w){
    return w.mode()==='normal' && !w.minimized() && w.visible() && w.resizable()
}
function windows(){
    return running() ? chrome.windows().filter(supported) : []
}
function same(a,b){return ['x','y','width','height'].every(k=>a[k]===b[k])}
function stack(includePanels=false){
    return ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0)))
        .filter(w=>(includePanels ? w.kCGWindowLayer>=0 : w.kCGWindowLayer===0) && w.kCGWindowAlpha>0)
}
function matches(e,b){
    const r=e.kCGWindowBounds
    return e.kCGWindowOwnerPID===pid && r.X===b.x && r.Y===b.y && r.Width===b.width && r.Height===b.height
}
function boundIndex(rows,s,box){
    const k=rows.findIndex(e=>e.kCGWindowLayer===0 && e.kCGWindowNumber===s.number && matches(e,box))
    if(k<0 || !directInput) return k
    const conflict=rows.some((e,i)=>i!==k && (e.kCGWindowNumber===s.number || (e.kCGWindowLayer===0 && matches(e,box))))
    return conflict ? -1 : k
}
function restore(s){
    if(!s.applied) return
    if(directInput && (processID()!==pid || boundIndex(stack(),s,s.applied)<0)) return
    const w=windows().find(w=>String(w.id())===s.id)
    if(w && same(w.bounds(),s.applied)) w.bounds=s.original
}
function release(){
    confirmed=null
    for(const s of slots) try{restore(s)}catch(e){}
    slots=[]
    pid=0
    directInput=false
}
function move(s,b){
    if(!same(s.w.bounds(),b)){
        if(directInput && !valid(s)) throw Error('changed')
        s.w.bounds=b
    } else if(directInput) return
    s.applied=s.w.bounds()
}
function size(s,width,height){
    // Each stream gets the entire usable screen, independent of the other windows.
    const w=Math.min(2048,Math.max(540,width)),h=Math.min(slots.length===2?956:960,Math.max(340,height))
    if(directInput){
        // Keep an occluded window in place whenever the mirror can fit it.
        const b=s.w.bounds(),dx=1920-w
        const x=Math.max(Math.min(0,dx),Math.min(Math.max(0,dx),b.x)),y=Math.max(0,Math.min(1080-h,b.y))
        return move(s,{x,y,width:w,height:h})
    }
    move(s,{x:Math.floor((1920-w)/2),y:30+Math.floor((960-h)/2),width:w,height:h})
}
// Chrome may stop painting a tab that is completely occluded. Keep the
// smallest useful strip exposed when the virtual display has room.
function stagger(){
    if(slots.length!==2) return
    const a=slots[0].w.bounds(), b=slots[1].w.bounds()
    if(directInput && !same(a,b)) return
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
// NSWindow.orderedIndex includes non-browser panels. Compare Chrome's
// browser roots against one another, including unselected and private
// windows. A popup never decides which browser owns keyboard focus.
function frontBrowser(){
    try {
        const roots=chrome.windows().filter(w=>w.minimized()!==true)
            .map(w=>({w,index:w.index()}))
        if(!roots.length || roots.some(r=>!Number.isInteger(r.index) || r.index<1)) return null
        roots.sort((a,b)=>a.index-b.index)
        if(roots.length>1 && roots[0].index===roots[1].index) return null
        const id=roots[0].w.id()
        return id==null ? null : String(id)
    } catch(e) { return null }
}
function focus(s){
    if(frontBrowser()!==s.id) s.w.index=1
    chrome.activate()
    for(let i=0;i<12 && (!chrome.frontmost() || frontBrowser()!==s.id);i++) delay(0.04)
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
        if(rows.length===1 && frontBrowser()===s.id && String(s.w.id())===s.id){
            s.number=rows[0].kCGWindowNumber
            return
        }
    }
    throw Error('ambiguous')
}
function valid(s){
    if(!running() || (directInput && processID()!==pid) || String(s.w.id())!==s.id) return false
    return directInput ? supported(s.w) : !s.w.minimized()
}
const screenBox={x:0,y:0,width:1920,height:1080}
function intersection(a,b){
    const x=Math.max(a.x,b.x),y=Math.max(a.y,b.y)
    const width=Math.min(a.x+a.width,b.x+b.width)-x,height=Math.min(a.y+a.height,b.y+b.height)-y
    return width>0 && height>0 ? {x,y,width,height} : null
}
// Submenus can abut another menu across a narrow separator. Require a
// positive overlap on the other axis, not just proximity to a corner.
function attached(a,b){
    const dx=Math.max(a.x,b.x)-Math.min(a.x+a.width,b.x+b.width)
    const dy=Math.max(a.y,b.y)-Math.min(a.y+a.height,b.y+b.height)
    return (dx<=2 && dy<0) || (dy<=2 && dx<0)
}
function subtract(areas,cut){
    return areas.flatMap(a=>{
        const i=intersection(a,cut)
        if(!i) return [a]
        const right=i.x+i.width,bottom=i.y+i.height
        return [
            {x:a.x,y:a.y,width:a.width,height:i.y-a.y},
            {x:a.x,y:bottom,width:a.width,height:a.y+a.height-bottom},
            {x:a.x,y:i.y,width:i.x-a.x,height:i.height},
            {x:right,y:i.y,width:a.x+a.width-right,height:i.height}
        ].filter(r=>r.width>0 && r.height>0)
    })
}
// Keep the panel's own size independent of fractional screen position.
// For obstructions round both edges outwards to protect partial pixels.
function popupBox(e){
    const r=e.kCGWindowBounds
    return {x:Math.round(r.X),y:Math.round(r.Y),width:Math.round(r.Width),height:Math.round(r.Height)}
}
function bounds(e){
    const r=e.kCGWindowBounds
    const x=Math.floor(r.X),y=Math.floor(r.Y)
    return {x,y,width:Math.ceil(r.X+r.Width)-x,height:Math.ceil(r.Y+r.Height)-y}
}
function controls(e,b){
    const r=e.kCGWindowBounds
    return e.kCGWindowLayer===0 && e.kCGWindowOwnerPID===pid &&
        r.X===b.x+10 && r.Y===b.y+11 && r.Width===66 && r.Height===20
}
// MonitorControl 4.4 marks its display shade ignoresMouseEvents. Only trust
// that specific surface from the signed running process, never a bundle name
// alone. This exemption affects hit testing, not the capture allowlist.
let verifiedShade=null
function monitorShade(e,app){
    if(e.kCGWindowOwnerName!=='MonitorControl' || e.kCGWindowLayer!==$.CGShieldingWindowLevel() ||
       !same(popupBox(e),screenBox) || app.processIdentifier!==e.kCGWindowOwnerPID ||
       (e.kCGWindowName && !/^Monitor Control Window Shade for Display [0-9]+$/.test(e.kCGWindowName))) return false
    const start=Number(app.launchDate.timeIntervalSince1970)
    if(!Number.isFinite(start) || start<=0) return false
    const key=[app.processIdentifier,start,e.kCGWindowNumber].join(':')
    if(verifiedShade===key) return true
    ObjC.import('Security')
    const code=Ref(),req=Ref()
    const rule='anchor apple generic and identifier "app.monitorcontrol.MonitorControl" and certificate leaf[subject.OU] = "299YSU96J7"'
    if($.SecCodeCopyGuestWithAttributes(null,$({pid:app.processIdentifier}),0,code)!==0 ||
       $.SecRequirementCreateWithString($(rule),0,req)!==0 ||
       $.SecCodeCheckValidity(code[0],0,req[0])!==0) return false
    verifiedShade=key
    return true
}
// The Dock and Screen Sharing can have display-sized backing windows.
// Keep actual Dock tiles, panels and all ordinary windows as obstacles.
function displayBacking(e){
    const layer=e.kCGWindowLayer
    if(![20,2147483628].includes(layer) || !same(bounds(e),screenBox)) return false
    try{
        const app=$.NSRunningApplication.runningApplicationWithProcessIdentifier(e.kCGWindowOwnerPID)
        const bundle=ObjC.unwrap(app.bundleIdentifier)
        if(bundle==='app.monitorcontrol.MonitorControl') return monitorShade(e,app)
        if(bundle) return layer===20 ? bundle==='com.apple.dock' : bundle.startsWith('com.apple.')
    }catch(e){}
    return layer===20 ? e.kCGWindowOwnerName==='Dock' :
        ['Window Server','WindowServer','screensharingd','ScreenSharingAgent'].includes(e.kCGWindowOwnerName)
}
function ahead(rows,k,box){
    return rows.slice(0,k).filter(e=>!controls(e,box) && !displayBacking(e))
}
// Read geometry only. Include hidden, unsupported and private Chrome windows
// in the veto set, never in the set of shareable surfaces.
function otherRoots(){
    const boxes=chrome.windows().map(w=>w.bounds())
    if(!boxes.length || boxes.some(b=>!b || !['x','y','width','height'].every(k=>Number.isFinite(b[k])))) return null
    return boxes
}
const menuLevels=[101,102,103,104]
function popupCandidate(e){
    const b=popupBox(e)
    return e.kCGWindowOwnerPID===pid && Number.isInteger(e.kCGWindowNumber) && e.kCGWindowNumber>0 &&
        !slots.some(s=>s.number===e.kCGWindowNumber) &&
        (menuLevels.includes(e.kCGWindowLayer) || [0,3,8,19,24,25,200].includes(e.kCGWindowLayer)) &&
        b.width>0 && b.width<=1920 && b.height>0 && b.height<=1080 && intersection(b,screenBox)
}
function classify(above,box,tracking){
    const popups=[],blocked=[]
    let candidates=above.filter(popupCandidate)
    if(candidates.length){
        // During native menu tracking Chrome may not service Apple Events. Only
        // accept menu layers or panels verified by the last ordinary poll.
        if(tracking){
            candidates=candidates.filter(e=>menuLevels.includes(e.kCGWindowLayer) ||
                confirmed.popups.some(p=>p.number===e.kCGWindowNumber && p.layer===e.kCGWindowLayer && same(p.box,popupBox(e))))
        } else {
            let roots
            try{roots=otherRoots()}catch(e){}
            if(!roots || !roots.some(b=>same(b,box)) || candidates.some(e=>roots.some(b=>matches(e,b)))) candidates=[]
        }
    }
    // A submenu may extend past the browser. Require an unbroken chain
    // back to this window, in WindowServer's back-to-front stacking order.
    for(let i=candidates.length-1;i>=0 && popups.length<4;i--){
        const e=candidates[i],b=popupBox(e)
        if(!intersection(box,b) && !popups.some(p=>attached(p.box,b))) continue
        if(above.filter(a=>a.kCGWindowNumber===e.kCGWindowNumber).length!==1) continue
        popups.unshift({number:e.kCGWindowNumber,box:b,layer:e.kCGWindowLayer})
    }
    const behind=[box],inFront=popups.slice(),parent=intersection(box,screenBox)
    let visible=parent ? [parent] : [],keyboard=true
    for(let i=above.length-1;i>=0;i--){
        const e=above[i],b=intersection(bounds(e),screenBox)
        if(inFront.length && inFront[inFront.length-1].number===e.kCGWindowNumber){
            behind.push(inFront.pop().box)
            continue
        }
        if(e.kCGWindowOwnerPID===pid || !(e.kCGWindowOwnerPID>0)) keyboard=false
        if(!b) continue
        for(const surface of behind){
            const clip=intersection(b,surface)
            if(!clip) continue
            // A panel above the obstacle is still clickable. A panel below
            // it must observe exactly the same exclusion as the browser.
            let pieces=[clip]
            for(const p of inFront) pieces=subtract(pieces,p.box)
            for(const piece of pieces){
                if(blocked.some(v=>same(v,piece))) continue
                blocked.push(piece)
                if(blocked.length>32) return {popups:[],blocked:parent?[parent]:[],keyboard:false}
                visible=subtract(visible,piece)
            }
        }
    }
    return {popups,blocked,keyboard:keyboard && visible.length>0}
}
function describe(rows,boxes,selected,tracking=false){
    const states=slots.map((s,i)=>{
        const box=boxes[i],k=boundIndex(rows,s,box)
        if(k<0) throw Error('changed')
        const above=ahead(rows,k,box),active=i===selected
        // Older peers only know the whole-window gate. Keep it conservative.
        const clear=!above.some(e=>intersection(bounds(e),box))
        const overlays=active ? classify(above,box,tracking) : {popups:[],blocked:[],keyboard:false}
        return {id:s.id,number:s.number,pid,box,clear,focus:active && clear,active,...overlays}
    })
    if(!tracking) confirmed=selected<0 ? null : {boxes,selected,popups:states[selected].popups}
    return {states}
}
function report(){
    const boxes=slots.map(s=>s.w.bounds())
    const front=chrome.frontmost() ? frontBrowser() : null
    const selected=front ? slots.findIndex(s=>s.id===front) : -1
    const rows=stack(true)
    if(directInput) verifyBindings(boxes,rows)
    return describe(rows,boxes,selected)
}
function menuReport(){
    const {boxes,selected}=confirmed
    const rows=stack(true),s=slots[selected],box=boxes[selected]
    const k=boundIndex(rows,s,box)
    if(k<0) return null
    const above=ahead(rows,k,box)
    if(!above.some(e=>menuLevels.includes(e.kCGWindowLayer) && popupCandidate(e))) return null
    const app=$.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.google.Chrome').firstObject
    if(!app.active || app.processIdentifier!==pid) return null
    // A new top-level window could own this menu. A stale index alone cannot
    // authorize a popup or redirect keys to a different Chrome window.
    if(above.some(e=>e.kCGWindowOwnerPID===pid && e.kCGWindowLayer===0 &&
        !confirmed.popups.some(p=>p.number===e.kCGWindowNumber && p.layer===0 && same(p.box,popupBox(e))))) return null
    return describe(rows,boxes,selected,true)
}
// Keep a geometry-only entry for every unsupported window. It can veto
// a preview without exposing a private window's title or identifier.
function previewWindows(items,boxes){
    const entries=[]
    let complete=true
    for(const w of chrome.windows()){
        let box
        try {box=w.bounds()} catch(e){complete=false;continue}
        if(!box || !['x','y','width','height'].every(k=>Number.isFinite(box[k]))){
            complete=false
            continue
        }
        if(boxes && !boxes.some(b=>same(b,box))) continue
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
       numbers.some(n=>!Number.isInteger(n) || n<=0 || rows.filter(e=>e.kCGWindowNumber===n).length!==1) ||
       new Set(group.map(e=>e.id)).size!==group.length ||
       new Set(group.map(e=>e.index)).size!==group.length) return null
    return group.sort((a,b)=>a.index-b.index).map((e,i)=>({id:e.id,index:e.index,number:numbers[i]}))
}
function stableGroups(first,boxes){
    const before=stack(),second=previewWindows(null,boxes),after=stack()
    if(!first || !second || processID()!==pid) throw Error('changed')
    return box=>{
        const a=previewGroup(box,first,before), b=previewGroup(box,second,after)
        if(!a || !b || a.length!==b.length ||
           !a.every((e,i)=>e.id===b[i].id && e.index===b[i].index && e.number===b[i].number)) return null
        return a
    }
}
// Only selected peers can be separated after a stable, one-to-one match.
// An unsupported or unselected root at the same bounds vetoes the binding.
function bindDirect(){
    const boxes=slots.map(s=>s.original)
    const groupFor=stableGroups(previewWindows(null,boxes),boxes)
    for(const s of slots){
        const group=groupFor(s.original),entry=group && group.find(e=>e.id===s.id)
        if(!entry || group.some(e=>!slots.some(slot=>slot.id===e.id))) throw Error('ambiguous')
        s.number=entry.number
    }
}
// AX input requires unique geometry as well as the original window number.
// Recheck live Chrome roots without reading titles or trusting a cached ID.
function verifyBindings(boxes,rows){
    const entries=previewWindows(null,boxes),roots=rows.filter(e=>e.kCGWindowLayer===0)
    if(!entries || processID()!==pid) throw Error('changed')
    slots.forEach((s,i)=>{
        const group=previewGroup(boxes[i],entries,roots)
        if(!group || group.length!==1 || group[0].id!==s.id || group[0].number!==s.number) throw Error('changed')
    })
}
function listWindows(){
    const items=[]
    if(!running()) return {items}
    const first=previewWindows(items)
    if(!first || !items.length) return {items}
    try {
        pid=processID()
        if(!Number.isInteger(pid) || pid<=0) return {items}
        const groupFor=stableGroups(first)
        for(const item of items){
            const group=groupFor(item),found=group && group.find(e=>e.id===item.id)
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
        const current=processID()
        if(!Number.isInteger(current) || current<=0 || (q.directInput===true && pid && current!==pid)) return {error:'gone'}
        pid=current
        directInput=q.directInput===true
        slots=q.ids.map(id=>{
            const w=ws.find(w=>String(w.id())===id)
            if(!w) throw Error('gone')
            return {id,w,original:w.bounds()}
        })
        if(!slots.every(valid)) return {error:'gone'}
        if(directInput) bindDirect()
        for(let i=slots.length-1;i>=0;i--){
            const s=slots[i]
            if(!directInput) bind(s,i)
            size(s,Math.min(s.original.width,q.width),Math.min(s.original.height,q.height))
        }
        if(new Set(slots.map(s=>s.number)).size!==slots.length) return {error:'duplicate'}
        stagger()
        delay(0.1)
    }
    if(confirmed && (q.op==='poll' ||
        (q.op==='focus' && slots[confirmed.selected].id===q.id))){
        const reply=menuReport()
        if(reply) return reply
    }
    confirmed=null
    if(!slots.length || !slots.every(valid)) return {error:'gone'}
    const i=slots.findIndex(s=>s.id===q.id)
    if(directInput && i>=0 && ['drop','size','pan'].includes(q.op)) verifyBindings(slots.map(s=>s.w.bounds()),stack())
    if(q.op==='drop' && i>=0 && slots.length===2){
        restore(slots[i]);slots.splice(i,1)
        if(!directInput) focus(slots[0])
    }
    if(q.op==='pan' && i>=0 && Number.isInteger(q.x)){
        const s=slots[i],b=s.w.bounds()
        if(b.width>1920) move(s,{...b,x:Math.max(1920-b.width,Math.min(0,q.x))})
    }
    if(q.op==='focus' && i>=0 && !directInput) focus(slots[i])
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
