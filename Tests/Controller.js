// Run from the repository root with node Tests/Controller.js.
// Exercise the real JXA controller with in-memory Chrome and WindowServer doubles.
'use strict'

const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')

const pid = 77
let front = 1
let activations = 0
let indexWrites = 0
let panelCount = 0
let moves = 0
const moved = []

function windowDouble(id, x) {
    let bounds = { x, y: 45, width: 900, height: 725 }
    return {
        id: () => id,
        name: () => 'Same title',
        mode: () => 'normal',
        visible: () => true,
        minimized: () => false,
        resizable: () => true,
        // JXA reads properties by calling them, but writes by assignment.
        get bounds() { return () => ({ ...bounds }) },
        set bounds(value) { moves++; moved.push(id); bounds = { ...value } },
        get index() { return () => ordered().findIndex(w => w.id() === id) + 1 + panelCount },
        set index(value) { indexWrites++; assert.equal(value, 1); front = id }
    }
}

const windows = [windowDouble(1, 30), windowDouble(2, 360), windowDouble(3, 360), windowDouble(4, 700)]
const chrome = {
    running: () => true,
    windows: () => windows,
    activate() { activations++ },
    frontmost: () => true
}

function ordered() {
    return windows.slice().sort((a, b) => Number(b.id() === front) - Number(a.id() === front))
}

function stack() {
    return ordered().map(w => {
        const { x, y, width, height } = w.bounds()
        return {
            kCGWindowOwnerPID: pid,
            kCGWindowNumber: 100 + w.id(),
            kCGWindowLayer: 0,
            kCGWindowAlpha: 1,
            kCGWindowBounds: { X: x, Y: y, Width: width, Height: height }
        }
    })
}

const bridge = Object.assign(value=>value, {
    // Immediate EOF lets the command loop exit before the tests call handle().
    NSFileHandle: { fileHandleWithStandardInput: { availableData: { length: 0 } } },
    NSRunningApplication: {
        runningApplicationsWithBundleIdentifier: () => ({ firstObject: { processIdentifier: pid, active: chrome.frontmost() } }),
        runningApplicationWithProcessIdentifier: id => ({bundleIdentifier: id===501 ? 'com.apple.dock' : null})
    },
    CGWindowListCopyWindowInfo: stack
})
const context = vm.createContext({
    Application: () => chrome,
    ObjC: { import() {}, unwrap: v => v, deepUnwrap: v => v, castRefToObject: v => v },
    $: bridge, Ref:()=>[],
    delay() {}
})
const script = 'Resources/Chrome.js'
vm.runInContext(fs.readFileSync(script, 'utf8'), context, { filename: script, timeout: 1000 })
function send(command) {
    return JSON.parse(JSON.stringify(context.handle(command)))
}

// A native-only VM must not try to resolve or launch Chrome.
const realApplications = bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = () => ({firstObject:null})
const noChrome = vm.createContext({
    Application: () => assert.fail('Unexpected Chrome resolution'), ObjC: context.ObjC, $: bridge
})
vm.runInContext(fs.readFileSync(script, 'utf8'), noChrome, {filename:script,timeout:1000})
assert.equal(noChrome.handle({op:'list'}).items.length, 0)
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = realApplications

// Two windows have the same bounds and title. Changing the front window
// reorders both stacks while chrome.windows() stays in creation order.
const original = windows.map(w => w.bounds())
const list = () => send({ op: 'list' }).items
assert.deepEqual(list().map(w => [w.number, w.pid]), [
    [101, pid], [102, pid], [103, pid], [104, pid]
])
front = 3
assert.deepEqual(list().map(w => w.number), [101, 102, 103, 104])
front = 1

// If the group includes a hidden, unsupported or private Chrome window,
// suppress its peers' previews even if CG happens to omit that window.
const pair = () => list().filter(w => w.id === '2' || w.id === '3')
function noPair() {
    const group = pair()
    assert.equal(group.length, 2)
    assert.ok(group.every(w => w.number === undefined && w.pid === undefined))
}
let forbiddenReads = 0
for (const property of ['mode', 'visible', 'resizable', 'minimized']) {
    const extra = windowDouble(5, 360)
    extra[property] = () => property === 'mode' ? 'incognito' : property === 'minimized'
    extra.name = () => { forbiddenReads++; return 'private' }
    windows.push(extra)
    bridge.CGWindowListCopyWindowInfo = () => stack().filter(row => row.kCGWindowNumber !== 105)
    noPair()
    windows.pop()
}
assert.equal(forbiddenReads, 0)
bridge.CGWindowListCopyWindowInfo = () => stack().filter(row => row.kCGWindowNumber !== 103)
noPair()
bridge.CGWindowListCopyWindowInfo = () => [...stack(), { ...stack()[1], kCGWindowNumber: 500 }]
noPair()
bridge.CGWindowListCopyWindowInfo = () => stack().map(row =>
    row.kCGWindowNumber === 103 ? { ...row, kCGWindowNumber: 102 } : row)
