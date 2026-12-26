#!/bin/sh
# install-desktop.sh — install the Xfce/TigerVNC/noVNC packages used by g4f
# sandboxes. Shared by Polli's bootstrap and the Android PRoot container.
#
# Usage:
#   G4F_DESKTOP_PACKAGES="xfce4 tigervnc-standalone-server novnc dbus-x11 procps" \
#   G4F_DESKTOP_REPAIR=1 \
#   G4F_DESKTOP_NOVNC_ASSETS=/g4f-scripts/novnc \
#       install-desktop.sh
#
# Environment:
#   G4F_DESKTOP_PACKAGES       Package list (default: Polli's Xfce stack)
#   G4F_DESKTOP_REPAIR=1       Clear apt/dpkg locks, repair dpkg state and
#                              rewrite /etc/resolv.conf before each apt step
#   G4F_DESKTOP_NOVNC_ASSETS   Optional directory copied over /usr/share/novnc
#   G4F_DESKTOP_UPDATE_ATTEMPTS  apt-get update retries (default: 3)
#   G4F_DESKTOP_INSTALL_ATTEMPTS apt-get install retries (default: 2)
#   G4F_DESKTOP_LOG_PREFIX     Log prefix (default: [g4f-desktop])
#   G4F_DESKTOP_LOCK_FILE      Provisioning flock (default below; shared
#                              with provision-base.sh so base and desktop
#                              provisioning never run apt concurrently)
#   G4F_DESKTOP_ETC_DIR        Account database dir (default: /etc; tests)
#   G4F_DESKTOP_VAR_DIR        dpkg/apt state root (default: /var; tests)
#   G4F_DESKTOP_RETRY_SLEEP    Seconds between retries (default: 5; tests)
#   G4F_DESKTOP_ACCOUNT_LOCK_WAIT
#                              Seconds to wait for a live account-lock
#                              holder before treating it as stale (default: 5)
set -eu

DEFAULT_PACKAGES='xfce4-panel xfwm4 xfdesktop4 xfce4-settings xfce4-terminal dbus-x11 x11-xserver-utils x11-xkb-utils tigervnc-standalone-server fonts-dejavu-core fonts-noto-core fonts-noto-color-emoji librsvg2-common adwaita-icon-theme gtk-update-icon-cache procps'
PACKAGES="${G4F_DESKTOP_PACKAGES:-$DEFAULT_PACKAGES}"
REPAIR="${G4F_DESKTOP_REPAIR:-0}"
NOVNC_ASSETS="${G4F_DESKTOP_NOVNC_ASSETS:-}"
UPDATE_ATTEMPTS="${G4F_DESKTOP_UPDATE_ATTEMPTS:-3}"
INSTALL_ATTEMPTS="${G4F_DESKTOP_INSTALL_ATTEMPTS:-2}"
LOG_PREFIX="${G4F_DESKTOP_LOG_PREFIX:-[g4f-desktop]}"
LOCK_FILE="${G4F_DESKTOP_LOCK_FILE:-/var/lock/g4f-provision.lock}"
ETC_DIR="${G4F_DESKTOP_ETC_DIR:-/etc}"
VAR_DIR="${G4F_DESKTOP_VAR_DIR:-/var}"
RETRY_SLEEP="${G4F_DESKTOP_RETRY_SLEEP:-5}"
ACCOUNT_LOCK_WAIT="${G4F_DESKTOP_ACCOUNT_LOCK_WAIT:-5}"

export DEBIAN_FRONTEND=noninteractive

log() { printf '%s %s\n' "$LOG_PREFIX" "$*"; }

# Serialize provisioning: two apt/dpkg runs (base + desktop sessions, or a
# retried setup tap) race on dpkg and on the account databases, where a
# live groupadd lock makes novnc's postinst die with "cannot lock
# /etc/group". Hold one flock for the whole install; a second run waits
# instead of corrupting the first. Without flock (not in the Debian base)
# fall back to the old behaviour rather than failing the install.
acquire_provision_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || return 0
    # Probe in a subshell first: a failed exec redirection kills dash
    # even with ||, so only exec once the file is known creatable.
    ( >>"$LOCK_FILE" ) 2>/dev/null || return 0
    exec 9>"$LOCK_FILE"
    if ! flock -w 900 9; then
        log "another provisioning run is still active; giving up"
        exit 1
    fi
}

