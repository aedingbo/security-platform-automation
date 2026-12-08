#!/bin/sh
# Downloads the camera footage on the Linux host (not stored in the repo).
# Same file as get-footage.ps1 (used on the Windows laptop). See ATTRIBUTION.md for the source and license.
set -e
cd "$(dirname "$0")"
url="https://upload.wikimedia.org/wikipedia/commons/d/d2/DiagonalCrosswalkYongeDundas.webm"
if [ -f source.webm ]; then
  echo "Footage already downloaded"
  exit 0
fi
curl -fsSL --retry 5 --retry-delay 3 -A "site-security-lab/1.0" -o source.webm.part "$url"
mv source.webm.part source.webm
echo "Downloaded footage: $(du -h source.webm | cut -f1)"
