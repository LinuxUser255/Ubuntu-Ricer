#!/usr/bin/env bash
# ubuntu-ricer.sh — rice a stock Ubuntu (GNOME) VM in one run
#
# WHAT IT DOES (modules, in run order)
#   • deps        apt packages the zshrc relies on: zsh plugins, ripgrep, fzf, bat,
#                 jq, tmux, ranger, nmap, xclip/wl-clipboard, … (enables "universe")
#   • zsh         replaces ~/.zshrc with the repo zshrc and verifies the result
#                 (old one → ~/.zshrc.bak.<timestamp>), creates an empty
#                 ~/.zshrc.local (0600) for secrets, sets zsh as login shell if it
#                 isn't already. zsh itself must already be installed (VM image).
#   • fff         installs the fff script → /usr/local/bin/fff
#   • fastfetch   builds fastfetch from source → /usr/local/bin/fastfetch
#   • keys        Win+Ctrl+→ / Win+Ctrl+← = workspace right / left
#                 (removes that combo from any other GNOME action first)
#   • workspaces  4 fixed workspaces (GNOME dynamic workspaces switched off)
#   • extensions  creates ~/Projects, clones CanaryAgent, Anonymizer and customizer
#                 into it, installs JDK 21 and builds each jar with its Gradle wrapper
#   • nvim        Neovim + config via the LinuxUser255/nvim installer (interactive)
#   • burp        runs burpsuite_pro_installer.sh from your Desktop (interactive)
#
# BEFORE YOU RUN
#   • Log into the GNOME desktop and open a terminal there
#     (keys + workspaces need the session bus; nvim + burp need a TTY/display).
#   • Run as your normal user, NOT root — sudo is called where needed.
#   • Put burpsuite_pro_installer.sh on the Desktop (or set BURP_INSTALLER).
#   • Needs internet: apt, GitHub (zshrc, fff, fastfetch, nvim installer,
#     extensions) and services.gradle.org / Maven Central (extension builds).
#   • Optional: a GitHub SSH key on the VM. Without one the extensions are
#     cloned over HTTPS instead (works while the repos are public).
#
# USAGE
#   ./ubuntu-ricer.sh                     # every module, in the order above
#   ./ubuntu-ricer.sh keys workspaces     # only these modules, in the order given
#   ./ubuntu-ricer.sh extensions          # only clone/update + build the extensions
#   ./ubuntu-ricer.sh burp                # only run the Burp installer
#   ./ubuntu-ricer.sh -h                  # print this help
#
# OPTIONS (environment variables)
#   DRY_RUN=1            print every change, make none
#   DEBUG=1              extra trace output
#   FORCE=1              re-run the nvim / burp installers even if already installed
#   WS_COUNT=6           number of workspaces                (default 4)
#   FASTFETCH_TAG=2.70.0 pin a fastfetch release             (default latest)
#   ZSHRC_SRC=/path      install this zshrc file             (see below)
#   PROJECTS_DIR=/path   where the extensions are cloned     (default ~/Projects)
#   BURP_INSTALLER=/path Burp installer location             (default: Desktop)
#   BURP_ARGS='-q'       arguments passed to the Burp installer
#
# WHICH ZSHRC GETS INSTALLED (first match wins)
#   1. $ZSHRC_SRC, if set
#   2. zshrc-ubuntu-hacking in the same directory as this script (repo clone)
#   3. download: LinuxUser255/Ubuntu-Ricer, main branch, zshrc-ubuntu-hacking
#   • The file is syntax-checked (zsh -n) before it replaces ~/.zshrc.
#
# AFTER IT FINISHES
#   • Log out and back in → zsh becomes the login shell.
#   • Open nvim once so it installs its plugins.
#   • Load the built jars in Burp: Extensions → Installed → Add (paths are
#     printed by the extensions module).
#   • Secrets / per-machine env go in ~/.zshrc.local (sourced last, untracked).
#
# GOOD TO KNOW
#   • Idempotent: every module checks state first, so re-running is safe.
#   • A skipped module (no GNOME session, Burp installer missing) is listed at
#     the end; fix the cause and re-run just that module.
#   • The nvim installer runs `apt full-upgrade` and compiles Neovim (slow);
#     an existing ~/.config/nvim is backed up first.
#   • The fastfetch build log lands in ~/fastfetch-build.log if the build fails.
#   • Re-running `extensions` fast-forwards existing clones, then rebuilds.
#     A failed build leaves its log at ~/Projects/<name>-build.log.
#   • First extension build is slow: each Gradle wrapper downloads its own Gradle.

set -Eeuo pipefail
IFS=$'\n\t'
trap 'err "failed in ${FUNCNAME[0]:-main} (line $LINENO): $BASH_COMMAND"' ERR

# Style notes:
#   • No subshells: command output is written to a file in $WORK and read
#     back with builtins (read / mapfile / printf -v) instead of $(...).
#   • Process-level parallelism: downloads and the fastfetch clone run as
#     background jobs while apt works; `wait` collects them.

