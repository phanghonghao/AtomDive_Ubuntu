# AtomDive on Ubuntu 24.04 (X11)

The Ubuntu client streams one selected display to a local Basalt Realtime server. Enter a text goal and review
the marked point in the preview before approving each left click. The client uses the existing Realtime
WebSocket and its normalized action coordinates.

## Start Basalt

Use an NVIDIA Blackwell GPU, an R580 or later driver, and cuBLAS 13. See [server requirements](platforms.md) and
[Realtime setup](realtime.md#start-the-server). If you already have a vision-capable Basalt model and engine,
point the Realtime server in this checkout to those files. Verify the chosen engine and model together because
Basalt releases can differ in supported model formats or engine commands.

From the repository root:

```sh
uv sync --frozen --python 3.12
uv pip install --python .venv/bin/python -r serve/realtime/requirements.txt
.venv/bin/python -m serve.server \
  --engine-bin /path/to/bin/basalt \
  --model /path/to/Qwen4-35B-A3B.basalt \
  --alias qwen4 --vision dynamic --realtime --host 127.0.0.1 --port 8081
curl --noproxy '*' -fsS http://127.0.0.1:8081/health
```

Pass the engine options appropriate to the model pack. If your cuBLAS files are in a private installation, add the
directory containing `libcublas.so.13` and `libcublasLt.so.13` to `LD_LIBRARY_PATH` in the server environment.
Wait for `loaded: true` in the health response before connecting. Use the same port and alias in the client below.

## Launch the client

Log in to an X11 desktop session. Install the Ubuntu client dependencies:

```sh
sudo apt install python3-gi python3-gi-cairo python3-pil gir1.2-gtk-3.0 gir1.2-soup-3.0 libxi6 libxtst6
```

Run with Ubuntu's system Python to use those GTK and libsoup packages:

```sh
/usr/bin/python3 -m client.ubuntu --port 8081 --model qwen4
```

The selector lists active displays, their pixel sizes and diagonals when reported by X11. It defaults to the
system primary display, or the first display if X11 reports no primary. Choose another display in the selector
before sharing. The client captures the selected display in X11 pixels and keeps its aspect ratio, reducing the
long edge to 1536 pixels when needed. Basalt accepts that resolution for plain Realtime frames.

Enter a task such as **Click the red button**, then select **Start sharing**. The client masks its own controls in
the transmitted preview. **Approve click** permits the marked click on the selected display. **Reject** cancels the
proposal. Image changes cancel a pending click. Display layout changes cancel the click and stop sharing so you can
confirm which display to share. Use **Pause sharing** or press Esc twice within one second to take over. Pointer
button and keyboard activity outside the approval flow also pauses the session. Start sharing again to open a fresh session.

The preview supports text goals and left clicks on X11. Wayland, microphone dictation, accessibility inspection,
and keyboard or drag actions are follow-up work. Keep the Basalt listener on loopback. Screen pixels and the text goal
are shared with that local service. The client keeps previews in memory for the active session.

Add `--verbose` to the client command to see analysis, waiting, and click approval events in the terminal. These
diagnostics omit task text and screen contents. If the model asks you to type, perform that step yourself, then
start sharing again for the next click.

## Check the client

```sh
/usr/bin/python3 -m unittest client.ubuntu.test_actions
```

The optional Xvfb test uses a stub Realtime server, synthetic windows and an isolated X11 display. Install `xvfb`
and `xauth`, then run:

```sh
ATOMDIVE_TEST_X11=1 xvfb-run -a -s '-screen 0 1024x768x24 -nolisten tcp' \
  /usr/bin/python3 -m unittest client.ubuntu.test_client
```
