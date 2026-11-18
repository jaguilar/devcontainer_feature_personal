#!/usr/bin/env bash
set -e

CONFIG_FILE="/usr/local/share/devcontainer-personal/config.env"
if [ -f "${CONFIG_FILE}" ]; then
    . "${CONFIG_FILE}"
fi

VAR_DIR="${VAR_DIR:-/var/lib/devcontainer-personal}"
ENABLE_GEMINI="${ENABLE_GEMINI:-true}"
ENABLE_CLAUDE="${ENABLE_CLAUDE:-true}"
ENABLE_OPENCODE="${ENABLE_OPENCODE:-true}"
ENABLE_PI="${ENABLE_PI:-true}"
ENABLE_GIT="${ENABLE_GIT:-true}"
ENABLE_JJ="${ENABLE_JJ:-true}"
PI_PROTECT_SETTINGS="${PI_PROTECT_SETTINGS:-true}"
PI_WRITABLE_PATHS="${PI_WRITABLE_PATHS:-agent/history,agent/sessions}"

# Determine target user and target home directory
if [ -n "${_REMOTE_USER:-}" ] && [ "${_REMOTE_USER}" != "root" ]; then
    TARGET_USER="${_REMOTE_USER}"
    TARGET_HOME="${_REMOTE_USER_HOME:-/home/${_REMOTE_USER}}"
elif [ -n "${REMOTE_USER:-}" ] && [ "${REMOTE_USER}" != "root" ]; then
    TARGET_USER="${REMOTE_USER}"
    TARGET_HOME="${REMOTE_USER_HOME:-/home/${REMOTE_USER}}"
elif [ "$(id -u)" -ne 0 ]; then
    TARGET_USER="$(id -un)"
    TARGET_HOME="${HOME}"
else
    # Running as root: check for standard non-root user in /etc/passwd (e.g. vscode, ubuntu, node)
    NON_ROOT_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd 2>/dev/null || true)
    if [ -n "${NON_ROOT_USER}" ]; then
        TARGET_USER="${NON_ROOT_USER}"
        TARGET_HOME=$(getent passwd "${NON_ROOT_USER}" | cut -d: -f6)
    else
        TARGET_USER="root"
        TARGET_HOME="${HOME:-/root}"
    fi
fi

TARGET_UID=$(id -u "${TARGET_USER}" 2>/dev/null || echo 0)
TARGET_GID=$(id -g "${TARGET_USER}" 2>/dev/null || echo 0)

