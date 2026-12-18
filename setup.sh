#!/usr/bin/env bash
# ERP hackathon dev environment setup for Arch Linux and Ubuntu (and derivatives).
# Run as your normal user, NOT with sudo. Safe to run again.
set -Eeuo pipefail

NODE_MAJOR=24
PYTHON_VERSION=3.13
ZROK_VERSION=2.0.12
ZROK_SHA256_amd64=36ef9f8637ca241d50a9af5055e6625cca66dea58ee4b77863ace6638c8e9302
ZROK_SHA256_arm64=49f5cce01198f3eeec3b207b0ad24b97b0bffd226957b682df4e2bbdbb669f37

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BIN_DIR="$HOME/.local/bin"
ASSUME_YES=0
WITH_STRIPE=0
CHECK_ONLY=0
DISTRO=""
TMP=""

usage() {
  cat <<'USAGE'
Usage: ./setup.sh [options]
  --with-stripe   Also install the Stripe CLI (Razorpay needs no CLI)
  --check         Only check what is installed; change nothing
  -y, --yes       Don't ask for confirmation
  -h, --help      Show this help
USAGE
}

info() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWarning: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mError: %s\033[0m\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

confirm() {
  ((ASSUME_YES)) && return 0
  local reply
  read -r -p "$1 [y/N] " reply || return 1
  [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

detect_distro() {
  local ids
  # shellcheck disable=SC1091
  ids=$(. /etc/os-release && echo " ${ID:-} ${ID_LIKE:-} ")
  case $ids in
    *" arch "*)   DISTRO=arch ;;
    *" ubuntu "*) DISTRO=ubuntu ;;
    *) die "Only Arch, Ubuntu and their derivatives are supported." ;;
  esac
}

# ---------- System packages (sudo) ----------

install_arch() {
  info "Upgrading Arch and installing packages"
  local args=(-Syu --needed)
  ((ASSUME_YES)) && args+=(--noconfirm)
  sudo pacman "${args[@]}" \
    git github-cli openssh curl jq unzip base-devel \
    docker docker-compose docker-buildx \
    uv postgresql-libs flatpak
  if [[ ! -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]]; then
    sudo pacman -S --needed --noconfirm fnm
  fi
}

install_ubuntu() {
  info "Installing Ubuntu packages"
  sudo apt-get update
  sudo apt-get install -y ca-certificates curl git openssh-client jq unzip \
    build-essential postgresql-client flatpak
  sudo install -m 0755 -d /etc/apt/keyrings

  if ! have gh; then
    sudo curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
    sudo chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" |
      sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null
    sudo apt-get update
    sudo apt-get install -y gh
  fi

  if docker compose version >/dev/null 2>&1 && docker buildx version >/dev/null 2>&1; then
    echo "Docker with Compose and Buildx is already installed."
  else
    install_docker_ubuntu
  fi
}