write_resolv() {
    rm -f "$ETC_DIR/resolv.conf"
    cat > "$ETC_DIR/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:5 attempts:3
EOF
}

clear_apt_locks() {
    rm -f "$VAR_DIR/lib/dpkg/lock-frontend" "$VAR_DIR/lib/dpkg/lock" \
        "$VAR_DIR/cache/apt/archives/lock"
}

# shadow-utils (groupadd/useradd in package postinsts, e.g. novnc creating
# the nova group) locks the account databases by hardlinking them to
# /etc/group.<pid> etc. A provisioning run killed by Android leaves that
# file behind, and PRoot pid reuse makes the next groupadd fail with
# "lock file already used", leaving the package unconfigured. Backup
# files (passwd-, group-, ...) are not locks; keep them.
account_locks_present() {
    for lock in "$ETC_DIR"/.pwd.lock "$ETC_DIR"/passwd.lock \
        "$ETC_DIR"/group.lock "$ETC_DIR"/shadow.lock \
        "$ETC_DIR"/gshadow.lock "$ETC_DIR"/subuid.lock \
        "$ETC_DIR"/subgid.lock "$ETC_DIR"/passwd.* "$ETC_DIR"/group.* \
        "$ETC_DIR"/shadow.* "$ETC_DIR"/gshadow.* "$ETC_DIR"/subuid.* \
        "$ETC_DIR"/subgid.*; do
        case ${lock##*.} in
            lock) [ -e "$lock" ] && return 0 ;;
            ''|*[!0-9]*) continue ;;
            *) [ -e "$lock" ] && return 0 ;;
        esac
    done
    return 1
}

clear_account_locks() {
    # A lock whose holder is still running (a groupadd outside our flock)
    # disappears on its own within moments; deleting it under the holder
    # would let two writers corrupt /etc/group. Wait briefly first, then
    # treat what remains as the stale leftover of a killed run.
    waited=0
    while account_locks_present && [ "$waited" -lt "$ACCOUNT_LOCK_WAIT" ]; do
        sleep 1
        waited=$((waited + 1))
    done
    rm -f "$ETC_DIR/.pwd.lock" "$ETC_DIR/passwd.lock" "$ETC_DIR/group.lock" \
        "$ETC_DIR/shadow.lock" "$ETC_DIR/gshadow.lock" \
        "$ETC_DIR/subuid.lock" "$ETC_DIR/subgid.lock"
    for lock in "$ETC_DIR"/passwd.* "$ETC_DIR"/group.* "$ETC_DIR"/shadow.* \
        "$ETC_DIR"/gshadow.* "$ETC_DIR"/subuid.* "$ETC_DIR"/subgid.*; do
        case ${lock##*.} in
            ''|*[!0-9]*) continue ;;
        esac
        rm -f "$lock"
    done
}

# novnc's postinst creates the nova group (groupadd -g 101 nova) and dies
# if the account lock is contended or stale, leaving novnc unconfigured.
# Create the group up front, while we hold the provisioning flock and can
# clear/wait out locks ourselves; the postinst then finds it and skips
# groupadd entirely. Best effort: if this fails, apt still gets its try.
ensure_nova_group() {
    case " $PACKAGES " in
        *' novnc '*) ;;
        *) return 0 ;;
    esac
    command -v getent >/dev/null 2>&1 || return 0
    command -v groupadd >/dev/null 2>&1 || return 0
    getent group nova >/dev/null 2>&1 && return 0
    clear_account_locks
    if groupadd -g 101 nova 2>/dev/null \
        || groupadd --system nova 2>/dev/null; then
        log "created nova group for novnc"
        return 0
    fi
    clear_account_locks
    groupadd -g 101 nova 2>/dev/null \
        || groupadd --system nova 2>/dev/null \
        || log "could not pre-create nova group; leaving it to novnc postinst"
}

