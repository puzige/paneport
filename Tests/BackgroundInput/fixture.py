"""Private pipe to one disposable Chrome. No TCP listener, normal profiles or real tabs."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
PAGE = """<!doctype html><meta charset=utf-8><title>Paneport trial %s</title>
<style>body{margin:0}textarea{width:100vw;height:100vh;background:#%s;
font:24px system-ui;box-sizing:border-box;padding:24px;resize:none}</style>
<textarea id=t autofocus spellcheck=false placeholder="Paneport  ·  %s"></textarea>
<script>
const counts={down:0,up:0,click:0,key:0,release:0,input:0,focus:0,blur:0,other:0,meta:0,offPoint:0};
for(const [kind,name] of Object.entries({mousedown:'down',mouseup:'up',click:'click',
  keydown:'key',keyup:'release',input:'input'})){
    addEventListener(kind,e=>{
       if(!e.isTrusted||e.target!==t||(e.code && e.code!=='Digit7'))counts.other++;
       else counts[name]++;
       if(kind==='click' && e.metaKey)counts.meta++;
       if(kind==='click' && (Math.abs(e.screenX-413)>1 || Math.abs(e.screenY-426)>1))counts.offPoint++;
    })
}
for(const k of ['focus','blur'])window.addEventListener(k,()=>counts[k]++);
let moves=0, px=0, py=0;
addEventListener('mousemove',e=>{ if(e.isTrusted){ ++moves; px=e.clientX; py=e.clientY; } });
window.snapshot=()=>({...counts,moves,px,py,
  link:!!document.querySelector('#probe:hover'),
  lit:document.querySelector('#probe')?.matches(':hover') && getComputedStyle(probe).backgroundColor==='rgb(255, 215, 0)',
  cursor:document.elementFromPoint(px,py) ? getComputedStyle(document.elementFromPoint(px,py)).cursor : '',
  focused:document.hasFocus(),field:document.activeElement===t,
  correct:t.value==='中文验证',suffix:t.value.endsWith('中文验证'),selected:t.selectionStart!==t.selectionEnd,chars:t.value.length,letters:t.value.split('7').length-1});
