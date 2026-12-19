#!/bin/zsh -f
# Installs the caption transcriber (MLX Whisper, large-v3-turbo) for Edit Better.
# Safe to rerun. Needs Apple silicon, `uv` and ffmpeg. The model download is about 1.6 GB, plus a few GB of Python packages, so the first run takes a while.
# Installs under ~/Library/Application Support/Edit Better/Transcriber/.venv-mlx and prints that path at the end.
set -eu

[[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || { print -u2 "The caption transcriber needs a Mac with Apple silicon (M1 or newer)."; exit 1; }

VENV="$HOME/Library/Application Support/Edit Better/Transcriber/.venv-mlx"

UV="${commands[uv]:-}"
if [[ -z "$UV" ]]; then
  for candidate in "$HOME/.local/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
    if [[ -x "$candidate" ]]; then UV="$candidate"; break; fi
  done
fi
[[ -n "$UV" ]] || { print -u2 "uv isn't installed. Fix: run   brew install uv   then rerun this script."; exit 1; }
[[ -x /opt/homebrew/bin/ffmpeg || -x /opt/homebrew/opt/ffmpeg/bin/ffmpeg ]] || { print -u2 "ffmpeg isn't installed. Fix: run   brew install ffmpeg   then rerun this script."; exit 1; }

mkdir -p "${VENV:h}"
if [[ ! -x "$VENV/bin/python" ]]; then "$UV" venv --python 3.11 "$VENV"; fi
"$VENV/bin/python" -c 'import sys; assert sys.version_info[:2] == (3,11), "The transcriber venv must use Python 3.11"'
# mlx-whisper writes the text; WhisperX (same environment) times every word. Edit Better needs both.
"$UV" pip install --python "$VENV/bin/python" 'mlx-whisper==0.4.3' 'whisperx==3.8.6'
# Downloads only at installation time. Edit Better later uses this local snapshot with the network blocked.
"$VENV/bin/python" -c 'from huggingface_hub import snapshot_download; print(snapshot_download("mlx-community/whisper-large-v3-turbo"))'
# The word-timing model and sentence splitter are fetched now too, because Edit Better runs with the network blocked.
"$VENV/bin/python" -c 'import whisperx; whisperx.load_align_model(language_code="en", device="cpu")'
"$VENV/bin/python" -c 'import nltk; [nltk.download(p, quiet=True) for p in ("punkt", "punkt_tab")]' || true

print ""
print "Caption transcriber is ready."
print "  mlx_whisper: $VENV/bin/mlx_whisper"
print "  whisperx:    $VENV/bin/whisperx"
print "  venv:        $VENV"