install_docker_ubuntu() {
  local p codename conflicts=()
  for p in docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc; do
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null || true) == installed ]]; then
      conflicts+=("$p")
    fi
  done
  if ((${#conflicts[@]})); then
    warn "These packages conflict with Docker's official ones: ${conflicts[*]}"
    confirm "Remove them? Existing images and volumes are kept." || die "Can't install Docker alongside them."
    sudo apt-get remove -y "${conflicts[@]}"
  fi

  # shellcheck disable=SC1091
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
  sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<SOURCES
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
SOURCES
  sudo apt-get update
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

setup_docker() {
  info "Starting Docker"
  if ! sudo systemctl enable --now docker; then
    warn "Docker did not start. If the kernel was just upgraded, reboot and run this script again."
  fi
  if ! id -nG "$USER" | grep -qw docker; then
    if confirm "Add $USER to the 'docker' group? No more sudo for Docker, but it is equivalent to root access."; then
      sudo usermod -aG docker "$USER"
    else
      warn "Skipped. You will need to use 'sudo docker'."
    fi
  fi
}

# ---------- User-level tools (no sudo) ----------

# Run a command with the project's Node version, using nvm if the user already has it.
with_node() {
  local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
  if [[ -s "$nvm_dir/nvm.sh" ]]; then
    # shellcheck disable=SC2016
    NVM_DIR="$nvm_dir" bash -c '. "$NVM_DIR/nvm.sh" --no-use; v=$1; shift; nvm exec --silent "$v" "$@"' _ "$NODE_MAJOR" "$@"
  else
    fnm exec --using="$NODE_MAJOR" "$@"
  fi
}

install_node() {
  info "Installing Node.js $NODE_MAJOR and pnpm"
  local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
  if [[ -s "$nvm_dir/nvm.sh" ]]; then
    echo "Found nvm; using it instead of fnm. Your default Node version is left alone."
    # shellcheck disable=SC2016
    NVM_DIR="$nvm_dir" bash -c '. "$NVM_DIR/nvm.sh" --no-use; nvm install "$1"' _ "$NODE_MAJOR"
  else
    if ! have fnm; then
      curl -fsSL https://fnm.vercel.app/install -o "$TMP/fnm.sh"
      bash "$TMP/fnm.sh" --install-dir "$BIN_DIR" --skip-shell
    fi
    fnm install "$NODE_MAJOR"
    fnm default "$NODE_MAJOR"
  fi
  with_node npm install -g pnpm
  if ((WITH_STRIPE)); then
    info "Installing the Stripe CLI"
    with_node npm install -g @stripe/cli
  fi
}

install_python() {
  info "Installing Python $PYTHON_VERSION with uv"
  if ! have uv; then
    curl -fsSL https://astral.sh/uv/install.sh -o "$TMP/uv.sh"
    UV_INSTALL_DIR="$BIN_DIR" UV_NO_MODIFY_PATH=1 sh "$TMP/uv.sh"
  fi
  uv python install "$PYTHON_VERSION"
}

# Razorpay webhooks need a public URL. It blocks ngrok.io and recommends zrok.
install_zrok() {
  info "Installing zrok (tunnel for payment webhooks)"
  if have zrok2; then echo "Already installed."; return; fi
  local arch sum file
  case $(uname -m) in
    x86_64)  arch=amd64; sum=$ZROK_SHA256_amd64 ;;
    aarch64) arch=arm64; sum=$ZROK_SHA256_arm64 ;;
    *) warn "No zrok build for $(uname -m); skipping."; return ;;
  esac
  file="zrok_${ZROK_VERSION}_linux_${arch}.tar.gz"
  curl -fsSL "https://github.com/openziti/zrok/releases/download/v${ZROK_VERSION}/$file" -o "$TMP/$file"
  echo "$sum  $TMP/$file" | sha256sum --check --quiet || die "zrok checksum mismatch."
  tar -xzf "$TMP/$file" -C "$TMP" zrok2
  install -m 0755 "$TMP/zrok2" "$BIN_DIR/zrok2"
}

install_bruno() {
  info "Installing Bruno (API client)"
  flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  flatpak install --user -y flathub com.usebruno.Bruno
}

configure_shell() {
  info "Configuring your shell"
  local marker="# erp-setup" rc shell_name fish_rc
  shell_name=$(basename -- "${SHELL:-bash}")
  case $shell_name in
    bash) rc="$HOME/.bashrc" ;;
    zsh)  rc="${ZDOTDIR:-$HOME}/.zshrc" ;;
    fish)
      fish_rc="$HOME/.config/fish/conf.d/erp-setup.fish"
      mkdir -p "$(dirname "$fish_rc")"
      {
        echo "$marker"
        # shellcheck disable=SC2016
        echo 'fish_add_path $HOME/.local/bin'
        if have fnm; then echo 'fnm env --use-on-cd --shell fish | source'; fi
      } >"$fish_rc"
      echo "Wrote $fish_rc"
      return ;;
    *) warn "Unknown shell '$shell_name'. Add ~/.local/bin to PATH and set up fnm yourself."; return ;;
  esac
  if grep -qF "$marker" "$rc" 2>/dev/null; then echo "Already configured."; return; fi
  {
    echo
    echo "$marker"
    # shellcheck disable=SC2016
    echo 'export PATH="$HOME/.local/bin:$PATH"'
    if have fnm; then echo "eval \"\$(fnm env --use-on-cd --shell $shell_name)\""; fi
  } >>"$rc"
  echo "Updated $rc"
}