# apt exits 0 with "already the newest version" even when a package is
# unpacked but unconfigured (its postinst died on the group lock), so an
# apt success alone does not prove the desktop installed. Verify dpkg
# state for every requested package; repair once via configure.
packages_configured() {
    command -v dpkg-query >/dev/null 2>&1 || return 0
    set -f
    for package in $PACKAGES; do
        status=$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null) \
            || status=''
        if [ "$status" != 'install ok installed' ]; then
            set +f
            log "$package is not configured (dpkg status: ${status:-unknown})"
            return 1
        fi
    done
    set +f
    return 0
}

verify_configured() {
    packages_configured && return 0
    if [ "$REPAIR" = 1 ]; then
        clear_account_locks
        dpkg --configure -a || true
        clear_account_locks
    else
        dpkg --configure -a || true
    fi
    packages_configured
}

repair_state() {
    clear_apt_locks
    clear_account_locks
    # Overlay-shipped apt lists expire (trixie-security InRelease is
    # valid one week); apt then rejects them before update can refresh.
    # Drop the snapshot; the update below fetches fresh live lists.
    find "$VAR_DIR/lib/apt/lists" -mindepth 1 -maxdepth 1 \
        ! -name auxfiles ! -name lock -exec rm -rf {} + 2>/dev/null || true
    write_resolv
    dpkg --configure -a || true
    apt-get -f install -y || true
}

prepare_resolv() {
    if [ "$REPAIR" = 1 ]; then
        write_resolv
    fi
}

acquire_provision_lock

if [ "$REPAIR" = 1 ]; then
    log "repairing dpkg state"
    repair_state
fi

log "updating apt package lists"
updated=0
attempt=1
while [ "$attempt" -le "$UPDATE_ATTEMPTS" ]; do
    prepare_resolv
    if apt-get update -qq; then
        updated=1
        break
    fi
    log "apt update failed ($attempt/$UPDATE_ATTEMPTS), retrying"
    attempt=$((attempt + 1))
    sleep "$RETRY_SLEEP"
done
if [ "$updated" != 1 ]; then
    log "apt update failed after $UPDATE_ATTEMPTS attempts; check the connection"
    exit 1
fi

ensure_nova_group

log "installing desktop packages"
installed=0
attempt=1
while [ "$attempt" -le "$INSTALL_ATTEMPTS" ]; do
    prepare_resolv
    set -f
    # Word splitting is intentional: G4F_DESKTOP_PACKAGES is a package list.
    # shellcheck disable=SC2086
    if apt-get install -y --no-install-recommends $PACKAGES; then
        set +f
        if verify_configured; then
            installed=1
            break
        fi
        log "desktop packages unpacked but not configured" \
            "($attempt/$INSTALL_ATTEMPTS), retrying"
    else
        set +f
        log "desktop package install failed ($attempt/$INSTALL_ATTEMPTS), retrying"
    fi
    if [ "$REPAIR" = 1 ]; then
        # A postinst may have died on a stale account lock (novnc's
        # groupadd); clear it so the configure retry can create the group.
        clear_account_locks
        ensure_nova_group
        dpkg --configure -a || true
        clear_account_locks
        prepare_resolv
        apt-get update -qq || true
    fi
    attempt=$((attempt + 1))
    sleep "$RETRY_SLEEP"
done
if [ "$installed" != 1 ]; then
    log "desktop package installation failed after $INSTALL_ATTEMPTS attempts"
    exit 1
fi
prepare_resolv

if [ -n "$NOVNC_ASSETS" ] && [ -d "$NOVNC_ASSETS" ]; then
    log "applying g4f noVNC UI"
    # Android ships a complete pinned/branded noVNC tree. Replace the stock
    # package directory so no old logos or client files survive the copy; a
    # partial overlay without vnc.html is still copied on top as before.
    if [ -f "$NOVNC_ASSETS/vnc.html" ]; then
        rm -rf /usr/share/novnc
    fi
    mkdir -p /usr/share/novnc
    cp -R "$NOVNC_ASSETS"/. /usr/share/novnc/
    chmod -R a+rX /usr/share/novnc
fi

log "desktop packages installed"