noPair()
bridge.CGWindowListCopyWindowInfo = stack
const secondWindow = windows[1]
windows[1] = { ...secondWindow, index: () => 3 }
noPair()
windows[1] = { ...secondWindow, index: () => { throw new Error('No index') } }
noPair()
windows[1] = secondWindow

// Simulate a change between reads on either side of the binding.
let snapshots = 0
bridge.CGWindowListCopyWindowInfo = () => {
    const rows = stack()
    if (++snapshots === 2) [rows[1], rows[2]] = [rows[2], rows[1]]
    return rows
}
noPair()
assert.equal(snapshots, 2)
bridge.CGWindowListCopyWindowInfo = stack
const stableStack = stack()
for (const replacement of [{ id: () => 99 }, { index: () => 5 },
                           { bounds: () => ({ ...original[1], x: 361 }) }]) {
    const changed = { ...secondWindow, ...replacement }
    bridge.CGWindowListCopyWindowInfo = () => {
        windows[1] = changed
        return stableStack
    }
    noPair()
    windows[1] = secondWindow
}
bridge.CGWindowListCopyWindowInfo = stack
assert.deepEqual(pair().map(w => w.number), [102, 103])
bridge.CGWindowListCopyWindowInfo = () => [...stack(), { ...stack()[0], kCGWindowNumber: 500 }]
assert.equal(list()[0].number, undefined)
bridge.CGWindowListCopyWindowInfo = () => stack().map(row => ({ ...row, kCGWindowOwnerPID: pid + 1 }))
assert.ok(list().every(w => w.number === undefined))
bridge.CGWindowListCopyWindowInfo = () => { throw new Error('No window metadata') }
assert.deepEqual(list().map(w => w.id), ['1', '2', '3', '4'])
assert.ok(list().every(w => w.number === undefined))
bridge.CGWindowListCopyWindowInfo = stack
assert.equal(activations, 0)
assert.equal(moves, 0)

// A direct session must never raise Chrome, including when a peer still
// sends focus. Distinct windows keep their positions under complete cover.
const direct = ids => send({ op: 'select', directInput: true, ids, width: 1920, height: 960 })
const release = () => send({ op: 'release' })
const legacyFocus = context.focus
context.focus = () => assert.fail('focus in direct mode')
chrome.frontmost = () => false
bridge.CGWindowListCopyWindowInfo = () => [row(501, 0, 0, 0, 1920, 1080, pid + 1), ...stack()]
const covered = direct(['1', '4']).states
assert.deepEqual(covered.map(s => [s.number, s.box]), [[101, original[0]], [104, original[3]]])
assert.ok(covered.every(s => !s.clear && !s.focus && !s.active && !s.keyboard && !s.popups.length))
assert.deepEqual(send({ op: 'focus', id: '4' }).states, covered)
assert.deepEqual(send({ op: 'poll' }).states, covered)
assert.equal(moves, 0)
assert.equal(send({ op: 'size', id: '4', width: 2048, height: 920 }).states[1].box.width, 2048)
assert.equal(send({ op: 'pan', id: '4', x: -98 }).states[1].box.x, -98)
assert.deepEqual(send({ op: 'drop', id: '4' }).states, [covered[0]])
release()
assert.deepEqual(moved, [4, 4, 4])
assert.deepEqual(windows.map(w => w.bounds()), original)
bridge.CGWindowListCopyWindowInfo = stack
chrome.frontmost = () => true

// Equal rectangles can be separated only if both roots are selected and
// both snapshots agree, even when scripting and stacking order differ.
front = 3
assert.throws(() => direct(['2']), /ambiguous/)
release()
snapshots = 0
bridge.CGWindowListCopyWindowInfo = () => {
    const rows = stack()
    if (++snapshots === 2) [rows[0], rows[2]] = [rows[2], rows[0]]
    return rows
}
assert.throws(() => direct(['2', '3']), /ambiguous/)
release()
bridge.CGWindowListCopyWindowInfo = () => stack().map(e =>
    e.kCGWindowNumber === 104 ? { ...e, kCGWindowNumber: 102 } : e)
