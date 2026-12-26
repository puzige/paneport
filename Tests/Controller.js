// Run from the repository root with node Tests/Controller.js.
// Exercise the real JXA controller with in-memory Chrome and WindowServer doubles.
'use strict'

const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')

const pid = 77
let front = 1
let activations = 0
let moves = 0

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
        set bounds(value) { moves++; bounds = { ...value } },
        get index() { return () => ordered().findIndex(w => w.id() === id) + 1 },
        set index(value) { assert.equal(value, 1); front = id }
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

const bridge = {
    // Immediate EOF lets the command loop exit before the tests call handle().
    NSFileHandle: { fileHandleWithStandardInput: { availableData: { length: 0 } } },
    NSRunningApplication: {
        runningApplicationsWithBundleIdentifier: () => ({ firstObject: { processIdentifier: pid } })
    },
    CGWindowListCopyWindowInfo: stack
}
const context = vm.createContext({
    Application: () => chrome,
    ObjC: { import() {}, deepUnwrap: v => v, castRefToObject: v => v },
    $: bridge,
    delay() {}
})
const script = 'Resources/Chrome.js'
vm.runInContext(fs.readFileSync(script, 'utf8'), context, { filename: script, timeout: 1000 })
function send(command) {
    return JSON.parse(JSON.stringify(context.handle(command)))
}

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
console.log('Controller passed: preview binding, selection, focus, resizing, and release')