# ───────────────────────── config ─────────────────────────
ZSHRC_NAME="zshrc-ubuntu-hacking"
ZSHRC_URL="https://raw.githubusercontent.com/LinuxUser255/Ubuntu-Ricer/main/zshrc-ubuntu-hacking"
NVIM_INSTALLER_URL="https://raw.githubusercontent.com/LinuxUser255/nvim/refs/heads/main/install-fast-improved.sh"
FFF_URL="https://raw.githubusercontent.com/LinuxUser255/ShellScripting/refs/heads/main/ShortCuts/fff"
FASTFETCH_REPO="https://github.com/fastfetch-cli/fastfetch.git"
FASTFETCH_TAG="${FASTFETCH_TAG:-latest}"
WM_SCHEMA="org.gnome.desktop.wm.keybindings"
WS_LEFT='<Super><Control>Left'     # Win + Ctrl + ←
WS_RIGHT='<Super><Control>Right'   # Win + Ctrl + →
WS_COUNT="${WS_COUNT:-4}"          # fixed number of workspaces
BURP_INSTALLER_NAME="burpsuite_pro_installer.sh"

# Burp extensions: "<clone url>|<gradle task>|<built jar, relative glob>"
PROJECTS_DIR="${PROJECTS_DIR:-$HOME/Projects}"
EXT_JDK_PKG=openjdk-21-jdk         # all three build with a Java 21 toolchain
EXT_REPOS=(
  "git@github.com:LinuxUser255/CanaryAgent.git|shadowJar|build/libs/*-all.jar"
  "git@github.com:LinuxUser255/Anonymizer.git|shadowJar|build/libs/*-all.jar"
  "git@github.com:LinuxUser255/customizer.git|jar|releases/*.jar"
)

# what the zshrc expects to exist, plus ripgrep (zsh itself ships with the VM image)
APT_PKGS=(
  git curl ca-certificates python3
  zsh-syntax-highlighting zsh-autosuggestions command-not-found
  ripgrep fzf bat xclip wl-clipboard jq unzip zstd tmux ranger less
  nmap net-tools wireless-tools ufw
)

FASTFETCH_BUILD_PKGS=(build-essential cmake pkg-config git)

# optional: each one enables more fastfetch modules; missing ones are skipped
FASTFETCH_OPT_PKGS=(
  libpci-dev libvulkan-dev libwayland-dev libxrandr-dev libxcb-randr0-dev
  libdconf-dev libdbus-1-dev libmagickcore-dev libsqlite3-dev libegl-dev
  libglx-dev ocl-icd-opencl-dev libnm-dev libpulse-dev libdrm-dev
  libchafa-dev libelf-dev zlib1g-dev
)

MODULES=(deps zsh fff fastfetch keys workspaces extensions nvim burp)

# private scratch dir; mkdir (not -p) fails if the path already exists
printf -v WORK '%s/ubuntu-ricer.%s.%s' "${TMPDIR:-/tmp}" "$$" "${SRANDOM:-$RANDOM}"
declare -A BG_PID=()   # name → pid of a background job
declare -a SKIPPED=()  # "module: reason" for anything that could not run
APT_READY=0

