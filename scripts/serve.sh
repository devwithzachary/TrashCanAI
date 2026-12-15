#!/usr/bin/env bash
# ==============================================================================
# OpenAI-Compatible Model Router Server Launcher for TrashCanAI (2013 Mac Pro)
# Provides /v1/chat/completions & /v1/models for trash-ai and IDE clients
# Usage:
#   ~/serve.sh                  # Foreground router mode
#   ~/serve.sh --daemon         # Background router (logs to ~/llama-server.log)
#   ~/serve.sh --status         # Show running PID & loaded /v1/models
#   ~/serve.sh --stop           # Stop background router
#   ~/serve.sh --single <gguf>  # Serve a single GGUF directly
# ==============================================================================

set -euo pipefail

BIN_DIR="${HOME}/llama.cpp/build/bin"
SERVER_BIN="${BIN_DIR}/llama-server"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${HOME}/llama-server.log"
PID_FILE="${HOME}/.trashcan-llama.pid"

DEFAULT_PRESET="${HOME}/.trashcan-models.ini"
if [ ! -f "${DEFAULT_PRESET}" ] && [ -f "${SCRIPT_DIR}/trashcan-models.ini" ]; then
    DEFAULT_PRESET="${SCRIPT_DIR}/trashcan-models.ini"
fi

HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8080}"
MODELS_MAX="${MODELS_MAX:-1}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS | PRESET_INI]

Options:
  -d, --daemon          Start llama-server in the background and wait until ready
      --status          Check whether llama-server is running and list /v1/models
      --stop            Stop background llama-server
      --single <gguf>   Start single-model mode with a specific GGUF file
  -h, --help            Show this help message
EOF
}

stop_server() {
    local stopped=0
    if [ -f "${PID_FILE}" ]; then
        local pid
        pid=$(cat "${PID_FILE}" 2>/dev/null || true)
        if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
            echo "[+] Stopping llama-server (PID ${pid})..."
            kill "${pid}" 2>/dev/null || true
            sleep 1
            kill -9 "${pid}" 2>/dev/null || true
            stopped=1
        fi
        rm -f "${PID_FILE}"
    fi
    if pkill -f "${SERVER_BIN}" 2>/dev/null; then
        stopped=1
    fi
    if [ "${stopped}" -eq 1 ]; then
        echo "[✓] llama-server stopped."
    else
        echo "[*] llama-server is not running."
    fi
}

