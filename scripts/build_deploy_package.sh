#!/usr/bin/env bash
# Build the App Service deploy package: the app code plus its dependencies,
# installed under .python_packages/ for the App Service Python 3.13 image.
#
# App Service no longer builds on deploy (SCM_DO_BUILD_DURING_DEPLOYMENT=false).
# Oryx builds on the shared B1 plan starve every app on it when two run at once,
# so dependencies are installed here instead. The App Service image runs Debian
# bookworm, so the install runs in a bookworm container to get matching wheels.
# PYTHONPATH (set in infra/main.bicep) points at .python_packages/.
#
# The package is smoke-tested in the same image before it is zipped: gunicorn
# starts the app with the production command line and /health must answer 200.
#
# Usage: scripts/build_deploy_package.sh [output.zip]   (default: build/deploy.zip)
# Requires git and docker. Packages the committed tree (HEAD), not the working copy.
set -euo pipefail

image="${BUILD_IMAGE:-python:3.13-bookworm}"
root="$(git rev-parse --show-toplevel)"
stage="$root/build/package"
out="${1:-$root/build/deploy.zip}"
# Make the output path absolute: docker -v treats a bare relative name like
# "build" as a named volume, not a directory, and the zip never reaches it.
mkdir -p "$(dirname "$out")"
out="$(cd "$(dirname "$out")" && { pwd -W 2>/dev/null || pwd; })/$(basename "$out")"

# Run as the calling user on Linux so the staged files aren't owned by root.
user_args=()
if [ "$(uname -s)" = "Linux" ]; then
  user_args=(--user "$(id -u):$(id -g)" -e HOME=/tmp)
fi

rm -rf "$stage" "$out"
mkdir -p "$stage"
git -C "$root" archive HEAD app requirements.txt | tar -x -C "$stage"

MSYS_NO_PATHCONV=1 docker run --rm "${user_args[@]}" -v "$stage:/pkg" -w /pkg "$image" sh -ec '
  pip install --no-cache-dir --disable-pip-version-check --root-user-action=ignore --quiet \
    --target .python_packages -r requirements.txt

  # Same command line as startupCommand in infra/main.bicep.
  PYTHONPATH=/pkg/.python_packages python -m gunicorn --bind=127.0.0.1:8000 \
    --worker-class gthread --threads 4 --timeout 60 app:application &
  pid=$!
  python - <<EOF
import time, urllib.request
for _ in range(30):
    try:
        with urllib.request.urlopen("http://127.0.0.1:8000/health", timeout=2) as r:
            if r.status == 200:
                print("Smoke test passed: /health returned 200")
                break
    except OSError:
        pass
    time.sleep(1)
else:
    raise SystemExit("Smoke test failed: /health never returned 200")
EOF
  kill $pid
  find . -name __pycache__ -type d -prune -exec rm -rf {} +
  rm -rf data
'

(cd "$stage" && MSYS_NO_PATHCONV=1 docker run --rm "${user_args[@]}" -v "$stage:/pkg" -v "$(dirname "$out"):/out" -w /pkg "$image" \
  python -m zipfile -c "/out/$(basename "$out")" app requirements.txt .python_packages)
echo "Built $out ($(du -h "$out" | cut -f1))"