# directory this script lives in (a zshrc sitting next to it is preferred)
SELF_DIR=${BASH_SOURCE[0]%/*}
[[ $SELF_DIR == "${BASH_SOURCE[0]}" ]] && SELF_DIR=.

# ───────────────────────── helpers ─────────────────────────
# log / warn / err <msg...>
#   Coloured status lines: [+] info (stdout), [!] warning and [x] error (stderr).
#   `local IFS=' '` makes "$*" join its arguments with spaces despite the global IFS.
log() {
        local IFS=' '
        printf '\e[32m[+]\e[0m %s\n' "$*"
}

warn() {
        local IFS=' '
        printf '\e[33m[!]\e[0m %s\n' "$*" >&2
}

err() {
        local IFS=' '
        printf '\e[31m[x]\e[0m %s\n' "$*" >&2
}

# die <msg...>
#   Print an error and abort the whole run with exit status 1.
die() {
        err "$@"
        exit 1
}

# debug <msg...>
#   Trace line, printed only when DEBUG=1.
debug() {
        [[ ${DEBUG:-0} == 1 ]] || return 0

        local IFS=' '
        printf '\e[36m[DEBUG]\e[0m %s\n' "$*" >&2
}

# run <cmd...>
#   The single gate for anything that changes the system:
#   executes the command, or only prints it when DRY_RUN=1.
run() {
        local IFS=' '
        if [[ ${DRY_RUN:-0} == 1 ]]; then
            printf '  DRY: %s\n' "$*" >&2
            return 0
        fi
        debug "exec: $*"
        "$@"
}

# did <msg...>
#   Report a completed action; silent under DRY_RUN, where nothing really happened.
did() {
        [[ ${DRY_RUN:-0} == 1 ]] || log "$@"
        return 0
}

# skip <module> <reason>
#   A module (or part of one) could not run: warn now and remember the reason,
#   so main() can list every skip again at the end instead of aborting the run.
skip() {
        warn "  $2 — skipping"
        SKIPPED+=("$1: $2")
}

# has <command>
#   True if the command exists on PATH.
has() {
        command -v "$1" > /dev/null 2>&1
}

# stamp <var>
#   Store a sortable timestamp (2026-12-01-143000) in <var>, used for backup names.
#   Uses printf's builtin strftime, so no `date` process is forked.
stamp() {
        printf -v "$1" '%(%F-%H%M%S)T' -1
}

# capture <var> <cmd...>
#   Run a command and store the first line of its stdout in <var> (stderr dropped).
#   Replaces var=$(cmd) without a subshell; returns 1 if the command fails.
capture() {
        local -n _cap_out=$1
        shift
        _cap_out=
        "$@" > "$WORK/capture" 2> /dev/null || return 1
        IFS= read -r _cap_out < "$WORK/capture" || :
}

# cpus <var>
#   Store the CPU count in <var> for parallel builds.
#   Read from /sys instead of forking nproc: "0-3" → 4.
cpus() {
        local -n _cpus=$1
        local online
        IFS= read -r online < /sys/devices/system/cpu/online || online=0-1
        _cpus=$(( ${online##*[-,]} + 1 ))
}

# usage
#   Print this file's leading comment block as the help text (-h / --help).
usage() {
        local line
        while IFS= read -r line; do
            case $line in
                '#!'*) continue ;;
                '#'*)  line=${line#\#}; printf '%s\n' "${line# }" ;;
                *)     break ;;
            esac
        done < "$0"
}

# cleanup
#   EXIT trap: kill background jobs that are still running and delete the scratch dir.
cleanup() {
        local pid

        for pid in "${BG_PID[@]}"; do
            kill "$pid" 2> /dev/null || :
        done

        [[ -d $WORK ]] && rm -rf -- "$WORK"

        return 0
}

# ── downloads: started early as background jobs, collected on demand ──
# prefetch <name> <url>
#   Start downloading <url> to $WORK/<name> as a background job and return at once.
#   A second call for the same name is a no-op.
prefetch() {
        [[ -n ${BG_PID[$1]:-} || -s $WORK/$1 ]] && return 0

        curl -fsSL --retry 2 -o "$WORK/$1" "$2" &
        BG_PID[$1]=$!
        debug "prefetch $1 (pid ${BG_PID[$1]})"
}

# await <name> <url>
#   Block until that download has finished (starting it if needed), then make sure
#   it is a real file: not empty, and not an HTML error page served with status 200.
await() {
        local name=$1 url=$2 head=
        prefetch "$name" "$url"

        if [[ -n ${BG_PID[$name]:-} ]]; then
            wait "${BG_PID[$name]}" || die "download failed: $url"
            unset 'BG_PID[$name]'
        fi

        [[ -s $WORK/$name ]] || die "empty download: $url"
        IFS= read -r -N 256 head < "$WORK/$name" || :
        head=${head,,}

        if [[ $head == *'<!doctype html'* || $head == *'<html'* ]]; then
            die "got an HTML page, not a file: $url"
        fi
}

# zshrc_local <var>
#   Decide where the zshrc comes from. Sets <var> to a local file path
#   ($ZSHRC_SRC, else the copy beside this script) or to "" meaning "download it".
zshrc_local() {
        local -n _zl=$1
        _zl=

        if [[ -n ${ZSHRC_SRC:-} ]]; then
            [[ -f $ZSHRC_SRC ]] || die "ZSHRC_SRC is not a file: $ZSHRC_SRC"
            _zl=$ZSHRC_SRC
        elif [[ -f $SELF_DIR/$ZSHRC_NAME ]]; then
            _zl=$SELF_DIR/$ZSHRC_NAME
        fi

        return 0
}

# ── git / GitHub ──

# github_ssh_ok
#   Succeeds only if this machine can authenticate to GitHub over SSH.
#   BatchMode + timeout: never prompts, never hangs; a new host key is accepted.
github_ssh_ok() {
        ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
            git@github.com > "$WORK/ssh-check" 2>&1 || :
        grep -q 'successfully authenticated' "$WORK/ssh-check"
}

# ext_fetch <url> <dir>
#   Clone the repo, or fast-forward it if <dir> is already a clone.
#   Meant to run as a background job; the caller collects it with `wait`.
ext_fetch() {
        if [[ -d $2/.git ]]; then
            git -C "$2" pull -q --ff-only
        else
            git clone -q -- "$1" "$2"
        fi
}

# ── apt ──
# apt_refresh
#   Run `apt-get update` once per run and cache every package name apt knows,
#   so later existence checks are a file lookup instead of an apt call.
apt_refresh() {
        (( APT_READY )) && return 0

        run sudo apt-get update -qq
        apt-cache pkgnames > "$WORK/pkgnames"
        APT_READY=1
}

# apt_has <pkg>
#   True if apt knows a package with exactly this name (uses the cached list).
apt_has() {
        grep -qxF -- "$1" "$WORK/pkgnames"
}

# apt_install <pkg...>
#   Install the packages that exist in this Ubuntu release and only warn about
#   the rest, so one renamed or missing package cannot fail the whole run.
#   Non-interactive: existing /etc config files are always kept.
apt_install() {
        local p list
        local -a found=() miss=()
        local -A ok=()
        apt_refresh
        printf '%s\n' "$@" > "$WORK/want"
        grep -xFf "$WORK/want" "$WORK/pkgnames" > "$WORK/found" || :
        mapfile -t found < "$WORK/found"

        for p in "${found[@]}"; do
            ok[$p]=1
        done

        for p in "$@"; do
            # if package $p is not a key in the ok map, append it to the miss array.
            [[ -n ${ok[$p]:-} ]] || miss+=("$p")
        done

        # confdef/confold: never stop on a changed /etc config file — keep the existing one
        if (( ${#found[@]} )); then
            run sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
                -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "${found[@]}"
        fi

        if (( ${#miss[@]} )); then
            printf -v list '%s ' "${miss[@]}"
            warn "  not in apt, skipped: ${list% }"
        fi

        return 0
}

# ── GNOME keybinding helpers (pure bash, no python) ──
# ws_dir <binding> <var>
#   Classify one GNOME key binding. Sets <var> to "left" or "right" when it is
#   exactly Super+Ctrl+Left/Right (any modifier order or spelling), else to "".
ws_dir() {
        local -n _dir=$2
        local b=${1,,} m ctrl=0 super=0 other=0 re='^<([a-z0-9_]+)>(.*)$'
        _dir=

        while [[ $b =~ $re ]]; do
            m=${BASH_REMATCH[1]}
            b=${BASH_REMATCH[2]}
            case $m in
                primary|ctrl|control) ctrl=1 ;;
                super)                super=1 ;;
                *)                    other=1 ;;
            esac
        done

        if (( ctrl && super && !other )) && [[ $b == left || $b == right ]]; then
            _dir=$b
        fi

        return 0
}

# parse_list <gvariant> <array>
#   Parse gsettings' string-list output into a bash array: "['a', 'b']" → (a b).
#   Returns 1 for anything that is not a plain string list, so callers can skip it.
parse_list() {
        local v=$1 sep="', '"
        local -n _items=$2
        _items=()
        v=${v#@as }

        [[ $v == '['*']' ]] || return 1

        v=${v:1:${#v}-2}

        [[ -z $v ]] && return 0

        [[ $v == "'"*"'" && $v != *'"'* ]] || return 1

        # remove the first and last character of v.
        # In parse_list it runs twice:
        # once to strip [ and ], then again to strip the outer ' quotes.
        v=${v:1:${#v}-2}

        while [[ $v == *"$sep"* ]]; do
            _items+=("${v%%"$sep"*}")
            v=${v#*"$sep"}
        done

        _items+=("$v")
}

# fmt_list <var> <items...>
#   The reverse of parse_list: bash arguments → "['a', 'b']" in <var>.
fmt_list() {
        local -n _gv=$1
        local item out=
        shift

        for item in "$@"; do
            out+="${out:+, }'$item'"
        done

        _gv="[$out]"
}

# gs_put <schema> <key> <items...>
#   Write a string-list key (a set of key bindings) and print what was set.
gs_put() {
        local schema=$1 key=$2 gv
        shift 2
        fmt_list gv "$@"
        printf '      %s %s = %s\n' "$schema" "$key" "$gv"
        run gsettings set "$schema" "$key" "$gv"
}

# gs_set <schema> <key> <value>
#   Write a scalar key (number / boolean), but only if the current value differs.
gs_set() {
        local cur
        capture cur gsettings get "$1" "$2" || die "gsettings get $1 $2 failed"

        if [[ $cur == "$3" ]]; then
            printf '      %s %s: already %s\n' "$1" "$2" "$3"
        else
            printf '      %s %s = %s (was %s)\n' "$1" "$2" "$3" "$cur"
            run gsettings set "$1" "$2" "$3"
        fi
}

# gnome_ready <module> <schema...>
#   Pre-flight for every gsettings module: gsettings exists, the schemas exist and
#   a desktop session bus is reachable. Otherwise records a skip and returns 1,
#   because writes made without the session bus are silently lost.
gnome_ready() {
        local mod=$1 s
        shift

        if ! has gsettings; then
            skip "$mod" "gsettings not found (not a GNOME desktop)"
            return 1
        fi

        gsettings list-schemas > "$WORK/schemas"
        for s in "$@"; do
            if ! grep -qxF "$s" "$WORK/schemas"; then
                skip "$mod" "GNOME schema $s missing"
                return 1
            fi
        done

        # gsettings needs the desktop's session bus; without it, changes are silently lost
        if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} && -S /run/user/$UID/bus ]]; then
            export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UID/bus"
        fi

        if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
            skip "$mod" "no desktop session bus (log into the desktop, re-run: $0 $mod)"
            return 1
        fi

        return 0
}

# ───────────────────────── modules ─────────────────────────
# deps
#   Enable the "universe" repository if needed, then install APT_PKGS:
#   everything the zshrc's aliases, functions and plugins call.
mod_deps() {
        local sevenzip=p7zip-full
        log "apt packages (incl. ripgrep)"

        if ! grep -rqsw universe /etc/apt/sources.list /etc/apt/sources.list.d/; then
            log "  enabling the universe repository"
            run sudo apt-get install -y -qq software-properties-common
            run sudo add-apt-repository -y universe
            APT_READY=0
        fi

        apt_refresh

        # 7zip on 24.04+, p7zip-full before
        apt_has 7zip && sevenzip=7zip
        apt_install "${APT_PKGS[@]}" "$sevenzip"
}

# zsh
#   Replace ~/.zshrc with the custom zshrc and prove it worked:
#     1. take the zshrc from a local file or download it, and syntax-check it
#     2. move any existing ~/.zshrc (file or symlink) to a timestamped backup
#     3. install the new file, then byte-compare it with the source
#   Also creates ~/.zshrc.local and makes zsh the login shell if it isn't already.
#   zsh itself is expected to be part of the VM image and is not installed here.
mod_zsh() {
        local pwline bak src zsh_path=/usr/bin/zsh rc=$HOME/.zshrc
        log "zshrc → ~/.zshrc (replace + verify)"
        has zsh || die "zsh not found — the VM image should ship it (sudo apt install zsh, then re-run)"
        zshrc_local src

        if [[ -n $src ]]; then
            log "  source: $src"
            cp -- "$src" "$WORK/zshrc"
        else
            log "  source: $ZSHRC_URL"
            await zshrc "$ZSHRC_URL"
        fi

        zsh -n "$WORK/zshrc" || die "zshrc has a syntax error — not installing"

        # a symlinked ~/.zshrc is replaced too, so the file on disk is always ours
        if [[ -f $rc && ! -L $rc ]] && cmp -s "$WORK/zshrc" "$rc"; then
            log "  ~/.zshrc already identical to the source"
        else
            if [[ -e $rc || -L $rc ]]; then
                stamp bak
                bak="$rc.bak.$bak"
                run mv -- "$rc" "$bak"                      # move, so nothing of the old one stays
                did "  moved old ~/.zshrc → $bak"
            fi

            run install -m 0644 -- "$WORK/zshrc" "$rc"

            if [[ ${DRY_RUN:-0} != 1 ]]; then
                cmp -s "$WORK/zshrc" "$rc" || die "~/.zshrc does not match the source after install"
                log "  installed ~/.zshrc (verified identical to the source)"
            fi
        fi

        # with ZDOTDIR set, zsh reads $ZDOTDIR/.zshrc and ignores ~/.zshrc
        if [[ -n ${ZDOTDIR:-} && ${ZDOTDIR%/} != "${HOME%/}" ]] \
            || grep -qs '^[^#]*ZDOTDIR=' "$HOME/.zshenv" /etc/zsh/zshenv; then
            warn "  ZDOTDIR is set — zsh will read \$ZDOTDIR/.zshrc instead of ~/.zshrc; unset it"
        fi

        run mkdir -p -- "$HOME/.cache"                      # zshrc writes compdump here

        [[ -f $HOME/.zshrc.local ]] || run install -m 0600 /dev/null "$HOME/.zshrc.local"
        capture pwline getent passwd "$USER" || die "can't look up user $USER"

        # no-op when the image already uses zsh as the login shell
        if [[ ${pwline##*:} != */zsh ]]; then
            hash zsh 2> /dev/null && zsh_path=${BASH_CMDS[zsh]}
            run sudo chsh -s "$zsh_path" "$USER"
            did "  login shell → zsh"
        fi

        return 0
}