status_server() {
    local pid=""
    if [ -f "${PID_FILE}" ]; then
        pid=$(cat "${PID_FILE}" 2>/dev/null || true)
    fi
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
        echo "[✓] llama-server running (PID ${pid})"
    elif pgrep -af "${SERVER_BIN}" >/dev/null 2>&1; then
        echo "[✓] llama-server running:"
        pgrep -af "${SERVER_BIN}"
    else
        echo "[-] llama-server is not running."
        return 1
    fi

    curl -fsS "http://127.0.0.1:${PORT}/v1/models" 2>/dev/null | python3 -c "
import json, sys
data = json.load(sys.stdin)
for m in data.get('data', []):
    st = m.get('status', {}).get('value', 'unknown')
    print(f\"  - {m.get('id')} [{st}]\")
" 2>/dev/null || echo "    (Router port ${PORT} not yet responding)"
}

build_active_preset_ini() {
    local src_ini="$1"
    local active_ini="${HOME}/.trashcan-models.active.ini"

    python3 - "${src_ini}" "${active_ini}" "${HOME}/models" <<'PYEOF'
import configparser
import re
import sys
from pathlib import Path

src_path = Path(sys.argv[1])
dst_path = Path(sys.argv[2])
models_dir = str(Path(sys.argv[3]))

raw = src_path.read_text(encoding="utf-8")
raw = re.sub(r"(/home/[^/\s]+/models)", models_dir, raw)

header_lines = []
section_lines = []
in_sections = False
for line in raw.splitlines():
    stripped = line.strip()
    if not in_sections and stripped.startswith("["):
        in_sections = True
    if in_sections:
        section_lines.append(line)
    elif stripped and not stripped.startswith(";"):
        header_lines.append(line)

cp = configparser.ConfigParser(interpolation=None)
cp.optionxform = str
cp.read_string("\n".join(section_lines))

kept = configparser.ConfigParser(interpolation=None)
kept.optionxform = str

if "*" in cp:
    kept["*"] = cp["*"]

available = []
skipped = []
for sec in cp.sections():
    if sec == "*":
        continue
    model_path = cp[sec].get("model", "").strip()
    mmproj_path = cp[sec].get("mmproj", "").strip()
    ok_model = bool(model_path) and Path(model_path).is_file()
    ok_mmproj = (not mmproj_path) or Path(mmproj_path).is_file()
    if ok_model and ok_mmproj:
        kept[sec] = cp[sec]
        available.append(sec)
    else:
        skipped.append(sec)

if not available:
    sys.stderr.write(
        "[-] No downloaded GGUF models matched any preset in "
        f"{src_path}.\n"
        f"    Checked model directory: {models_dir}\n"
        "    Download models first with: ./scripts/download-models.sh --part2\n"
        "    (or ./scripts/download-models.sh --core for Part 1 models)\n"
    )
    sys.exit(1)

with dst_path.open("w", encoding="utf-8") as fh:
    if header_lines:
        fh.write("\n".join(header_lines) + "\n\n")
    kept.write(fh)

print(f"[+] Active presets ({len(available)} ready, {len(skipped)} skipped): {', '.join(available)}")
PYEOF
    echo "${active_ini}"
}

DAEMON_MODE=0
PRESET_ARG=""

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    --stop)
        stop_server
        exit 0
        ;;
    --status)
        status_server
        exit $?
        ;;
    -d|--daemon)
        DAEMON_MODE=1
        PRESET_ARG="${2:-}"
        ;;
    --single)
        if [ -z "${2:-}" ]; then
            echo "[-] Usage: $0 --single <model.gguf>" >&2
            exit 1
        fi
        if [ ! -f "${SERVER_BIN}" ]; then
            echo "[-] llama-server binary not found at ${SERVER_BIN}." >&2
            exit 1
        fi
        MODEL_FILE="$2"
        NGL="${NGL:-28}"
        SPLIT_MODE="${SPLIT_MODE:-tensor}"
        TENSOR_SPLIT="${TENSOR_SPLIT:-1,1}"
        CTX_SIZE="${CTX_SIZE:-4096}"
        THREADS="${THREADS:-12}"

        if [ ! -f "${MODEL_FILE}" ]; then
            echo "[-] Model file not found: ${MODEL_FILE}" >&2
            exit 1
        fi

        echo "======================================================================"
        echo "       Starting TrashCanAI Single-Model OpenAI Server                 "
        echo "======================================================================"
        echo " Model:         ${MODEL_FILE}"
        echo " Split Mode:    ${SPLIT_MODE} (ts=${TENSOR_SPLIT})"
        echo " Host/Port:     http://${HOST}:${PORT}"
        echo "======================================================================"

        exec "${SERVER_BIN}" \
            -m "${MODEL_FILE}" \
            --host "${HOST}" \
            --port "${PORT}" \
            -c "${CTX_SIZE}" \
            -np 1 \
            -ngl "${NGL}" \
            -sm "${SPLIT_MODE}" \
            -ts "${TENSOR_SPLIT}" \
            -fa on \
            -t "${THREADS}" \
            --metrics
        ;;
    *)
        PRESET_ARG="${1:-}"
        ;;
esac

if [ ! -f "${SERVER_BIN}" ]; then
    echo "[-] llama-server binary not found at ${SERVER_BIN}."
    echo "    Run ./scripts/restore-trashcan.sh (or ./scripts/remote-setup.sh) first to build llama.cpp."
    exit 1
fi

PRESET_FILE="${PRESET_ARG:-${DEFAULT_PRESET}}"
if [ ! -f "${PRESET_FILE}" ]; then
    echo "[-] Preset file not found: ${PRESET_FILE}"
    exit 1
fi

# NOTE: presets are filtered to models that exist *at this moment*. Adding a GGUF
# after the router is up requires a restart: serve.sh --stop && serve.sh --daemon.
ACTIVE_INI=$(build_active_preset_ini "${PRESET_FILE}" | tail -n 1)
# Re-run summary print cleanly without duplicating into variable
build_active_preset_ini "${PRESET_FILE}" >/dev/null || exit 1

echo "======================================================================"
echo "     Starting TrashCanAI Optimized Model Router (2013 Mac Pro)        "
echo "======================================================================"
echo " Preset INI:    ${ACTIVE_INI}"
echo " Max Loaded:    ${MODELS_MAX} (auto-swaps optimal VRAM/RAM setup)"
echo " Host/Port:     http://${HOST}:${PORT}"
echo "======================================================================"

if [ "${DAEMON_MODE}" -eq 1 ]; then
    setsid "${SERVER_BIN}" \
        --models-preset "${ACTIVE_INI}" \
        --models-max "${MODELS_MAX}" \
        --host "${HOST}" \
        --port "${PORT}" \
        --metrics > "${LOG_FILE}" 2>&1 < /dev/null &
    SERVER_PID=$!
    echo "${SERVER_PID}" > "${PID_FILE}"

    for _ in $(seq 1 15); do
        if curl -fsS "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1; then
            echo "[✓] Router ready in background (PID ${SERVER_PID}, log: ${LOG_FILE})"
            exit 0
        fi
        sleep 1
    done
    echo "[-] Timed out waiting for llama-server on port ${PORT}. Check ${LOG_FILE}" >&2
    exit 1
fi

exec "${SERVER_BIN}" \
    --models-preset "${ACTIVE_INI}" \
    --models-max "${MODELS_MAX}" \
    --host "${HOST}" \
    --port "${PORT}" \
    --metrics
