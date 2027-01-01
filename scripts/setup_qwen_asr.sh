#!/bin/zsh
set -euo pipefail

MODEL_ID="${1:-mlx-community/Qwen3-ASR-1.7B-8bit}"
POLISH_MODEL_ID="${2:-}"
if [[ "$MODEL_ID" == "--with-polish" ]]; then
    MODEL_ID="mlx-community/Qwen3-ASR-1.7B-8bit"
    POLISH_MODEL_ID="mlx-community/Qwen3-4B-Instruct-2507-4bit"
elif [[ "$POLISH_MODEL_ID" == "--with-polish" ]]; then
    POLISH_MODEL_ID="mlx-community/Qwen3-4B-Instruct-2507-4bit"
fi

SUPPORT_DIR="$HOME/Library/Application Support/Liquid"
VENV_DIR="$SUPPORT_DIR/qwen-asr-venv"

mkdir -p "$SUPPORT_DIR"

if command -v uv >/dev/null 2>&1; then
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        echo "[setup] Creating venv with uv (Python 3.12) at $VENV_DIR"
        uv venv --python 3.12 "$VENV_DIR" || uv venv "$VENV_DIR"
    fi
    echo "[setup] Installing mlx-audio, mlx-lm & soundfile..."
    uv pip install --python "$VENV_DIR/bin/python" -U mlx-audio mlx-lm soundfile
else
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        echo "[setup] Creating venv with python3 at $VENV_DIR"
        python3 -m venv "$VENV_DIR"
    fi
    echo "[setup] Installing mlx-audio, mlx-lm & soundfile with pip..."
    "$VENV_DIR/bin/python" -m pip install -U pip mlx-audio mlx-lm soundfile
fi

echo "[setup] Downloading and warming ASR model: $MODEL_ID"
"$VENV_DIR/bin/python" -c "
import os, sys
from mlx_audio.stt import load
model_id = sys.argv[1]
hub_dir = os.path.join(os.path.expanduser('~'), '.cache', 'huggingface', 'hub')
snaps = os.path.join(hub_dir, 'models--' + model_id.replace('/', '--'), 'snapshots')
local_dir = None
if os.path.isdir(snaps):
    for rev in sorted(os.listdir(snaps), reverse=True):
        cand = os.path.join(snaps, rev)
        if os.path.isfile(os.path.join(cand, 'config.json')) and any(f.endswith('.safetensors') for f in os.listdir(cand)):
            local_dir = cand
            break
if local_dir:
    os.environ['HF_HUB_OFFLINE'] = '1'
    print(f'Loading ASR from offline cache: {local_dir}')
    load(local_dir)
else:
    print(f'Downloading ASR from hub: {model_id}')
    load(model_id)
print(f'READY ASR: {model_id}')
" "$MODEL_ID"

if [[ -n "$POLISH_MODEL_ID" ]]; then
    echo "[setup] Downloading and warming local MLX polish model: $POLISH_MODEL_ID"
    "$VENV_DIR/bin/python" -c "
import os, sys
from huggingface_hub import snapshot_download
from mlx_lm import load
model_id = sys.argv[1]
try:
    local_dir = snapshot_download(repo_id=model_id, local_files_only=True)
    os.environ['HF_HUB_OFFLINE'] = '1'
    print(f'Loading polish LLM from offline cache: {local_dir}')
    load(local_dir)
except Exception:
    print(f'Downloading polish LLM from hub: {model_id}')
    load(model_id)
print(f'READY POLISH: {model_id}')
" "$POLISH_MODEL_ID"
fi

echo "[setup] Done. Qwen3-ASR & MLX environment ready at $VENV_DIR"
