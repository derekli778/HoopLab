# Legacy scripts (not used by the app)

The app does all detection on the phone and makes no network calls. These are
early experiments kept for history:

- `server.py` — FastAPI server that ran YOLO (`best.pt`) on an uploaded video
  and streamed ball tracks back. From before detection moved on-device.
- `server2.py` — FastAPI server that split an uploaded video into a zip of JPEG
  frames. Replaced by on-device FFmpeg frame extraction.
- `tflite_smoke_test.py` — loads the exported TFLite model and runs it on one
  image to check the export's input/output shapes.

`python/requirements.txt` lists what `server.py` needs.
