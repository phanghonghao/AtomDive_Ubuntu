"""Window-scoped MCP clients for the optional native-input benchmark."""
import asyncio
import base64
import json
import os
import re
import stat

APP = "io.github.thuasta.AtomDiveBench"
APP_NAME = "AtomDiveBench"
LABEL = {"dsh": "DSH", "codex": "Codex"}
PROMPT = """on run argv
    set promptText to item 1 of argv
    set titleText to item 2 of argv
    set reply to display dialog promptText with title titleText buttons {"拒绝", "仅本次允许"} default button "拒绝" cancel button "拒绝" giving up after 180
    if not (gave up of reply) and button returned of reply is "仅本次允许" then return "session"
    return "decline"
end run"""


async def consent(arm, params):
    """Surface an actual server elicitation. Never persist a permission or accept unattended."""
    message = params["message"]
    props = params["requestedSchema"]["properties"]
    if (not re.fullmatch(r"Allow ChatGPT to use AtomDiveBench\?", message) if arm == "codex"
            else not message.startswith("Allow computer use to launch if needed, read, capture, and control AtomDiveBench?")):
        raise PermissionError(f"Unexpected {arm} target")
    if (arm == "codex" and props) or (
            arm == "dsh" and (set(props) != {"decision"} or
                              "Allow for this session" not in props["decision"]["enum"])):
        raise PermissionError(f"Unexpected {arm} request: {message}")
    print(f"{LABEL[arm]} requests: {message}", flush=True)
    text = (message + "\n\n仅限本轮测试：对 AtomDiveBench 测试窗口截图和点击。"
            "将题板截图发给自托管的 Qwen4，保存窗口录像和操作轨迹。")
    dialog = await asyncio.create_subprocess_exec(
        "osascript", "-e", PROMPT, text, f"AtomDiveBench · {LABEL[arm]} 授权请求",
        stdout=asyncio.subprocess.PIPE)
    data, _ = await dialog.communicate()
    if dialog.returncode or data.strip() != b"session":
        return {"action": "decline"}
    content = {"decision": "Allow for this session"} if arm == "dsh" else {}
    return {"action": "accept", "content": content}