</script>"""


class Fixture:
    def __init__(self, root):
        self.root = root
        self.pages = {}
        self.seq = 0
        self.buffer = bytearray()
        read, self.send = os.pipe()
        self.recv, write = os.pipe()

        def connect():
            # Chrome's private debugging pipe is passed in on descriptors 3 and 4.
            os.dup2(read, 3, inheritable=True)
            os.set_inheritable(3, True)
            os.dup2(write, 4, inheritable=True)

        # Only the disposable profile in the optional hover experiment.
        extra = ["--disable-backgrounding-occluded-windows"] if os.environ.get("PANEPORT_TRIAL_RENDER_OCCLUDED") == "1" else []
        try:
            self.app = subprocess.Popen([
                CHROME, "--user-data-dir=" + str(root / "profile"), "--remote-debugging-pipe",
                "--no-first-run", "--no-default-browser-check", "--no-startup-window", *extra,
                "--disable-sync", "--disable-extensions", "--disable-default-apps",
                "--disable-background-networking", "--disable-component-update",
                "--host-resolver-rules=MAP * ~NOTFOUND", "--disable-search-engine-choice-screen", "--disable-session-crashed-bubble",
            ], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
               close_fds=False, preexec_fn=connect)
        finally:
            os.close(read)
            os.close(write)

    def rpc(self, method, params=None, session=None):
        self.seq += 1
        request = dict(id=self.seq, method=method, params=params or {})
        if session:
            request["sessionId"] = session
        os.write(self.send, json.dumps(request).encode() + b"\0")
        deadline = time.monotonic() + 6
        while True:
            if 0 not in self.buffer:
                if not select.select([self.recv], [], [], max(0, deadline - time.monotonic()))[0]:
                    raise TimeoutError(method)
                data = os.read(self.recv, 65536)
                if not data:
                    raise EOFError(method)
                self.buffer.extend(data)
                continue
            raw, _, self.buffer = self.buffer.partition(b"\0")
            response = json.loads(raw)
            if response.get("id") == self.seq:
                if "error" in response:
                    raise ValueError(method)
                return response["result"]

    def state(self, name):
        session, path, _ = self.pages[name]
        # Never evaluate a page not created by this run.
        info = self.rpc("Target.getTargetInfo", {"targetId": self.pages[name][2]})
        if info["targetInfo"]["url"] != path:
            raise ValueError("fixture navigation")
        result = self.rpc("Runtime.evaluate", dict(expression="window.snapshot?.()", returnByValue=True),
                          session)["result"]
        return result.get("value")

    def create(self, name):
        file = self.root / (name + ".html")
        file.write_text(PAGE % (name, "b7defe" if name == "A" else "ecdbff", name))
        left, top, width, height = (148, 160, 600, 410) if name == "A" else (100, 115, 700, 500)
        bounds = dict(left=left, top=top, width=width, height=height)
        target = self.rpc("Target.createTarget", dict(url=file.as_uri(), newWindow=True, **bounds))["targetId"]
        session = self.rpc("Target.attachToTarget", dict(targetId=target, flatten=True))["sessionId"]
        self.pages[name] = session, file.as_uri(), target
        window = self.rpc("Browser.getWindowForTarget", dict(targetId=target))["windowId"]
        self.rpc("Browser.setWindowBounds", dict(windowId=window, bounds=bounds))
        self.rpc("Target.activateTarget", dict(targetId=target))
        for _ in range(50):
            time.sleep(0.05)
            try:
                if self.state(name):
                    return
            except ValueError:
                pass
        raise TimeoutError("page")

    def snapshot(self):
        result = {}
        for name, (session, _, target) in self.pages.items():
            win = self.rpc("Browser.getWindowForTarget", dict(targetId=target))
            result[name] = dict(bounds=win["bounds"], state=self.state(name))
        return dict(pid=self.app.pid, pages=result)

    def control(self):
        # Separate browser-level control only. Native trials never call Input.*.
        session = self.pages["A"][0]
        position = self.rpc("Runtime.evaluate", dict(
            expression="[413-screenX,426-screenY-(outerHeight-innerHeight)]", returnByValue=True),
            session)["result"]["value"]
        for kind in ("mousePressed", "mouseReleased"):
            self.rpc("Input.dispatchMouseEvent", dict(type=kind, x=position[0], y=position[1],
                                                      button="left", clickCount=1), session)
        for kind in ("keyDown", "keyUp"):
            self.rpc("Input.dispatchKeyEvent", dict(type=kind, key="7", code="Digit7",
                     windowsVirtualKeyCode=55, text="7" if kind=="keyDown" else ""), session)

    def hover_fixture(self, name):
        self.state(name)
        session = self.pages[name][0]
        self.rpc("Runtime.evaluate", dict(expression="""(() => {
            const link = document.createElement('a');
            link.id='probe'; link.href='#test'; link.textContent='Hover';
            link.style.cssText='position:fixed;left:12px;top:0;width:152px;height:250px;cursor:pointer';
            document.body.append(link);
            const css = document.createElement('style');
            css.textContent='#probe:hover{background:gold;} textarea{cursor:text}';
            document.head.append(css);
        })()"""), session)

    def move(self, name, x):
        self.state(name)
        self.rpc("Input.dispatchMouseEvent", dict(type="mouseMoved", x=x, y=120,
                                                 button="none", buttons=0), self.pages[name][0])

    def execute(self, command):
        if self.app.poll() is not None:
            raise RuntimeError("browser exited")
        if command in ("A", "B"):
            self.create(command)
        elif command == "hoverSetup":
            for name in ("A", "B"):
                self.hover_fixture(name)
        elif command in ("linkA", "linkB", "fieldA", "fieldB"):
            self.move(command[-1], 120 if command.startswith("link") else 240)
        elif command == "resetB":
            self.rpc("Target.activateTarget", dict(targetId=self.pages["A"][2]))
            self.rpc("Target.activateTarget", dict(targetId=self.pages["B"][2]))
        elif command == "dropB":
            self.rpc("Target.closeTarget", dict(targetId=self.pages.pop("B")[2]))
        elif command == "webControl":
            self.state("A")
            self.control()
        elif command != "snapshot":
            raise ValueError("unknown command")
        return self.snapshot()

    def close(self):
        if self.app.poll() is None:
            try:
                self.rpc("Browser.close")
            except (OSError, EOFError, ValueError):
                pass
        for fd in (self.send, self.recv):
            os.close(fd)
        try:
            self.app.wait(4)
        except subprocess.TimeoutExpired:
            self.app.terminate()
            self.app.wait(3)


def run():
    with tempfile.TemporaryDirectory(prefix="paneport-trial-") as root:
        fixture = Fixture(Path(root).resolve())
        try:
            for command in sys.stdin:
                if command.strip() == "finish":
                    break
                try:
                    result = fixture.execute(command.strip())
                except Exception as error:
                    print(json.dumps({"error": type(error).__name__ + " " + str(error)[:60]}), flush=True)
                    return
                print(json.dumps(result), flush=True)
        finally:
            fixture.close()


if __name__ == "__main__":
    run()