assert.throws(() => direct(['2', '3']), /ambiguous/)
release()
bridge.CGWindowListCopyWindowInfo = stack
assert.deepEqual(moved, [4, 4, 4])
const split = direct(['2', '3']).states
assert.deepEqual(split.map(s => [s.number, s.active]), [[102, false], [103, true]])
assert.equal(Math.abs(split[0].box.x - split[1].box.x), 4)
assert.deepEqual(send({ op: 'focus', id: '2' }).states, split)
assert.equal(send({ op: 'drop', id: '3' }).states[0].active, false)
release()
assert.equal(front, 3)
assert.ok(moved.slice(3).every(id => id === 2 || id === 3))
assert.deepEqual(windows.map(w => w.bounds()), original)

// A larger Chrome root can completely cover the selected window. An
// exact geometry collision, including a private or hidden root, vetoes it.
const cover = windowDouble(5, 0)
cover.bounds = { x: 0, y: 0, width: 1920, height: 1080 }
cover.name = () => { forbiddenReads++; return 'private' }
windows.push(cover)
front = 5
const beforeCover = moves
const behind = direct(['1']).states[0]
assert.deepEqual([behind.box, behind.clear, behind.active], [original[0], false, false])
assert.equal(moves, beforeCover)
cover.mode = () => 'incognito'
cover.bounds = original[0]
bridge.CGWindowListCopyWindowInfo = () => stack().filter(e => e.kCGWindowNumber !== 105)
assert.throws(() => send({ op: 'poll' }), /changed/)
release()
assert.throws(() => direct(['1']), /ambiguous/)
release()
assert.equal(forbiddenReads, 0)
windows.pop()
front = 1
bridge.CGWindowListCopyWindowInfo = stack

// Neither stale scripting references nor a reused box authorize a new
// target. Verify identity again before resizing and before restoration.
direct(['4'])
const target = windows[3]
for (const property of ['mode', 'visible', 'minimized', 'resizable']) {
    const saved = target[property]
    target[property] = () => property === 'mode' ? 'incognito' : property === 'minimized'
    assert.deepEqual(send({ op: 'poll' }), { error: 'gone' })
    target[property] = saved
}
windows[3] = { ...target, mode: () => 'incognito' }
assert.throws(() => send({ op: 'poll' }), /changed/)
windows[3] = target
for (const change of [{ kCGWindowOwnerPID: pid + 1 }, { kCGWindowNumber: 500 }, { kCGWindowLayer: 3 }]) {
    bridge.CGWindowListCopyWindowInfo = () => stack().map(e => e.kCGWindowNumber === 104 ? { ...e, ...change } : e)
    assert.throws(() => send({ op: 'poll' }), /changed/)
    assert.throws(() => send({ op: 'size', id: '4', width: 800, height: 600 }), /changed/)
}
bridge.CGWindowListCopyWindowInfo = stack
const resized = send({ op: 'size', id: '4', width: 800, height: 600 }).states[0].box
const lookupChrome = bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = () => ({ firstObject: { processIdentifier: pid + 1 } })
assert.deepEqual(send({ op: 'poll' }), { error: 'gone' })
release()
assert.deepEqual(target.bounds(), resized)
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = lookupChrome
target.bounds = original[3]
list()
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = () => ({ firstObject: { processIdentifier: pid + 1 } })
bridge.CGWindowListCopyWindowInfo = () => stack().map(e => ({ ...e, kCGWindowOwnerPID: pid + 1 }))
assert.deepEqual(direct(['4']), { error: 'gone' })
bridge.NSRunningApplication.runningApplicationsWithBundleIdentifier = lookupChrome
bridge.CGWindowListCopyWindowInfo = stack
release()
assert.equal(activations, 0)
assert.equal(indexWrites, 0)
context.focus = legacyFocus

