# 60 FPS Camera (delayed AI frame interpolation)

The app records in 1-second chunks, sends each chunk to your GPU server, shows the
interpolated 60 fps result ~3 seconds behind real time, and at the end saves the whole
60 fps video to the Gallery.

## 1. Build the APK (GitHub Actions)
Push everything to a private GitHub repo (branch `main`). Actions builds the APK.
Download `app-release.apk` from Actions -> latest run -> Artifacts.

## 2. Server (Google Colab, GPU runtime T4)
Cell 1:
    !git clone https://github.com/hzwer/Practical-RIFE
    !pip install -q fastapi uvicorn python-multipart opencv-python-headless
    !apt-get -q install -y ffmpeg
Download a trained RIFE model (see the Practical-RIFE README, e.g. v4.25 zip), unzip it so that
Practical-RIFE/train_log/ contains RIFE_HDv3.py, IFNet_HDv3.py and flownet.pkl.
Upload server.py to /content/.
Cell 2:
    import subprocess
    subprocess.Popen("RIFE_DIR=/content/Practical-RIFE uvicorn server:app --port 8000", shell=True)
    !wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O cloudflared
    !chmod +x cloudflared
    !./cloudflared tunnel --url http://localhost:8000
Copy the https://....trycloudflare.com URL into the app.

## Tips
- The GPU must process 1 s of video in under 1 s. If the app shows a red warning,
  set kResolution = ResolutionPreset.medium in app_src/main.dart.
- No audio is recorded.
