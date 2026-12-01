# Ubuntu-Ricer

One script that turns a stock Ubuntu (GNOME) VM into a ready-to-use workstation: zsh, CLI tooling, workspace keybindings, Neovim, Burp Suite Pro and your Burp extensions.

## Quick start

```bash
curl -LO https://raw.githubusercontent.com/LinuxUser255/Ubuntu-Ricer/refs/heads/main/ubuntu-ricer.sh
chmod +x ubuntu-ricer.sh
./ubuntu-ricer.sh
```

## Before you run

- Log into the GNOME desktop and open a terminal there.
- Run as your normal user, not root; `sudo` is called where needed.
- Put `burpsuite_pro_installer.sh` on the Desktop (or set `BURP_INSTALLER`).
- The VM image must already have zsh installed; the script does not install it.
- Internet access is required: apt, GitHub, and `services.gradle.org` / Maven Central for the extension builds.
- Optional: a GitHub SSH key on the VM. Without one, the extensions are cloned over HTTPS (works while the repos are public).

## What it does

Modules run in this order:

| Module | Action |
|---|---|
| `deps` | Installs apt packages: zsh plugins, ripgrep, fzf, bat, jq, tmux, ranger, nmap, xclip, wl-clipboard and more. Enables `universe`. |
| `zsh` | Replaces `~/.zshrc` with the repo zshrc and verifies the result byte for byte. Old file moved to `~/.zshrc.bak.<timestamp>`. Creates `~/.zshrc.local`; sets zsh as the login shell if it isn't already. |
| `fff` | Installs the `fff` script to `/usr/local/bin/fff`. |
| `fastfetch` | Builds fastfetch from source into `/usr/local/bin`. |
| `keys` | Binds `Win+Ctrl+Right` / `Win+Ctrl+Left` to workspace right / left. Removes the combo from any conflicting action. |
| `workspaces` | Sets 4 fixed workspaces and turns dynamic workspaces off. |
| `extensions` | Creates `~/Projects`, clones CanaryAgent, Anonymizer and customizer into it, installs JDK 21 and builds each jar with its Gradle wrapper. |
| `nvim` | Installs Neovim and config via the [LinuxUser255/nvim](https://github.com/LinuxUser255/nvim) installer (interactive). |
| `burp` | Runs `burpsuite_pro_installer.sh` from the Desktop (interactive). |

## Usage

```bash
./ubuntu-ricer.sh                     # every module
./ubuntu-ricer.sh keys workspaces     # only these modules, in the order given
./ubuntu-ricer.sh extensions          # only clone/update + build the extensions
./ubuntu-ricer.sh burp                # only the Burp installer
DRY_RUN=1 ./ubuntu-ricer.sh           # preview, change nothing
./ubuntu-ricer.sh -h                  # help
```

## Options

Set as environment variables:

| Variable | Effect | Default |
|---|---|---|
| `DRY_RUN=1` | Print every change, make none | off |
| `DEBUG=1` | Extra trace output | off |
| `FORCE=1` | Re-run the nvim / burp installers even if already installed | off |
| `WS_COUNT=6` | Number of workspaces | `4` |
| `FASTFETCH_TAG=2.70.0` | Pin a fastfetch release | latest |
| `ZSHRC_SRC=/path` | Install this zshrc instead | see below |
| `PROJECTS_DIR=/path` | Where the extensions are cloned | `~/Projects` |
| `BURP_INSTALLER=/path` | Burp installer location | Desktop |
| `BURP_ARGS='...'` | Arguments passed to the Burp installer | none |

## Which zshrc gets installed

First match wins:

1. `$ZSHRC_SRC`, if set
2. `zshrc-ubuntu-hacking` beside the script (the cloned repo copy)
3. Download of `zshrc-ubuntu-hacking` from this repo's `main` branch

The file is syntax-checked with `zsh -n` before it replaces `~/.zshrc`, and compared with the source afterwards.

## Burp extensions

| Repo | Gradle task | Jar to load in Burp |
|---|---|---|
| `CanaryAgent` | `shadowJar` | `~/Projects/CanaryAgent/build/libs/canaryagent-<version>-all.jar` |
| `Anonymizer` | `shadowJar` | `~/Projects/Anonymizer/build/libs/anonymizer-<version>-all.jar` |
| `customizer` | `jar` | `~/Projects/customizer/releases/BurpCustomizer.jar` |

- Load them in Burp under Extensions → Installed → Add.
- Re-running `extensions` fast-forwards existing clones, then rebuilds.
- To add or change an extension, edit `EXT_REPOS` near the top of the script.

## After it finishes

- Log out and back in so zsh becomes the login shell.
- Open `nvim` once so it installs its plugins.
- Load the built extension jars in Burp (paths are printed by the `extensions` module).
- Put secrets and per-machine settings in `~/.zshrc.local` (sourced last, never tracked).

## Good to know

- **Idempotent:** every module checks state first, so re-running is safe.
- **Skipped modules:** anything that could not run (no GNOME session, Burp installer missing) is listed at the end. Fix the cause and re-run that module alone.
- **Slow step:** the nvim installer runs `apt full-upgrade` and compiles Neovim. An existing `~/.config/nvim` is backed up first.
- **Build failures:** the fastfetch build log is copied to `~/fastfetch-build.log`; an extension's log to `~/Projects/<name>-build.log`. One failed extension does not stop the others.
- **First extension build is slow:** each Gradle wrapper downloads its own Gradle version.
- **Over SSH:** `keys` and `workspaces` need the desktop session bus, and `nvim` needs a TTY (`ssh -t`).

## Files

- `ubuntu-ricer.sh`: the installer
- `zshrc-ubuntu-hacking`: the zshrc it installs