// Selection can move the chosen pair to disambiguate it. The bound IDs
// must remain stable when the two windows overlap and change focus.
const select = ids => send({ op: 'select', ids, width: 900, height: 725 })
assert.equal(select(['2', '2']).error, 'selection')
assert.equal(select(['1', '2', '3']).error, 'selection')
let states = select(['2', '3']).states
assert.deepEqual(states.map(s => [s.id, s.number, s.focus]), [['2', 102, true], ['3', 103, false]])
assert.equal(Math.abs(states[0].box.x - states[1].box.x), 4)
states = send({ op: 'focus', id: '3' }).states
assert.deepEqual(states.map(s => [s.number, s.focus]), [[102, false], [103, true]])
states = send({ op: 'size', id: '2', width: 1170, height: 890 }).states
assert.deepEqual(states.map(s => [s.box.width, s.box.height]), [[1170, 890], [900, 725]])

// Releasing a mirror restores only geometry still owned by this session.
states = send({ op: 'drop', id: '2' }).states
assert.deepEqual(windows[1].bounds(), original[1])
assert.deepEqual(states.map(s => [s.id, s.focus]), [['3', true]])
const manual = { ...original[2], x: 720 }
windows[2].bounds = manual
list()
assert.deepEqual(windows.map(w => w.bounds()), [original[0], original[1], manual, original[3]])
select(['1'])
assert.deepEqual(send({ op: 'release' }), { done: true })
assert.deepEqual(windows[0].bounds(), original[0])

// A tab hover card is a layer-zero Chrome window, but not a browser window.
// Verify that showing it does not lock the whole input surface.
function row(number,layer,X,Y,Width,Height,owner=pid) {
    return { kCGWindowNumber:number, kCGWindowLayer:layer, kCGWindowOwnerPID:owner,
        kCGWindowAlpha:1, kCGWindowBounds:{X,Y,Width,Height} }
}
const overlays = []
const poll = () => send({op:'poll'}).states[0]
bridge.CGWindowListCopyWindowInfo = () => [...overlays,...stack()]
windows[0].bounds = {x:0,y:38,width:1920,height:944}
send({op:'select',ids:['1'],width:1920,height:944})
overlays.push({...row(997,2147483628,0,0,1920,1080,500),kCGWindowOwnerName:'Window Server'},
              row(998,20,0,0,1920,1080,501),
              row(999,0,10,49,66,20))
assert.equal(poll().clear,true)
assert.equal(poll().keyboard,true)
for (const level of [0,20,2147483628]) {
    overlays.unshift(row(400,level,0,0,1920,1080,300))
    assert.deepEqual(poll().blocked,[windows[0].bounds()])
    assert.equal(poll().keyboard,false)
    overlays.shift()
}
// The dimming overlay has the dimensions of the entire virtual display.
// Only the signed utility's precise shade can be excluded. A real menu or
// look-alike remains an obstacle and cannot receive a popup capture grant.
const lookupApp = bridge.NSRunningApplication.runningApplicationWithProcessIdentifier
let launch = 124, signature = -1, checks = 0
bridge.NSRunningApplication.runningApplicationWithProcessIdentifier = id => id===505 ?
    {bundleIdentifier:'app.monitorcontrol.MonitorControl',processIdentifier:id,
     launchDate:{timeIntervalSince1970:launch}} : lookupApp(id)
