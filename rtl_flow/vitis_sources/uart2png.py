"""uart2png.py - turn the board's UART output into PNG images.
   python uart2png.py --log capture.txt         (text saved from any serial terminal)
   python uart2png.py --port COM5               (reads the serial port live; pip install pyserial)
Needs: pip install pillow. Writes <name>_magnitude.png and <name>_edges.png."""
import argparse, re, sys
from PIL import Image
ap = argparse.ArgumentParser()
ap.add_argument("--log"); ap.add_argument("--port"); ap.add_argument("--baud", type=int, default=115200)
a = ap.parse_args()

def lines_from_port():
    import serial
    s = serial.Serial(a.port, a.baud, timeout=1)
    print("waiting for the board output (press the board's reset / run the app) ...")
    while True:
        l = s.readline().decode("ascii", "replace").strip()
        if l: print(l[:100])
        yield l
        if l.startswith("RESULT"): return

if not (a.port or a.log): sys.exit("give --log FILE or --port COMx")
src = lines_from_port() if a.port else (l.strip() for l in open(a.log, errors="replace"))
cur = None; saved = 0
for l in src:
    m = re.match(r"BEGIN (\S+) (\d+) (\d+)$", l)
    if m: cur = [m.group(1), int(m.group(2)), int(m.group(3)), ""]; continue
    if l == "END" and cur:
        name, w, h, hx = cur
        if len(hx) == 2 * w * h:
            Image.frombytes("L", (w, h), bytes.fromhex(hx)).save(name + ".png"); print("saved", name + ".png"); saved += 1
        else: print(f"{name}: incomplete ({len(hx)//2} of {w*h} pixels), run again")
        cur = None; continue
    if cur and re.fullmatch(r"[0-9a-f]+", l): cur[3] += l
if not saved: print("no complete image found in the output")
