// HostService mock. No Apple Events or real windows.
ObjC.import('Foundation')
const input = $.NSFileHandle.fileHandleWithStandardInput
const output = $.NSFileHandle.fileHandleWithStandardOutput
const items = ['1', '2'].map(id => ({
    id, title:'Test', width:800, height:600, number:Number(id)+100, pid:17
}))
let ids = [], pending = '', direct = false
while (true) {
    const bytes = input.availableData
    if (Number(bytes.length) === 0) break
    pending += ObjC.unwrap($.NSString.alloc.initWithDataEncoding(bytes, $.NSUTF8StringEncoding))
    while (pending.includes('\n')) {
        const n = pending.indexOf('\n')
        const cmd = JSON.parse(pending.slice(0,n))
        pending = pending.slice(n+1)
        if (cmd.op === 'input') throw Error('Unexpected input on the script channel')
        if (cmd.op === 'select') {
            ids = cmd.ids
            direct = cmd.directInput === true
        }
        if (cmd.op === 'list' || cmd.op === 'release') {
            ids = []
            direct = false
        }
        if (cmd.op === 'drop') ids = ids.filter(id => id !== cmd.id)
        const states = ids.map(id => ({ id, number:Number(id)+100, pid:17, clear:true, focus:true,
            box:{ x:40, y:40, width:800, height:600 } }))
        if (direct) {
            for (const state of states) Object.assign(state, {active:false, focus:false, popups:[], blocked:[]})
        } else if (cmd.op === 'select') {
            Object.assign(states[0], {active:true, clear:false, focus:false, blocked:[],
                popups:[{number:121, layer:101, box:{x:60,y:60,width:20,height:15}}]})
        }
        const response = cmd.op === 'list' ? {items} : {states}
        // Only the host decides whether to advertise or accept direct input.
        response.directInput = true
        response.hover = cmd.op !== 'select'
        response.cursor = 'crosshair'
        output.writeData($(JSON.stringify(response)+'\n').dataUsingEncoding($.NSUTF8StringEncoding))
    }
}