bridge.CGShieldingWindowLevel = () => 2147483628
bridge.SecCodeCopyGuestWithAttributes = (_,attrs) => attrs.pid===505 ? 0 : -1
bridge.SecRequirementCreateWithString = rule => rule.includes('299YSU96J7') ? 0 : -1
bridge.SecCodeCheckValidity = () => {checks++;return signature}
const shade = {...row(1001,2147483628,0,0,1920,1080,505),kCGWindowOwnerName:'MonitorControl'}
overlays.unshift(shade)
assert.equal(poll().keyboard,false)
signature=0
const failedChecks=checks
assert.deepEqual(poll().blocked,[])
assert.equal(poll().keyboard,true)
assert.equal(checks,failedChecks+1)
overlays.unshift(row(1002,0,397,73,270,100))
assert.deepEqual(poll().popups.map(p=>p.number),[1002])
assert.deepEqual(poll().blocked,[])
overlays.shift()
for (const changed of [{kCGWindowLayer:101},{kCGWindowOwnerName:'Other'},
    {kCGWindowName:'Preferences'},{kCGWindowBounds:{X:1,Y:0,Width:1919,Height:1080}}]) {
    overlays[0]={...shade,...changed}
    assert.equal(poll().blocked.length,1)
    assert.deepEqual(poll().popups,[])
}
overlays[0]=shade
launch++
signature=-1
assert.equal(poll().keyboard,false)
assert.ok(checks>failedChecks+1)
overlays.shift()
bridge.NSRunningApplication.runningApplicationWithProcessIdentifier=lookupApp
overlays.unshift(row(401,0,0,0,960,1080,300),row(402,0,960,0,960,1080,301))
assert.equal(poll().keyboard,false)
overlays.splice(0,2)
for(let n=0;n<33;n++) overlays.unshift(row(500+n,0,n*20,100,10,10,300))
assert.deepEqual(poll().blocked,[windows[0].bounds()])
assert.equal(poll().keyboard,false)
overlays.splice(0,33)
// A link status bubble and its tooltip can sort ahead of the first
// browser in NSWindow.orderedIndex. Only the verified front root is active.
overlays.unshift(row(205,0,-1,961,220,22))
panelCount=1
assert.equal(poll().active,true)
overlays.unshift(row(204,103,393,702,56,20))
panelCount=2
const linkHover=poll()
assert.equal(linkHover.active,true)
assert.equal(linkHover.keyboard,true)
overlays.unshift(row(440,0,4,250,60,50,300))
assert.deepEqual(poll().blocked,[{x:4,y:250,width:60,height:50}])
overlays.shift()
assert.deepEqual(linkHover.popups.map(p=>p.number),[204,205])
assert.equal(send({op:'focus',id:'1'}).states[0].active,true)
overlays.shift()
panelCount=1
assert.deepEqual(poll().popups.map(p=>p.number),[205])
overlays.unshift(row(204,103,393,702,56,20))
panelCount=2
front=2
assert.equal(poll().active,false)
front=1
chrome.frontmost=()=>false
assert.equal(poll().active,false)
chrome.frontmost=()=>true
overlays.splice(0,2)
// A gap in window numbers after a panel disappears does not change focus.
assert.equal(poll().active,true)
overlays.unshift(row(206,0,393,702,56,20,300))
assert.deepEqual(poll().blocked,[{x:393,y:702,width:56,height:20}])
assert.deepEqual(poll().popups,[])
overlays.shift()
// A front private browser can be outside the shared selection. Ties,
// unknown order and inconsistent process state must never pick a target.
const orderedSecond = windows[1]
const savedRows=stack()
bridge.CGWindowListCopyWindowInfo=()=>savedRows
for(const otherIndex of [1,3,0,undefined]){
    windows[1]={...orderedSecond,mode:()=> 'incognito',index:()=>otherIndex}
    assert.equal(poll().active,false)
}
// A minimized browser cannot receive a mouse-down and may have no
// ordering at all. An unknown index on a visible browser still vetoes.
bridge.CGWindowListCopyWindowInfo=()=>savedRows.filter(row=>row.kCGWindowNumber!==102)
windows[1]={...orderedSecond,minimized:()=>true,index:()=>{throw Error('not ordered')}}
assert.equal(poll().active,true)
windows[1].minimized=()=>false
assert.equal(poll().active,false)
windows[1]=orderedSecond
bridge.CGWindowListCopyWindowInfo = () => [...overlays,...stack()]
panelCount=1
overlays.unshift(row(201,0,397,73,270,100))
const hover = poll()
assert.equal(hover.active,true)
assert.equal(hover.keyboard,true)
assert.equal(hover.clear,false)
assert.equal(hover.focus,false)
assert.deepEqual(hover.popups,[{number:201,layer:0,box:{x:397,y:73,width:270,height:100}}])
assert.deepEqual(hover.blocked,[])
assert.deepEqual(send({op:'focus',id:'1'}).states[0].popups,hover.popups)

// The obstruction cuts a hole only behind a verified panel. Reversing
// the stack must protect the very same area from clicks again.
const obstacle=row(205,0,394.5,70.5,274.75,104.75,300)
overlays.splice(1,0,obstacle)
assert.deepEqual(poll().blocked,[
    {x:394,y:70,width:276,height:3},{x:394,y:173,width:276,height:3},
    {x:394,y:73,width:3,height:100},{x:667,y:73,width:3,height:100}
])
overlays.unshift(overlays.splice(1,1)[0])
assert.deepEqual(poll().blocked,[{x:394,y:70,width:276,height:106},{x:397,y:73,width:270,height:100}])
overlays.shift()
overlays[0]=row(201,0,397.5,73.5,270.5,100.25)
assert.deepEqual(poll().popups[0].box,{x:398,y:74,width:271,height:100})
overlays[0]=row(201,0,397,73,270,100)

