#!/usr/bin/env bash
set -euo pipefail

volume=/var/lib/ai-clis/codex
# The devcontainer may remap the remote user's UID after the image build.
if [ ! -O "$volume" ]; then
    elevate=()
    if [ "$(id -u)" -ne 0 ]; then
        elevate=(sudo)
    fi
    "${elevate[@]}" chown -R "$(id -u):$(id -g)" "$volume"
fi

if [ ! "$HOME/.codex" -ef "$volume" ]; then
    # Only replace an empty directory left by the base image.
    if [ -d "$HOME/.codex" ]; then
        rmdir "$HOME/.codex"
    fi
    ln -sT "$volume" "$HOME/.codex"
fi