# Full overlay setup (used for ~/.gemini, ~/.claude, ~/.config/opencode, and ~/.pi if PI_PROTECT_SETTINGS is false)
setup_overlay() {
    local NAME="$1"
    local TARGET_SUBDIR="${2:-.${NAME}}"
    local RO_DIR="${VAR_DIR}/ro-${NAME}"
    local VOL_DIR="${VAR_DIR}/volume-${NAME}"
    local TARGET_DIR="${TARGET_HOME}/${TARGET_SUBDIR}"

    echo "[personal-customizations] Configuring full overlay for ~/${TARGET_SUBDIR}..."

    # Ensure persistent named volume structure exists
    mkdir -p "${VOL_DIR}/upper" "${VOL_DIR}/work"
    chown -R "${TARGET_UID}:${TARGET_GID}" "${VOL_DIR}" 2>/dev/null || true
    chmod -R 775 "${VOL_DIR}" 2>/dev/null || true

    # Enforce read-only on host bind mount
    if [ -d "${RO_DIR}" ]; then
        mount -o remount,bind,ro "${RO_DIR}" 2>/dev/null || mount -o remount,ro "${RO_DIR}" 2>/dev/null || true
    fi

    # Determine lower directory
    local LOWER_DIR="${RO_DIR}"
    if [ ! -d "${LOWER_DIR}" ] || [ -z "$(ls -A "${LOWER_DIR}" 2>/dev/null)" ]; then
        mkdir -p "${VAR_DIR}/empty"
        LOWER_DIR="${VAR_DIR}/empty"
    fi

    # Ensure target directory in user home exists
    mkdir -p "${TARGET_DIR}"
    chown "${TARGET_UID}:${TARGET_GID}" "${TARGET_DIR}" 2>/dev/null || true

    if ! mountpoint -q "${TARGET_DIR}" 2>/dev/null; then
        local MOUNTED=false

        # Attempt 1: Linux kernel OverlayFS
        if mount -t overlay overlay \
            -o lowerdir="${LOWER_DIR}",upperdir="${VOL_DIR}/upper",workdir="${VOL_DIR}/work" \
            "${TARGET_DIR}" 2>/dev/null; then
            echo "[personal-customizations] Mounted ~/${TARGET_SUBDIR} using kernel OverlayFS."
            MOUNTED=true
        fi

        # Attempt 2: Userspace fuse-overlayfs
        if [ "${MOUNTED}" = "false" ] && command -v fuse-overlayfs >/dev/null 2>&1; then
            if fuse-overlayfs \
                -o lowerdir="${LOWER_DIR}",upperdir="${VOL_DIR}/upper",workdir="${VOL_DIR}/work" \
                "${TARGET_DIR}" 2>/dev/null; then
                echo "[personal-customizations] Mounted ~/${TARGET_SUBDIR} using fuse-overlayfs."
                MOUNTED=true
            fi
        fi

        # Attempt 3: Persistent volume sync + bind mount or symlink fallback
        if [ "${MOUNTED}" = "false" ]; then
            echo "[personal-customizations] OverlayFS not available; synchronizing host credentials to persistent volume..."
            if [ -d "${RO_DIR}" ] && [ "${RO_DIR}" != "${VAR_DIR}/empty" ]; then
                cp -an "${RO_DIR}"/. "${VOL_DIR}/upper/" 2>/dev/null || true
            fi
            chown -R "${TARGET_UID}:${TARGET_GID}" "${VOL_DIR}/upper" 2>/dev/null || true

            if mount --bind "${VOL_DIR}/upper" "${TARGET_DIR}" 2>/dev/null; then
                echo "[personal-customizations] Bind-mounted persistent volume to ${TARGET_DIR}."
            else
                rmdir "${TARGET_DIR}" 2>/dev/null || rm -rf "${TARGET_DIR}" 2>/dev/null || true
                ln -sfn "${VOL_DIR}/upper" "${TARGET_DIR}"
                echo "[personal-customizations] Symlinked ${TARGET_DIR} -> ${VOL_DIR}/upper."
            fi
        fi
    else
        echo "[personal-customizations] ~/${TARGET_SUBDIR} is already mounted."
    fi

    # Fix permissions for target user
    chown -R "${TARGET_UID}:${TARGET_GID}" "${VOL_DIR}/upper" "${TARGET_DIR}" 2>/dev/null || true

    # Mirror to /root if target user is not root
    if [ "${TARGET_HOME}" != "/root" ]; then
        local ROOT_TARGET="/root/${TARGET_SUBDIR}"
        mkdir -p "$(dirname "${ROOT_TARGET}")"
        if [ ! -e "${ROOT_TARGET}" ] && [ ! -L "${ROOT_TARGET}" ]; then
            ln -sf "${TARGET_DIR}" "${ROOT_TARGET}" 2>/dev/null || true
        fi
    fi

    # Convenience links for OpenCode
    if [ "${NAME}" = "opencode" ]; then
        if [ ! -e "${TARGET_HOME}/.opencode" ] && [ ! -L "${TARGET_HOME}/.opencode" ]; then
            ln -sf "${TARGET_DIR}" "${TARGET_HOME}/.opencode" 2>/dev/null || true
        fi
        if [ "${TARGET_HOME}" != "/root" ]; then
            if [ ! -e "/root/.opencode" ] && [ ! -L "/root/.opencode" ]; then
                ln -sf "/root/${TARGET_SUBDIR}" "/root/.opencode" 2>/dev/null || true
            fi
        fi
        mkdir -p "${TARGET_HOME}/.local/share"
        if [ ! -e "${TARGET_HOME}/.local/share/opencode" ] && [ ! -L "${TARGET_HOME}/.local/share/opencode" ]; then
            ln -sf "${TARGET_DIR}" "${TARGET_HOME}/.local/share/opencode" 2>/dev/null || true
        fi
        if [ "${TARGET_HOME}" != "/root" ]; then
            mkdir -p /root/.local/share
            if [ ! -e "/root/.local/share/opencode" ] && [ ! -L "/root/.local/share/opencode" ]; then
                ln -sf "/root/${TARGET_SUBDIR}" "/root/.local/share/opencode" 2>/dev/null || true
            fi
        fi
    fi
}

