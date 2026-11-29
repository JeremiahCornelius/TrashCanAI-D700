#!/usr/bin/env bash
# ==============================================================================
# OpenAI-Compatible Model Router Server Launcher for TrashCanAI (2013 Mac Pro)
# Provides /v1/chat/completions & /v1/models for trash-ai and IDE clients
#
# Changes vs upstream:
#   FIX-S1  placeholder rewrite never reads and writes the same file (upstream
#           'sed f > f' truncated ~/.trashcan-models.ini to 0 bytes whenever the
#           placeholder appeared anywhere, comments included → router with no models)
#   FIX-S2  only model/mmproj lines are rewritten; comments are left alone
#   FIX-S3  refuse to start on an empty / model-less preset instead of serving nothing
#   FIX-S4  optional API key: ~/.trashcan-api-key (or TRASHCAN_API_KEY_FILE) → --api-key-file
#   FIX-S5  --single defaults match the measured D700 setup (one GPU, fa off)
# ==============================================================================

set -euo pipefail

BIN_DIR="${HOME}/llama.cpp/build/bin"
SERVER_BIN="${BIN_DIR}/llama-server"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_PRESET="${HOME}/.trashcan-models.ini"
if [ ! -s "${DEFAULT_PRESET}" ] && [ -f "${SCRIPT_DIR}/trashcan-models.ini" ]; then
    DEFAULT_PRESET="${SCRIPT_DIR}/trashcan-models.ini"
fi

if [ ! -x "${SERVER_BIN}" ]; then
    echo "[-] llama-server binary not found at ${SERVER_BIN}."
    echo "    Run ./scripts/restore-trashcan.sh first to build llama.cpp."
    exit 1
fi

HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8080}"
MODELS_MAX="${MODELS_MAX:-1}"

# FIX-S4: API key (llama-server reads one key per line)
KEY_FILE="${TRASHCAN_API_KEY_FILE:-${HOME}/.trashcan-api-key}"
AUTH_ARGS=()
if [ -s "${KEY_FILE}" ]; then
    AUTH_ARGS=(--api-key-file "${KEY_FILE}")
fi
AUTH_DESC=$([ "${#AUTH_ARGS[@]}" -gt 0 ] && echo "API key required (${KEY_FILE})" || echo "NONE — open to anyone who can reach ${HOST}:${PORT}")

if [ "${1:-}" = "--single" ] && [ -n "${2:-}" ]; then
    MODEL_FILE="$2"
    NGL="${NGL:-99}"
    SPLIT_MODE="${SPLIT_MODE:-none}"
    MAIN_GPU="${MAIN_GPU:-0}"
    TENSOR_SPLIT="${TENSOR_SPLIT:-1,1}"
    FLASH_ATTN="${FLASH_ATTN:-off}"
    CTX_SIZE="${CTX_SIZE:-4096}"
    THREADS="${THREADS:-12}"

    [ -f "${MODEL_FILE}" ] || { echo "[-] Model file not found: ${MODEL_FILE}"; exit 1; }

    split_args=(-sm "${SPLIT_MODE}")
    if [ "${SPLIT_MODE}" = "none" ]; then split_args+=(-mg "${MAIN_GPU}")
    else split_args+=(-ts "${TENSOR_SPLIT}"); fi

    echo "======================================================================"
    echo "       Starting TrashCanAI Single-Model OpenAI Server                 "
    echo "======================================================================"
    echo " Model:         ${MODEL_FILE}"
    echo " GPU:           split=${SPLIT_MODE} main=${MAIN_GPU} ngl=${NGL} fa=${FLASH_ATTN}"
    echo " Host/Port:     http://${HOST}:${PORT}"
    echo " Auth:          ${AUTH_DESC}"
    echo "======================================================================"

    exec "${SERVER_BIN}" \
        -m "${MODEL_FILE}" \
        --host "${HOST}" \
        --port "${PORT}" \
        -c "${CTX_SIZE}" \
        -np 1 \
        -ngl "${NGL}" \
        "${split_args[@]}" \
        -fa "${FLASH_ATTN}" \
        -t "${THREADS}" \
        --metrics \
        "${AUTH_ARGS[@]}"
fi

PRESET_FILE="${1:-${DEFAULT_PRESET}}"
[ -f "${PRESET_FILE}" ] || { echo "[-] Preset file not found: ${PRESET_FILE}"; exit 1; }

# FIX-S1/S2: resolve the placeholder on model/mmproj lines only, via a temp file,
# into ~/.trashcan-models.ini — safe even when PRESET_FILE *is* that file.
if grep -Eq '^[[:space:]]*(model|mmproj)[[:space:]]*=.*/home/YOUR_USER/models' "${PRESET_FILE}"; then
    RESOLVED_PRESET="${HOME}/.trashcan-models.ini"
    home_esc=$(printf '%s' "${HOME}" | sed 's/[\\&#]/\\&/g')
    tmp=$(mktemp "${HOME}/.trashcan-models.ini.XXXXXX")
    sed -E "/^[[:space:]]*(model|mmproj)[[:space:]]*=/ s#/home/YOUR_USER/models#${home_esc}/models#g" \
        "${PRESET_FILE}" > "${tmp}"
    mv -f "${tmp}" "${RESOLVED_PRESET}"
    PRESET_FILE="${RESOLVED_PRESET}"
fi

# FIX-S3: an empty or model-less preset means a broken install, not a valid config
if ! grep -Eq '^[[:space:]]*model[[:space:]]*=' "${PRESET_FILE}"; then
    echo "[-] ${PRESET_FILE} defines no models (empty or damaged)."
    echo "    Re-run ./scripts/restore-trashcan.sh --skip-models to regenerate it."
    exit 1
fi

echo "======================================================================"
echo "     Starting TrashCanAI Optimized Model Router (2013 Mac Pro)        "
echo "======================================================================"
echo " Preset INI:    ${PRESET_FILE} ($(grep -c '^\[trash-' "${PRESET_FILE}") presets)"
echo " Max Loaded:    ${MODELS_MAX} (auto-swaps optimal VRAM/RAM setup)"
echo " Host/Port:     http://${HOST}:${PORT}"
echo " Auth:          ${AUTH_DESC}"
echo "======================================================================"

exec "${SERVER_BIN}" \
    --models-preset "${PRESET_FILE}" \
    --models-max "${MODELS_MAX}" \
    --host "${HOST}" \
    --port "${PORT}" \
    --metrics \
    "${AUTH_ARGS[@]}"
