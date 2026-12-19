#!/usr/bin/env bash
# One-line install on a fresh server (Ubuntu 24.04/26.04, Debian 12/13):
#
#   curl -fsSL https://raw.githubusercontent.com/meteoark/gitea-woodpecker-stack/main/bootstrap.sh | bash
#
# Installs git (and python3, openssl if missing), clones this repo to
# ~/gitea-woodpecker-stack (or updates that clone) and runs
# ./install.sh --local there. Run the same line again to update and re-apply.
#
# Settings, through environment variables (put them after "| "):
#   REF=<tag or branch>   what to check out (default: the latest release)
#   DIR=<folder>          where the clone goes (default ~/gitea-woodpecker-stack)
#   REPO_URL=<git URL>    clone from somewhere else (a fork, a mirror)
#   e.g.  curl -fsSL <URL> | REF=main bash
#
# Everything sits inside main(), called on the last line: if the download
# breaks off halfway, bash has only read function definitions and runs nothing.
set -euo pipefail

main() {
  local repo_url=${REPO_URL:-https://github.com/meteoark/gitea-woodpecker-stack.git}
  # The latest release: set to the new tag with each release
  local ref=${REF:-v0.1.0}
  local dir=${DIR:-$HOME/gitea-woodpecker-stack}

  bold "gitea-woodpecker-stack bootstrap"

  # install.sh asks questions. With "curl | bash" this script's stdin is the
  # download, not the keyboard, so the answers have to come from the terminal.
  if ! (: </dev/tty) 2>/dev/null; then
    die "No terminal to ask questions on. Log in interactively (ssh -t) and run this again."
  fi

  # shellcheck source=/dev/null
  . /etc/os-release 2>/dev/null || true
  [[ "${ID:-}" =~ ^(ubuntu|debian)$ ]] \
    || die "This server is not Ubuntu or Debian. From another computer, use git clone and ./install.sh --remote (see README)."

  local sudo=()
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null || die "Run this as root, or as a user that may use sudo."
    sudo=(sudo)
  fi

  local missing=() cmd
  for cmd in git python3 openssl; do
    command -v "$cmd" >/dev/null || missing+=("$cmd")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    step "Installing ${missing[*]} (apt)"
    # </dev/null everywhere: nothing may eat stdin while it's still the download
    "${sudo[@]}" apt-get update -qq </dev/null >/dev/null
    DEBIAN_FRONTEND=noninteractive "${sudo[@]}" apt-get install -y -qq \
      "${missing[@]}" ca-certificates </dev/null >/dev/null
  fi

  if [ -d "$dir/.git" ]; then
    step "Updating $dir to $ref"
    # Your settings (inventory/hosts.yml, host_vars/) are not in git and stay
    git -C "$dir" fetch --quiet --tags origin </dev/null
    git -C "$dir" checkout --quiet "$ref" </dev/null
    if git -C "$dir" symbolic-ref -q HEAD >/dev/null; then
      # A branch, not a tag: bring it up to date
      git -C "$dir" merge --quiet --ff-only "origin/$ref" </dev/null \
        || die "$dir has commits of its own on $ref; update it by hand."
    fi
  elif [ -e "$dir" ]; then
    die "$dir exists but is not a git clone. Move it away or choose another DIR=."
  else
    step "Downloading to $dir ($ref)"
    git clone --quiet --branch "$ref" "$repo_url" "$dir" </dev/null
  fi

  cd "$dir"
  exec ./install.sh --local </dev/tty
}

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
step() { echo; bold "==> $*"; }
die()  { echo "Error: $*" >&2; exit 1; }

main "$@"