create_env() {
  if [[ -f "$SCRIPT_DIR/.env.example" && ! -e "$SCRIPT_DIR/.env" ]]; then
    (umask 077 && cp "$SCRIPT_DIR/.env.example" "$SCRIPT_DIR/.env")
    echo "Created $SCRIPT_DIR/.env"
  fi
}

# ---------- Checks ----------

FAILED=0
check() {
  local name=$1 out; shift
  if out=$("$@" 2>&1 </dev/null); then
    printf '  \033[32mPASS\033[0m  %-16s %s\n' "$name" "$(grep -m1 '[0-9]' <<<"$out" || true)"
  else
    printf '  \033[31mFAIL\033[0m  %s\n' "$name"
    FAILED=1
  fi
}

run_checks() {
  info "Checking tools"
  check "Git" git --version
  check "GitHub CLI" gh --version
  check "SSH" ssh -V
  check "curl" curl --version
  check "jq" jq --version
  check "unzip" unzip -v
  check "C compiler" cc --version
  check "Docker" docker --version
  check "Docker Compose" docker compose version
  check "Docker Buildx" docker buildx version
  check "Docker service" systemctl is-active docker
  check "Node.js $NODE_MAJOR" with_node node --version
  check "pnpm" with_node pnpm --version
  check "uv" uv --version
  check "Python $PYTHON_VERSION" uv python find "$PYTHON_VERSION"
  check "psql" psql --version
  check "zrok" zrok2 version
  check "Bruno" flatpak info com.usebruno.Bruno
  if ((WITH_STRIPE)); then check "Stripe CLI" with_node stripe --version; fi
}

next_steps() {
  cat <<'STEPS'

Next steps
  1. Log out and back in (reboot if Arch upgraded the kernel).
  2. gh auth login
  3. docker compose up -d        (run in this folder; for Redis: docker compose --profile redis up -d)
     PostgreSQL: localhost:5432   Mailpit inbox: http://localhost:8025
  4. Payments: put your own TEST keys in .env. Never commit .env.
STEPS
  if [[ -z $(git config --global user.email || true) ]]; then
    echo '  5. git config --global user.name "Your Name" && git config --global user.email "you@example.com"'
  fi
}

main() {
  while (($#)); do
    case $1 in
      --with-stripe) WITH_STRIPE=1 ;;
      --check) CHECK_ONLY=1 ;;
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
  done
  USER=${USER:-$(id -un)}
  export PATH="$BIN_DIR:$PATH"
  ((EUID != 0)) || die "Run this as your normal user, not root. It asks for sudo when needed."
  detect_distro

  if ((!CHECK_ONLY)); then
    trap 'warn "Stopped at line $LINENO. Fix the problem above and run the script again."' ERR
    TMP=$(mktemp -d)
    trap 'rm -rf -- "$TMP"' EXIT
    echo "This will set up the ERP dev environment for: $DISTRO"
    if [[ $DISTRO == arch ]]; then
      echo "It includes a FULL system upgrade (pacman -Syu), so save your work first."
    fi
    confirm "Continue?" || exit 0
    mkdir -p "$BIN_DIR"
    "install_$DISTRO"
    setup_docker
    install_node
    install_python
    install_zrok
    install_bruno
    configure_shell
    create_env
    trap - ERR
  fi

  run_checks
  if ((FAILED)); then
    warn "Some checks failed. See above."
    exit 1
  fi
  if ((!CHECK_ONLY)); then next_steps; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
