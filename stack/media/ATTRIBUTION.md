# Camera footage

The virtual cameras play:

- **"Diagonal crosswalk at Yonge & Dundas in Toronto"** (`DiagonalCrosswalkYongeDundas.webm`) by **Raysonho @ Open Grid Scheduler / Grid Engine**
- Source: https://commons.wikimedia.org/wiki/File:DiagonalCrosswalkYongeDundas.webm
- License: **CC0 1.0** (public domain dedication; no conditions). Credited here as a courtesy.
- Changes: scaled to 1280x720 (front_gate) or cropped to the right side (loading_dock), frame rate reduced to 10 fps, re-encoded to H.264, audio removed.

Why this clip: it is one fixed, unmoving shot, like a real security camera. (An earlier choice, an edited film with zooms and cuts, made Frigate read camera movement as a lighting change and skip detection.)

The full video is downloaded at build time (`get-footage.ps1` / `get-footage.sh`) and is not stored in this repository. The demo portal's camera wall uses 20-second clips cropped to three separate, non-overlapping views of the same scene (the storefront entrance, the cinema corner and the crosswalk; 640x360, 15 fps, H.264), stored in `services/integration/app/portal/demo/`.
