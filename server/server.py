"""Frame interpolation server (30 -> 60 fps) using Practical-RIFE.

Setup (GPU machine / Colab):
  git clone https://github.com/hzwer/Practical-RIFE
  pip install -r Practical-RIFE/requirements.txt fastapi uvicorn python-multipart
  # download a trained model into Practical-RIFE/train_log (see its README)
  RIFE_DIR=./Practical-RIFE uvicorn server:app --host 0.0.0.0 --port 8000

Optional API key: set env API_KEY=yourkey  (app sends it as x-api-key).
"""
import os, shutil, subprocess, tempfile
from fastapi import FastAPI, UploadFile, File, Header, HTTPException
from fastapi.responses import FileResponse
from starlette.background import BackgroundTask

RIFE_DIR = os.environ.get("RIFE_DIR", "./Practical-RIFE")
API_KEY = os.environ.get("API_KEY", "")

app = FastAPI()


@app.get("/")
def health():
    return {"ok": True}


@app.post("/interpolate")
async def interpolate(video: UploadFile = File(...), x_api_key: str = Header(default="")):
    if API_KEY and x_api_key != API_KEY:
        raise HTTPException(401, "bad api key")
    tmp = tempfile.mkdtemp()
    src = os.path.join(tmp, "in.mp4")
    out = os.path.join(tmp, "out.mp4")
    with open(src, "wb") as f:
        shutil.copyfileobj(video.file, f)
    cmd = ["python", "inference_video.py", "--multi=2", f"--video={os.path.abspath(src)}",
           f"--output={os.path.abspath(out)}"]
    p = subprocess.run(cmd, cwd=RIFE_DIR, capture_output=True, text=True)
    if p.returncode != 0 or not os.path.exists(out):
        shutil.rmtree(tmp, ignore_errors=True)
        raise HTTPException(500, (p.stderr or p.stdout)[-500:])
    return FileResponse(out, media_type="video/mp4", filename="out_60fps.mp4",
                        background=BackgroundTask(shutil.rmtree, tmp, True))
