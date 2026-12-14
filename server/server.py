"""Chunked 30 -> 60 fps frame interpolation server (Practical-RIFE, model stays loaded).

Setup (GPU machine / Colab): see README.md in the project root.
Run:  RIFE_DIR=./Practical-RIFE uvicorn server:app --host 0.0.0.0 --port 8000
Optional API key: set env API_KEY=yourkey (the app sends it as x-api-key).
"""
import os
import re
import shutil
import subprocess
import sys
import threading

RIFE_DIR = os.path.abspath(os.environ.get("RIFE_DIR", "./Practical-RIFE"))
WORK = os.path.abspath(os.environ.get("WORK_DIR", "./sessions"))
API_KEY = os.environ.get("API_KEY", "")
os.makedirs(WORK, exist_ok=True)

sys.path.insert(0, RIFE_DIR)
os.chdir(RIFE_DIR)  # RIFE imports (model/..., train_log/...) are relative to its folder

import cv2
import numpy as np
import torch
import torch.nn.functional as F
from fastapi import FastAPI, File, Header, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from starlette.background import BackgroundTask

from train_log.RIFE_HDv3 import Model

device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
torch.set_grad_enabled(False)
if device.type == "cuda":
    torch.backends.cudnn.enabled = True
    torch.backends.cudnn.benchmark = True

model = Model()
if not hasattr(model, "version"):
    model.version = 0
model.load_model(os.path.join(RIFE_DIR, "train_log"), -1)
model.eval()
model.device()

app = FastAPI()
lock = threading.Lock()  # one chunk at a time, in order
prev_last = {}  # session -> last frame of the previous chunk


def check_key(k):
    if API_KEY and k != API_KEY:
        raise HTTPException(401, "bad api key")


def safe(s):
    s = re.sub(r"[^A-Za-z0-9_-]", "", s)
    if not s:
        raise HTTPException(400, "bad session")
    return s


def mid_frame(t0, t1):
    ver = getattr(model, "version", 0)
    if ver >= 3.9:
        return model.inference(t0, t1, 0.5, 1.0)
    return model.inference(t0, t1, 1.0)


def process(src, dst, prev):
    cap = cv2.VideoCapture(src)
    fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    if fps < 1 or fps > 120:
        fps = 30.0
    frames = []
    while True:
        ok, fr = cap.read()
        if not ok:
            break
        frames.append(fr)
    cap.release()
    if not frames:
        raise ValueError("no frames in chunk")

    h, w = frames[0].shape[:2]
    ph = ((h - 1) // 32 + 1) * 32
    pw = ((w - 1) // 32 + 1) * 32
    pad = (0, pw - w, 0, ph - h)

    def to_t(fr):
        t = torch.from_numpy(np.ascontiguousarray(fr.transpose(2, 0, 1))).to(device).unsqueeze(0).float() / 255.0
        return F.pad(t, pad)

    def to_f(t):
        a = (t[0] * 255.0).clamp(0, 255).byte().cpu().numpy().transpose(1, 2, 0)[:h, :w]
        return np.ascontiguousarray(a)

    ff = subprocess.Popen(
        ["ffmpeg", "-y", "-loglevel", "error",
         "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{w}x{h}", "-framerate", str(fps * 2), "-i", "-",
         "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2",
         "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
         "-movflags", "+faststart", dst],
        stdin=subprocess.PIPE,
    )

    def write(fr):
        ff.stdin.write(np.ascontiguousarray(fr).tobytes())

    t0 = to_t(frames[0])
    # Leading frame: interpolate across the chunk boundary when we have the previous chunk
    if prev is not None and prev.shape == frames[0].shape:
        write(to_f(mid_frame(to_t(prev), t0)))
    else:
        write(frames[0])
    write(frames[0])
    for i in range(1, len(frames)):
        t1 = to_t(frames[i])
        write(to_f(mid_frame(t0, t1)))
        write(frames[i])
        t0 = t1

    ff.stdin.close()
    if ff.wait() != 0:
        raise RuntimeError("ffmpeg failed")
    return frames[-1]


@app.get("/")
def health():
    return {"ok": True, "device": str(device)}


@app.post("/chunk")
def chunk(
    session: str = Query(...),
    index: int = Query(...),
    video: UploadFile = File(...),
    x_api_key: str = Header(default=""),
):
    check_key(x_api_key)
    sid = safe(session)
    d = os.path.join(WORK, sid)
    os.makedirs(d, exist_ok=True)
    out = os.path.join(d, f"{index:05d}.mp4")
    if os.path.exists(out):  # retry of an already processed chunk
        return FileResponse(out, media_type="video/mp4")
    src = os.path.join(d, f"in_{index:05d}.mp4")
    with open(src, "wb") as f:
        shutil.copyfileobj(video.file, f)
    tmp = os.path.join(d, f"part_{index:05d}.mp4")
    with lock:
        try:
            last = process(src, tmp, prev_last.get(sid))
        except Exception as e:
            raise HTTPException(500, str(e)[-400:])
        finally:
            try:
                os.remove(src)
            except OSError:
                pass
        prev_last[sid] = last
        os.replace(tmp, out)
    return FileResponse(out, media_type="video/mp4")


@app.post("/finish")
def finish(session: str = Query(...), x_api_key: str = Header(default="")):
    check_key(x_api_key)
    sid = safe(session)
    d = os.path.join(WORK, sid)
    with lock:
        if not os.path.isdir(d):
            raise HTTPException(404, "unknown session")
        files = sorted(f for f in os.listdir(d) if re.fullmatch(r"\d{5}\.mp4", f))
        if not files:
            raise HTTPException(404, "no chunks")
        lst = os.path.join(d, "list.txt")
        with open(lst, "w") as f:
            for name in files:
                f.write("file '" + os.path.join(d, name) + "'\n")
        final = os.path.join(d, "final.mp4")
        p = subprocess.run(
            ["ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", lst,
             "-c", "copy", "-movflags", "+faststart", final],
            capture_output=True, text=True,
        )
        if p.returncode != 0:
            raise HTTPException(500, p.stderr[-400:])
        prev_last.pop(sid, None)
    return FileResponse(final, media_type="video/mp4",
                        background=BackgroundTask(shutil.rmtree, d, True))