class NativeCUA:
    def __init__(self, arm):
        self.arm = arm
        self.serial = 0
        self.proc = None
        self.permission_requested = False
        self.granted = False
        self.app = APP
        self.scale = None

    async def start(self, location):
        if self.arm == "dsh":
            self.proc = await asyncio.create_subprocess_exec(
                "dsh", "--profile", "cua-mcp", env=dict(os.environ, DSH_HOME=str(location)),
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, limit=16 << 20)
            self.reader, self.writer = self.proc.stdout, self.proc.stdin
        else:
            # The authenticated host launches its own MCP server, not a Python child.
            root = location.stat()
            if root.st_uid != os.getuid() or root.st_mode & 0o077:
                raise PermissionError("Expected a private IPC directory")
            tx, rx = location / "requests.fifo", location / "responses.fifo"
            for path in (tx, rx):
                info = path.lstat()
                if not stat.S_ISFIFO(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                    raise PermissionError("Expected owner-only MCP pipes")
            self.writer = await asyncio.to_thread(tx.open, "wb", buffering=0)
            source = await asyncio.to_thread(rx.open, "rb", buffering=0)
            self.reader = asyncio.StreamReader(limit=16 << 20)
            self.transport, _ = await asyncio.get_running_loop().connect_read_pipe(
                lambda: asyncio.StreamReaderProtocol(self.reader), source)
        init = await self.rpc("initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {"elicitation": {}},
            "clientInfo": {"name": "atomdive-bench", "version": "1"}})
        self.server = init["serverInfo"]
        print(self.arm, self.server, flush=True)
        await self.send({"method": "notifications/initialized"})
        if self.arm == "dsh":
            await self.call("cua_get_api_reference")
            caps = await self.program("inspect(JSON.stringify(await cua.getCapabilities()))")
            info = json.loads(caps[0]["text"])
            if info["sessionLocked"] is not False or not all(info["permissions"].values()):
                raise PermissionError(str(info))
        else:
            tools = await self.rpc("tools/list", {})
            if not {"click", "get_app_state"} <= {x["name"] for x in tools["tools"]}:
                raise RuntimeError("Missing native capture or input")

    async def close(self):
        self.scale = None
        self.granted = self.permission_requested = False
        if hasattr(self, "writer"):
            self.writer.close()
        if hasattr(self, "transport"):
            self.transport.close()
        if self.proc and self.proc.returncode is None:
            try:
                await asyncio.wait_for(self.proc.wait(), 4)
            except TimeoutError:
                self.proc.terminate()
                await self.proc.wait()

    async def send(self, msg):
        raw = json.dumps({"jsonrpc": "2.0", **msg}) + "\n"
        self.writer.write(raw.encode())
        if self.proc:
            await self.writer.drain()

    async def rpc(self, method, params):
        self.serial += 1
        await self.send({"id": self.serial, "method": method, "params": params})
        while True:
            line = await asyncio.wait_for(self.reader.readline(), 30)
            if not line:
                raise RuntimeError(f"{self.arm} MCP closed")
            reply = json.loads(line)
            if reply.get("method") == "elicitation/create":
                if self.permission_requested:
                    raise PermissionError(f"{self.arm} requested additional access")
                self.permission_requested = True
                answer = await consent(self.arm, reply["params"])
                await self.send({"id": reply["id"], "result": answer})
                if answer["action"] != "accept":
                    raise PermissionError(f"{self.arm} not granted access")
                self.granted = True
                continue
            if "method" in reply and "id" not in reply:
                continue
            if reply.get("id") != self.serial or "error" in reply:
                raise RuntimeError(str(reply)[:500])
            return reply["result"]

    async def call(self, name, **arguments):
        response = await self.rpc("tools/call", {"name": name, "arguments": arguments})
        if response.get("isError"):
            raise RuntimeError(str(response["content"])[:500])
        return response["content"]

    async def program(self, code):
        return await self.call("cua_run_code", code=code, description="AtomDiveBench window benchmark")

    async def select(self, pid, window):
        self.pid = pid
        if self.arm == "dsh":
            result = await self.program(
                f"const target = (await cua.listApps()).find(x => x.id === '{APP}' && x.pid === {pid});"
                "if (!target) throw Error('Missing fixture');"
                "const bench = await cua.getApp(String(target.pid));"
                f"const wins = (await bench.getWindows()).filter(w => w.windowId === '{int(window)}'"
                " && w.title === 'AtomDive Bench' && w.isOnScreen);"
                "if (wins.length !== 1 || wins[0].bounds.width !== 768 || wins[0].bounds.height !== 620)"
                " throw Error('Unexpected fixture geometry');"
                "const win = await bench.getWindow(wins[0].windowId); inspect(wins[0].bounds)")
            print(self.arm, result[0]["text"], flush=True)
        return await self.screenshot()

    async def screenshot(self):
        self.scale = None
        content = (await self.program("inspect(await win.getScreenshot())") if self.arm == "dsh"
                   else await self.call("get_app_state", app=self.app))
        if self.arm == "codex":
            state = "\n".join(x["text"] for x in content if x["type"] == "text")
            if f"(bundleID {APP}, pid {self.pid})" not in state or '"AtomDive Bench"' not in state:
                raise RuntimeError("Unexpected Codex window or process")
        if not self.granted:
            raise PermissionError("No session consent: start a fresh session with app approval enabled")
        images = [x["data"] for x in content if x["type"] == "image"]
        if len(images) != 1:
            raise RuntimeError(f"{self.arm} expected one screenshot: {str(content)[:360]}")
        from io import BytesIO
        from PIL import Image
        raw = base64.b64decode(images[0])
        with Image.open(BytesIO(raw)) as img:
            if img.size not in ((768, 620), (1536, 1240)):
                raise RuntimeError("Unexpected native screenshot dimensions")
            self.scale = img.width // 768
        return raw

    async def click(self, x, y):
        if not self.granted or not self.scale or not (0 <= x < 768 and 0 <= y < 480):
            raise ValueError("Click outside an observed board")
        x, y = int(x * self.scale), int((y + 88) * self.scale)
        self.scale = None
        if self.arm == "dsh":
            result = await self.program(f"inspect((await win.click([{int(x)},{int(y)}])).dispatched)")
            if not any(t.get("text", "").strip() == "true" for t in result):
                raise RuntimeError(f"DSH dispatch unconfirmed: {str(result)[:160]}")
        else:
            await self.call("click", app=self.app, x=x, y=y)