# Selective protection setup for ~/.pi (protects settings, only history/sessions writable)
setup_pi_protected() {
    local RO_DIR="${VAR_DIR}/ro-pi"
    local VOL_DIR="${VAR_DIR}/volume-pi"
    local TARGET_DIR="${TARGET_HOME}/.pi"

    echo "[personal-customizations] Configuring protected ~/.pi (read-only settings, writable history)..."

    # Enforce read-only on the host bind mount
    if [ -d "${RO_DIR}" ]; then
        mount -o remount,bind,ro "${RO_DIR}" 2>/dev/null || mount -o remount,ro "${RO_DIR}" 2>/dev/null || true
    fi

    # Temporarily ensure directories are writable for configuration
    chmod 755 "${TARGET_DIR}" "${TARGET_DIR}/agent" 2>/dev/null || true
    mkdir -p "${TARGET_DIR}/agent"
    mkdir -p "${VOL_DIR}/history" "${VOL_DIR}/sessions"

    # 1. Mirror top-level entries from host ro-pi
    if [ -d "${RO_DIR}" ]; then
        for item in "${RO_DIR}"/*; do
            [ -e "${item}" ] || continue
            local base="$(basename "${item}")"
            if [ "${base}" != "agent" ]; then
                ln -sfn "${item}" "${TARGET_DIR}/${base}"
            fi
        done

        # 2. Mirror agent entries (settings.json, bin, skills, extensions, etc.)
        if [ -d "${RO_DIR}/agent" ]; then
            for item in "${RO_DIR}/agent"/*; do
                [ -e "${item}" ] || continue
                local base="$(basename "${item}")"
                if [ "${base}" != "history" ] && [ "${base}" != "sessions" ]; then
                    if [ -e "${TARGET_DIR}/agent/${base}" ] && mountpoint -q "${TARGET_DIR}/agent/${base}" 2>/dev/null; then
                        continue
                    fi
                    ln -sfn "${item}" "${TARGET_DIR}/agent/${base}"
                fi
            done
        fi
    fi

    # Bind mount settings.json read-only so even root cannot write
    if [ -e "${TARGET_DIR}/agent/settings.json" ]; then
        if ! mountpoint -q "${TARGET_DIR}/agent/settings.json" 2>/dev/null; then
            mount --bind "${TARGET_DIR}/agent/settings.json" "${TARGET_DIR}/agent/settings.json" 2>/dev/null || true
            mount -o remount,bind,ro "${TARGET_DIR}/agent/settings.json" 2>/dev/null || true
        fi
    fi

    # 3. Setup persistent writable history
    if [ -d "${RO_DIR}/agent/history" ]; then
        cp -an "${RO_DIR}/agent/history"/. "${VOL_DIR}/history/" 2>/dev/null || true
    fi
    chown -R "${TARGET_UID}:${TARGET_GID}" "${VOL_DIR}/history" 2>/dev/null || true
    chmod -R 775 "${VOL_DIR}/history" 2>/dev/null || true
    ln -sfn "${VOL_DIR}/history" "${TARGET_DIR}/agent/history"

    # 4. Setup persistent writable sessions
    if [ -d "${RO_DIR}/agent/sessions" ]; then
        cp -an "${RO_DIR}/agent/sessions"/. "${VOL_DIR}/sessions/" 2>/dev/null || true
    fi
    chown -R "${TARGET_UID}:${TARGET_GID}" "${VOL_DIR}/sessions" 2>/dev/null || true
    chmod -R 775 "${VOL_DIR}/sessions" 2>/dev/null || true
    ln -sfn "${VOL_DIR}/sessions" "${TARGET_DIR}/agent/sessions"

    # 5. Lock down directory permissions on ~/.pi and ~/.pi/agent to prevent adding, deleting, or altering settings
    chown root:root "${TARGET_DIR}" "${TARGET_DIR}/agent" 2>/dev/null || true
    chmod 555 "${TARGET_DIR}" "${TARGET_DIR}/agent" 2>/dev/null || true

    # Mirror to /root if target user is not root
    if [ "${TARGET_HOME}" != "/root" ]; then
        mkdir -p /root
        if [ ! -e "/root/.pi" ] && [ ! -L "/root/.pi" ]; then
            ln -sf "${TARGET_DIR}" "/root/.pi" 2>/dev/null || true
        fi
    fi

    echo "[personal-customizations] Protected ~/.pi configured successfully."
}

# Copy user-level Git configuration (~/.gitconfig and ~/.config/git) from staged host copy
setup_git_config() {
    local RO_DIR="${VAR_DIR}/ro-git"

    echo "[personal-customizations] Configuring user-level Git configuration..."

    if [ -f "${RO_DIR}/.gitconfig" ]; then
        cp -f "${RO_DIR}/.gitconfig" "${TARGET_HOME}/.gitconfig" 2>/dev/null || true
        chown "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.gitconfig" 2>/dev/null || true
        chmod 644 "${TARGET_HOME}/.gitconfig" 2>/dev/null || true

        if [ "${TARGET_HOME}" != "/root" ]; then
            mkdir -p /root
            cp -f "${RO_DIR}/.gitconfig" /root/.gitconfig 2>/dev/null || true
            chmod 644 /root/.gitconfig 2>/dev/null || true
        fi
    fi

    if [ -d "${RO_DIR}/.config/git" ] && [ -n "$(ls -A "${RO_DIR}/.config/git" 2>/dev/null)" ]; then
        mkdir -p "${TARGET_HOME}/.config/git"
        cp -rf "${RO_DIR}/.config/git/." "${TARGET_HOME}/.config/git/" 2>/dev/null || true
        chown "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.config" 2>/dev/null || true
        chown -R "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.config/git" 2>/dev/null || true

        if [ "${TARGET_HOME}" != "/root" ]; then
            mkdir -p /root/.config/git
            cp -rf "${RO_DIR}/.config/git/." /root/.config/git/ 2>/dev/null || true
        fi
    fi
}

# Copy user-level Jujutsu configuration (~/.config/jj and ~/.jjconfig.toml) from staged host copy
setup_jj_config() {
    local RO_DIR="${VAR_DIR}/ro-jj"

    echo "[personal-customizations] Configuring user-level Jujutsu (jj) configuration..."

    mkdir -p "${TARGET_HOME}/.config/jj"
    if [ -d "${RO_DIR}/.config/jj" ] && [ -n "$(ls -A "${RO_DIR}/.config/jj" 2>/dev/null)" ]; then
        cp -rf "${RO_DIR}/.config/jj/." "${TARGET_HOME}/.config/jj/" 2>/dev/null || true
    fi
    chown "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.config" 2>/dev/null || true
    chown -R "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.config/jj" 2>/dev/null || true

    if [ -f "${RO_DIR}/.jjconfig.toml" ]; then
        cp -f "${RO_DIR}/.jjconfig.toml" "${TARGET_HOME}/.jjconfig.toml" 2>/dev/null || true
        chown "${TARGET_UID}:${TARGET_GID}" "${TARGET_HOME}/.jjconfig.toml" 2>/dev/null || true
        chmod 644 "${TARGET_HOME}/.jjconfig.toml" 2>/dev/null || true
    fi

    if [ "${TARGET_HOME}" != "/root" ]; then
        mkdir -p /root/.config/jj
        if [ -d "${RO_DIR}/.config/jj" ] && [ -n "$(ls -A "${RO_DIR}/.config/jj" 2>/dev/null)" ]; then
            cp -rf "${RO_DIR}/.config/jj/." /root/.config/jj/ 2>/dev/null || true
        fi
        if [ -f "${RO_DIR}/.jjconfig.toml" ]; then
            cp -f "${RO_DIR}/.jjconfig.toml" /root/.jjconfig.toml 2>/dev/null || true
            chmod 644 /root/.jjconfig.toml 2>/dev/null || true
        fi
    fi
}

# If running as non-root and sudo is available, elevate to perform mounts
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        sudo "$0" --setup-only || true
    fi
else
    # Running as root: stage available directories from host-home if present
    HOST_HOME="${VAR_DIR}/host-home"
    if mountpoint -q "${HOST_HOME}" 2>/dev/null || [ -d "${HOST_HOME}" ]; then
        if [ "${ENABLE_GEMINI}" = "true" ] && [ -d "${HOST_HOME}/.gemini" ]; then
            mkdir -p "${VAR_DIR}/ro-gemini"
            mount --bind "${HOST_HOME}/.gemini" "${VAR_DIR}/ro-gemini" 2>/dev/null || true
            mount -o remount,ro,bind "${VAR_DIR}/ro-gemini" 2>/dev/null || true
        fi

        if [ "${ENABLE_CLAUDE}" = "true" ] && [ -d "${HOST_HOME}/.claude" ]; then
            mkdir -p "${VAR_DIR}/ro-claude"
            mount --bind "${HOST_HOME}/.claude" "${VAR_DIR}/ro-claude" 2>/dev/null || true
            mount -o remount,ro,bind "${VAR_DIR}/ro-claude" 2>/dev/null || true
        fi

        if [ "${ENABLE_OPENCODE}" = "true" ]; then
            if [ -d "${HOST_HOME}/.config/opencode" ]; then
                mkdir -p "${VAR_DIR}/ro-opencode"
                mount --bind "${HOST_HOME}/.config/opencode" "${VAR_DIR}/ro-opencode" 2>/dev/null || true
                mount -o remount,ro,bind "${VAR_DIR}/ro-opencode" 2>/dev/null || true
            elif [ -d "${HOST_HOME}/.opencode" ]; then
                mkdir -p "${VAR_DIR}/ro-opencode"
                mount --bind "${HOST_HOME}/.opencode" "${VAR_DIR}/ro-opencode" 2>/dev/null || true
                mount -o remount,ro,bind "${VAR_DIR}/ro-opencode" 2>/dev/null || true
            fi
        fi

        if [ "${ENABLE_PI}" = "true" ] && [ -d "${HOST_HOME}/.pi" ]; then
            mkdir -p "${VAR_DIR}/ro-pi"
            mount --bind "${HOST_HOME}/.pi" "${VAR_DIR}/ro-pi" 2>/dev/null || true
            mount -o remount,ro,bind "${VAR_DIR}/ro-pi" 2>/dev/null || true
        fi

        if [ "${ENABLE_GIT}" = "true" ]; then
            mkdir -p "${VAR_DIR}/ro-git"
            if [ -f "${HOST_HOME}/.gitconfig" ]; then
                cp -fL "${HOST_HOME}/.gitconfig" "${VAR_DIR}/ro-git/.gitconfig" 2>/dev/null || true
            fi
            if [ -d "${HOST_HOME}/.config/git" ]; then
                mkdir -p "${VAR_DIR}/ro-git/.config/git"
                cp -rfL "${HOST_HOME}/.config/git/." "${VAR_DIR}/ro-git/.config/git/" 2>/dev/null || true
            fi
        fi

        if [ "${ENABLE_JJ}" = "true" ]; then
            mkdir -p "${VAR_DIR}/ro-jj"
            if [ -d "${HOST_HOME}/.config/jj" ]; then
                mkdir -p "${VAR_DIR}/ro-jj/.config/jj"
                cp -rfL "${HOST_HOME}/.config/jj/." "${VAR_DIR}/ro-jj/.config/jj/" 2>/dev/null || true
            fi
            if [ -f "${HOST_HOME}/.jjconfig.toml" ]; then
                cp -fL "${HOST_HOME}/.jjconfig.toml" "${VAR_DIR}/ro-jj/.jjconfig.toml" 2>/dev/null || true
            fi
        fi

        # Immediately unmount host-home so no extraneous host files remain in container
        if mountpoint -q "${HOST_HOME}" 2>/dev/null; then
            umount -l "${HOST_HOME}" 2>/dev/null || true
        fi
        rmdir "${HOST_HOME}" 2>/dev/null || true
    fi

    # Perform mount setups
    if [ "${ENABLE_GEMINI}" = "true" ]; then
        setup_overlay "gemini"
    fi

    if [ "${ENABLE_CLAUDE}" = "true" ]; then
        setup_overlay "claude"
    fi

    if [ "${ENABLE_OPENCODE}" = "true" ]; then
        setup_overlay "opencode" ".config/opencode"
    fi

    if [ "${ENABLE_PI}" = "true" ]; then
        if [ "${PI_PROTECT_SETTINGS}" = "true" ]; then
            setup_pi_protected
        else
            setup_overlay "pi"
        fi
    fi

    if [ "${ENABLE_GIT}" = "true" ]; then
        setup_git_config
    fi

    if [ "${ENABLE_JJ}" = "true" ]; then
        setup_jj_config
    fi
fi

# Exit if internal helper invocation
if [ "${1:-}" = "--setup-only" ]; then
    exit 0
fi

# Hand over execution to container command
if [ $# -gt 0 ]; then
    exec "$@"
else
    exec /bin/sh
fi