// Cross-process windows are clipped to the selected surface. Do not grant
// access by geometry or expose other owners, window numbers or titles.
overlays.unshift(row(202,0,-20,0,100,100,300),row(203,101,1820,932,400,400,300))
const foreign = poll()
assert.equal(foreign.keyboard,true)
assert.deepEqual(foreign.popups,hover.popups)
assert.deepEqual(foreign.blocked,[{x:1820,y:932,width:100,height:50},{x:0,y:38,width:80,height:62}])
overlays.splice(0,2)
overlays[0].kCGWindowOwnerPID = 300
assert.deepEqual(poll().popups,[])
assert.deepEqual(poll().blocked,[hover.popups[0].box])
overlays[0].kCGWindowOwnerPID = pid
chrome.frontmost = () => false
assert.equal(poll().active,false)
assert.equal(poll().keyboard,false)
assert.deepEqual(poll().popups,[])
chrome.frontmost = () => true
front=2
assert.equal(poll().active,false)
assert.deepEqual(poll().popups,[])
front=1

// The same PID is not sufficient. Every scriptable root, even a private
// browser or one we cannot query, must veto a matching popup.
const hidden = windowDouble(42,397)
hidden.bounds = hover.popups[0].box
hidden.mode = () => 'incognito'
hidden.name = () => { throw new Error('private title read') }
windows.push(hidden)
assert.deepEqual(poll().popups,[])
assert.equal(poll().keyboard,false)
hidden.bounds = {x:5,y:20,width:1000,height:950}
assert.deepEqual(poll().popups,hover.popups)
// Supply CG rows separately so our stub does not itself read hidden.bounds.
const base = stack()
windows[windows.length-1] = {...hidden,bounds:()=>{throw new Error('unavailable')}}
bridge.CGWindowListCopyWindowInfo = () => [...overlays,...base]
assert.deepEqual(poll().popups,[])
assert.equal(poll().keyboard,false)
windows.pop()
bridge.CGWindowListCopyWindowInfo = () => [...overlays,...stack()]
overlays.shift()
panelCount=0
assert.equal(poll().focus,true)
assert.deepEqual(poll().popups,[])

// During native menu tracking do not rely on Chrome servicing Apple Events.
// A submenu can be outside its parent browser. It must still have an anchor.
send({op:'size',id:'1',width:900,height:720})
overlays.length=0
overlays.push(row(302,101,1550,450,210,220),row(301,101,1360,350,200,460),
              row(303,101,10,10,80,80))
const currentWindows=chrome.windows
const currentRunning=chrome.running
chrome.windows=chrome.running=()=>{throw new Error('Apple event during menu tracking')}
const menu=poll()
assert.equal(menu.active,true)
assert.equal(menu.keyboard,false) // unbound third menu
assert.deepEqual(menu.popups.map(p=>p.number),[302,301])
assert.deepEqual(menu.blocked,[])
overlays.pop()
for(const gap of [0,1,2,3]) {
    overlays[0].kCGWindowBounds.X=1560+gap
    const joined=poll()
    assert.deepEqual(joined.popups.map(p=>p.number),gap<=2 ? [302,301] : [301])
    assert.equal(joined.keyboard,gap<=2)
}
overlays[1].kCGWindowBounds.X=1410 // the root menu must actually intersect the browser
assert.deepEqual(poll().popups,[])
overlays[1].kCGWindowBounds.X=1360
overlays[0].kCGWindowBounds.X=1550
overlays.unshift(row(204,102,1700,430,300,300,300))
assert.deepEqual(poll().blocked,[{x:1700,y:450,width:60,height:220}])
chrome.windows=currentWindows
chrome.running=currentRunning
overlays.length=0
overlays.push(row(304,3,580,190,700,300))
assert.deepEqual(poll().popups.map(p=>p.number),[304])
overlays.length=0
assert.deepEqual(poll().popups,[])
assert.equal(poll().focus,true)
send({op:'release'})
// Binding and re-focusing share the same ordering rule as ordinary polls.
panelCount=2
assert.equal(select(['2']).states[0].active,true)
front=1
assert.equal(poll().active,false)
assert.equal(send({op:'focus',id:'2'}).states[0].active,true)
send({op:'release'})
console.log('Controller passed: preview binding, background selection, focus, resizing, release, popup ownership and menu tracking')