# fff
#   Download the fff script, syntax-check it and install it system-wide
#   (only if it differs from what is already installed).
mod_fff() {
        log "fff → /usr/local/bin/fff"
        await fff "$FFF_URL"
        bash -n "$WORK/fff" || die "downloaded fff has a syntax error — not installing"

        if cmp -s "$WORK/fff" /usr/local/bin/fff; then
            log "  already up to date"
        else
            run sudo install -m 0755 -- "$WORK/fff" /usr/local/bin/fff
            did "  installed"
        fi

        return 0
}

# fastfetch
#   Build fastfetch from source at the newest release tag (or FASTFETCH_TAG) and
#   install it to /usr/local. Skipped when that version is already installed.
#   The git clone runs in the background while apt installs the build packages.
mod_fastfetch() {
        local tag=$FASTFETCH_TAG line have jobs
        local src=$WORK/fastfetch logf=$WORK/fastfetch-build.log
        log "fastfetch (build from source → /usr/local/bin)"
        has git || apt_install git

        if [[ $tag == latest ]]; then
            capture line git ls-remote --tags --refs --sort=-v:refname "$FASTFETCH_REPO" 'refs/tags/[0-9]*' \
                || die "can't reach $FASTFETCH_REPO"
            tag=${line##*refs/tags/}
            [[ -n $tag ]] || die "no fastfetch release tags found"
        fi

        capture have /usr/local/bin/fastfetch --version || :
        if [[ $have == "fastfetch $tag "* ]]; then
            log "  $tag already installed"
            return 0
        fi

        log "  building $tag"
        if [[ ${DRY_RUN:-0} == 1 ]]; then
            apt_install "${FASTFETCH_BUILD_PKGS[@]}" "${FASTFETCH_OPT_PKGS[@]}"
            run git clone --depth 1 --branch "$tag" "$FASTFETCH_REPO" "$src"
            run cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
            run cmake --build "$src/build" --parallel
            run sudo cmake --install "$src/build"
            return 0
        fi

        # clone in the background while apt installs the build dependencies
        git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" "$FASTFETCH_REPO" "$src" &
        BG_PID[fastfetch-clone]=$!
        apt_install "${FASTFETCH_BUILD_PKGS[@]}" "${FASTFETCH_OPT_PKGS[@]}"
        wait "${BG_PID[fastfetch-clone]}" || die "git clone of fastfetch $tag failed"
        unset 'BG_PID[fastfetch-clone]'
        cpus jobs
        log "  compiling with $jobs jobs"

        if ! cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release \
                -DCMAKE_INSTALL_PREFIX=/usr/local > "$logf" 2>&1 \
            || ! cmake --build "$src/build" --parallel "$jobs" >> "$logf" 2>&1; then
            tail -n 25 "$logf" >&2
            cp -- "$logf" "$HOME/fastfetch-build.log"
            die "fastfetch build failed — full log: ~/fastfetch-build.log"
        fi

        sudo cmake --install "$src/build" > /dev/null
        capture have /usr/local/bin/fastfetch --version || :
        log "  installed: $have"
}

# keys
#   Bind Win+Ctrl+Left/Right to "switch to workspace left/right":
#     1. remove that combo from every other GNOME action that already uses it
#     2. add it to the two workspace actions, keeping their existing bindings
mod_keys() {
        local line schema key val b dir hit target want
        local -a items keep
        log "workspace keys: Win+Ctrl+← / Win+Ctrl+→"

        gnome_ready keys "$WM_SCHEMA" || return 0

        # 1) strip Super+Ctrl+←/→ from any other action that already uses it
        gsettings list-recursively > "$WORK/gsettings"

        while IFS= read -r line; do
            [[ $line == *[Ll]eft* || $line == *[Rr]ight* ]] || continue   # cheap prefilter
            schema=${line%% *}
            line=${line#* }
            key=${line%% *}
            val=${line#* }
            if [[ $schema == "$WM_SCHEMA" ]]; then
                [[ $key == switch-to-workspace-left || $key == switch-to-workspace-right ]] && continue
            fi

            parse_list "$val" items || continue
            keep=()
            hit=0

            for b in "${items[@]}"; do
                ws_dir "$b" dir
                if [[ -n $dir ]]; then
                    hit=1
                else
                    keep+=("$b")
                fi
            done
            (( hit )) || continue
            warn "  conflict: $schema $key also used it — removing"
            gs_put "$schema" "$key" "${keep[@]}"
        done < "$WORK/gsettings"

        # 2) add the combos to workspace left/right, keeping existing bindings
        for target in "left:$WS_LEFT" "right:$WS_RIGHT"; do
            want=${target#*:}
            target=${target%%:*}
            key=switch-to-workspace-$target
            capture val gsettings get "$WM_SCHEMA" "$key" || die "gsettings get $key failed"
            parse_list "$val" items || items=()
            hit=0
            for b in "${items[@]}"; do
                ws_dir "$b" dir
                if [[ $dir == "$target" ]]; then
                    hit=1
                fi
            done

            if (( hit )); then
                printf '      %s: already bound to %s\n' "$key" "$want"
            else
                gs_put "$WM_SCHEMA" "$key" "$want" "${items[@]}"
            fi
        done

        return 0
}

# workspaces
#   Give the desktop a fixed number of workspaces (WS_COUNT, default 4).
mod_workspaces() {
        local mutter=org.gnome.mutter prefs=org.gnome.desktop.wm.preferences
        log "workspaces: $WS_COUNT, fixed"
        [[ $WS_COUNT =~ ^[1-9][0-9]?$ ]] || die "WS_COUNT must be 1-99, got '$WS_COUNT'"
        gnome_ready workspaces "$mutter" "$prefs" || return 0

        # dynamic workspaces ignore num-workspaces, so they go off first
        gs_set "$mutter" dynamic-workspaces false
        gs_set "$prefs" num-workspaces "$WS_COUNT"
}

# extensions
#   Create ~/Projects and put the Burp extensions from EXT_REPOS in it:
#     1. clone each repo (or fast-forward an existing clone), all in parallel;
#        SSH urls fall back to HTTPS when this VM has no GitHub SSH key
#     2. install JDK 21 and build each repo with its own Gradle wrapper
#     3. print the path of every built jar, ready to load in Burp
#   One failing repo is recorded as a skip; the others still build.
mod_extensions() {
        local entry url task glob name dir logf j use_https=0 built=0
        local -a jars=()
        local -A dir_of=() task_of=() glob_of=()
        log "Burp extensions → $PROJECTS_DIR (clone + build)"
        run mkdir -p -- "$PROJECTS_DIR"
        has git || apt_install git
        apt_install "$EXT_JDK_PKG"

        if [[ ${DRY_RUN:-0} == 1 ]]; then
            for entry in "${EXT_REPOS[@]}"; do
                IFS='|' read -r url task glob <<< "$entry"
                name=${url##*/}
                name=${name%.git}
                run git clone "$url" "$PROJECTS_DIR/$name"
                run sh "$PROJECTS_DIR/$name/gradlew" -p "$PROJECTS_DIR/$name" --no-daemon "$task"
            done
            return 0
        fi

        # SSH urls need a GitHub key on this VM; public repos also clone over HTTPS
        if ! github_ssh_ok; then
            use_https=1
            warn "  no GitHub SSH access from this VM — cloning over HTTPS instead"
        fi

        # 1) clone / update every repo in parallel
        for entry in "${EXT_REPOS[@]}"; do
            IFS='|' read -r url task glob <<< "$entry"
            name=${url##*/}
            name=${name%.git}
            dir=$PROJECTS_DIR/$name

            if (( use_https )) && [[ $url == git@github.com:* ]]; then
                url=https://github.com/${url#git@github.com:}
            fi

            if [[ -e $dir && ! -d $dir/.git ]]; then
                skip extensions "$name: $dir exists but is not a git clone"
                continue
            fi

            dir_of[$name]=$dir
            task_of[$name]=$task
            glob_of[$name]=$glob
            GIT_TERMINAL_PROMPT=0 ext_fetch "$url" "$dir" > "$WORK/$name.fetch.log" 2>&1 &
            BG_PID[ext-$name]=$!
        done

        # gradle needs a JDK 21; point it at the apt one unless the caller chose another
        if [[ -z ${JAVA_HOME:-} ]]; then
            for j in /usr/lib/jvm/java-21-openjdk-*; do
                if [[ -x $j/bin/javac ]]; then
                    export JAVA_HOME=$j
                    break
                fi
            done
        fi

        # 2) collect each clone, then build it (builds run one at a time)
        for entry in "${EXT_REPOS[@]}"; do
            name=${entry%%|*}
            name=${name##*/}
            name=${name%.git}
            [[ -n ${dir_of[$name]:-} ]] || continue
            dir=${dir_of[$name]}
            logf=$WORK/$name-build.log

            if ! wait "${BG_PID[ext-$name]}"; then
                unset "BG_PID[ext-$name]"
                tail -n 5 "$WORK/$name.fetch.log" >&2

                if [[ ! -d $dir/.git ]]; then
                    skip extensions "$name: git clone failed"
                    continue
                fi

                warn "  $name: could not update — building the existing checkout"
            fi
            unset "BG_PID[ext-$name]"

            if [[ ! -f $dir/gradlew ]]; then
                skip extensions "$name: no Gradle wrapper (gradlew) in $dir"
                continue
            fi

            log "  building $name (gradlew ${task_of[$name]})"
            # `sh gradlew` works even if the executable bit was lost
            if ! sh "$dir/gradlew" -p "$dir" --no-daemon --console=plain "${task_of[$name]}" > "$logf" 2>&1; then
                tail -n 25 "$logf" >&2
                cp -- "$logf" "$PROJECTS_DIR/$name-build.log"
                skip extensions "$name: build failed (log: $PROJECTS_DIR/$name-build.log)"
                continue
            fi

            # unquoted on purpose: expand the jar glob (IFS has no space, so paths stay whole)
            shopt -s nullglob
            jars=("$dir"/${glob_of[$name]})
            shopt -u nullglob

            built=$(( built + 1 ))
            if (( ${#jars[@]} )); then
                printf '      jar: %s\n' "${jars[@]}"
            else
                warn "  $name: built, but no jar matched ${glob_of[$name]}"
            fi
        done

        (( built == 0 )) || log "  load the jars in Burp: Extensions → Installed → Add"
        return 0
}

# nvim
#   Run the LinuxUser255/nvim installer (interactive, needs a terminal).
#   Skipped if that config is already in place; an existing ~/.config/nvim is
#   backed up first because the installer deletes it.
mod_nvim() {
        local cfg=${XDG_CONFIG_HOME:-$HOME/.config}/nvim origin bak
        local installer=$WORK/install-fast-improved.sh
        log "neovim + config (your installer — interactive)"

        if [[ ${FORCE:-0} != 1 ]] && has nvim; then
            capture origin git -C "$cfg" remote get-url origin || :
            if [[ $origin == *LinuxUser255/nvim* ]]; then
                log "  already installed (FORCE=1 to re-run the installer)"
                return 0
            fi
        fi

        if [[ ${DRY_RUN:-0} != 1 ]] && ! { : < /dev/tty; } 2> /dev/null; then
            die "the nvim installer is interactive — run from a terminal (over SSH: ssh -t)"
        fi

        await install-fast-improved.sh "$NVIM_INSTALLER_URL"
        bash -n "$installer" || die "nvim installer has a syntax error"

        # the installer runs: rm -rf ~/.config/nvim ~/.local/share/nvim
        if [[ -e $cfg ]]; then
            stamp bak
            run cp -a -- "$cfg" "$cfg.bak.$bak"
            did "  backed up $cfg → $cfg.bak.$bak"
        fi

        chmod +x "$installer"
        warn "  it will ask: install? → Enter/yes | remove existing nvim? → your choice"
        warn "  it also runs 'apt full-upgrade' and builds Neovim from source (several minutes)"

        if [[ ${DRY_RUN:-0} == 1 ]]; then
            run "$installer"
        else
            "$installer" < /dev/tty      # it cd's into its own build dir; no cd needed here
        fi

        return 0
}

# burp
#   Find burpsuite_pro_installer.sh on the Desktop (or $BURP_INSTALLER) and run it
#   with $BURP_ARGS. Skipped if Burp is already installed or the file is missing.
mod_burp() {
        local installer=${BURP_INSTALLER:-} desk p
        local -a args=()
        log "Burp Suite Pro (your installer — interactive)"

        if [[ ${FORCE:-0} != 1 ]]; then
            for p in "$HOME/BurpSuitePro/BurpSuitePro" /opt/BurpSuitePro/BurpSuitePro; do
                if [[ -x $p ]]; then
                    log "  already installed: $p (FORCE=1 to re-run the installer)"
                    return 0
                fi
            done
        fi

        if [[ -z $installer ]]; then
            capture desk xdg-user-dir DESKTOP || desk=
            for p in "$desk" "$HOME/Desktop"; do
                [[ -n $p && -f $p/$BURP_INSTALLER_NAME ]] || continue
                installer=$p/$BURP_INSTALLER_NAME
                break
            done
        fi

        if [[ -z $installer || ! -f $installer ]]; then
            skip burp "${installer:-$BURP_INSTALLER_NAME} not found (put it on the Desktop or set BURP_INSTALLER, re-run: $0 burp)"
            return 0
        fi

        log "  installer: $installer"
        if [[ -n ${BURP_ARGS:-} ]]; then
            IFS=' ' read -r -a args <<< "$BURP_ARGS"
        fi

        if [[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
            warn "  no display found — a graphical installer cannot open its window here"
        fi

        [[ -x $installer ]] || run chmod u+x -- "$installer"

        # run it directly so its own shebang picks the interpreter
        if [[ ${DRY_RUN:-0} == 1 ]]; then
            run "$installer" "${args[@]}"
        elif { : < /dev/tty; } 2> /dev/null; then
            "$installer" "${args[@]}" < /dev/tty || die "Burp installer exited with status $?"
        else
            "$installer" "${args[@]}" || die "Burp installer exited with status $?"
        fi

        did "  Burp installer finished"
}

# ───────────────────────── main ─────────────────────────
# main [module...]
#   Validate the requested modules, create the scratch dir, start the downloads
#   in the background, then run each module in order and list anything skipped.
main() {
        local m list src
        local -a sel
        case ${1:-} in
            -h|--help) usage; return 0 ;;
        esac
        (( EUID != 0 )) || die "run as your user, not root (sudo is used where needed)"
        sel=("$@")
        (( ${#sel[@]} )) || sel=("${MODULES[@]}")
        for m in "${sel[@]}"; do
            if ! declare -F "mod_$m" > /dev/null; then
                printf -v list '%s ' "${MODULES[@]}"
                die "unknown module '$m' (modules: ${list% })"
            fi
        done
        grep -qs '^ID=ubuntu' /etc/os-release || warn "this isn't Ubuntu — continuing anyway"
        mkdir -m 0700 -- "$WORK" || die "can't create $WORK"
        trap cleanup EXIT
        [[ -n ${USER:-} ]] || capture USER id -un

        # start downloads now; they finish in the background while apt runs
        for m in "${sel[@]}"; do
            case $m in
                zsh)  zshrc_local src; [[ -n $src ]] || prefetch zshrc "$ZSHRC_URL" ;;
                fff)  prefetch fff "$FFF_URL" ;;
                nvim) prefetch install-fast-improved.sh "$NVIM_INSTALLER_URL" ;;
            esac
        done

        [[ ${DRY_RUN:-0} == 1 ]] || sudo -v
        for m in "${sel[@]}"; do
            "mod_$m"
        done

        if (( ${#SKIPPED[@]} )); then
            warn "skipped — fix the cause and re-run that module:"
            for m in "${SKIPPED[@]}"; do
                warn "  $m"
            done
        fi

        log "done — log out and back in so zsh becomes your login shell; open nvim once to install plugins"
}

main "$@"
