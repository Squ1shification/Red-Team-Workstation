#!/usr/bin/env bash
# =============================================================================
# setup-red-team-workstation.sh — turn a fresh Ubuntu 24.04 Desktop VM into a copy of the
# reference offensive-security workstation (tools, services, Docker stacks,
# desktop/terminal settings, shell config).
#
# Deliberately NOT included: course/lab content (lab containers, workbook,
# lab /etc/hosts entries, lab SSH hosts/keys, branded wallpaper/titles) and
# Claude Code.
#
# Usage (as your normal sudo-capable user, ideally from a terminal inside the
# GNOME session so desktop settings apply live):
#     chmod +x setup-red-team-workstation.sh && ./setup-red-team-workstation.sh
#
# Optional: put assets/tools.tar.gz next to this script to restore the exact
# ~/tools folder (including the custom SharpRPortFrwd.exe build). Without it,
# public upstream equivalents are downloaded instead.
#
# Robustness: every step is isolated — a failure in one step (or in one apt
# package, one apt repo, or one download) is reported and the build keeps
# going. Re-running is safe; completed work is detected and skipped.
# Log: ~/build-vm.log
# Run selected steps only:  ONLY="step_impacket step_burp" ./setup-red-team-workstation.sh
# Skip the slow/heavy ones: SKIP="step_empire step_librechat" ./setup-red-team-workstation.sh
# =============================================================================
set -uo pipefail

if [[ $EUID -eq 0 ]]; then
  echo "Run this as your normal user (it uses sudo itself), not as root." >&2
  exit 1
fi

U="$USER"
H="$HOME"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="$H/build-vm.log"
export DEBIAN_FRONTEND=noninteractive
APT="sudo DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"

# --- pinned versions (what the reference VM has) -----------------------------
EMPIRE_TAG="v6.3.0"
IMPACKET_REF="8cb82c0f"          # fortra/impacket master, 2026-02-09
RESPONDER_REF="fb29fe2"          # lgandx/Responder, 2026-01-26
CEWL_REF="2f17ee1"               # digininja/CeWL 6.2.1
NTLM_THEFT_REF="9750e53"
LIBRECHAT_REF="12f45c76eea83022e7be674b15a8e764a5bf0f94"
BURP_VERSION="2024.11.2"
FFUF_VERSION="2.1.0"
UV_VERSION="0.10.2"
EVILWINRM_VERSION="3.9"
BLOODHOUND_CLI_VERSION="v0.2.0"
VECTR_VERSION="9.12.1"
GO_VERSION="1.23.1"
PYTHON_VERSION="3.13"            # pyenv resolves to latest 3.13.x (ref VM: 3.13.12)

# --- helpers -----------------------------------------------------------------
FAILED=()
log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m[+] %s\033[0m\n' "$*"; }

run_step() {
  local name="$1"; shift
  local fn="$1"
  if [[ -n "${ONLY:-}" && " $ONLY " != *" $fn "* ]]; then return 0; fi
  if [[ -n "${SKIP:-}" && " $SKIP " == *" $fn "* ]]; then warn "skipping $name (SKIP)"; return 0; fi
  log "$name"
  # Each step runs in its own strict subshell; a failure is contained.
  if ( set -Eeuo pipefail; "$@" ); then
    ok "$name done"
  else
    warn "$name FAILED (continuing; see $LOG)"
    FAILED+=("$name")
  fi
}

# Install packages resiliently: try as a group (fast); if that fails, install
# each one individually so a single bad/missing package can't sink the rest.
# Never aborts the calling step — individual failures are warnings.
apt_install() {
  if $APT install "$@" >/dev/null; then return 0; fi
  warn "group install failed, retrying packages individually..."
  local p
  for p in "$@"; do
    $APT install "$p" >/dev/null 2>&1 && ok "installed $p" || warn "could not install: $p"
  done
  return 0
}

# Download with retries; prints to stderr on failure, returns non-zero.
dl() {  # dl <url> <dest>
  local url="$1" dest="$2" i
  for i in 1 2 3; do
    if curl -fsSL --connect-timeout 20 --retry 2 -o "$dest" "$url"; then return 0; fi
    warn "download attempt $i failed: $url"; sleep 2
  done
  return 1
}

# Run something with pyenv/goenv on PATH (they are installed into $HOME).
with_envs() {
  export PYENV_ROOT="$H/.pyenv" GOENV_ROOT="$H/.goenv"
  export PATH="$PYENV_ROOT/bin:$PYENV_ROOT/shims:$GOENV_ROOT/bin:$GOENV_ROOT/shims:$H/.local/bin:$PATH"
  "$@"
}

# Run docker as the user even though this shell isn't in the docker group yet.
dockeru() { sudo -u "$U" -H sg docker -c "$*"; }

# gsettings/dconf need a session bus; create one if we're not in the desktop.
user_dconf() {
  if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then "$@"; else dbus-run-session -- "$@"; fi
}

clone_at() {  # clone_at <url> <dest> <ref> [owner]
  local url="$1" dest="$2" ref="$3" owner="${4:-root}"
  if [[ ! -d "$dest/.git" ]]; then
    # An interrupted earlier run can leave a non-git directory here, which makes
    # `git clone` fail ("already exists and is not an empty directory"). Clear
    # it and clone fresh.
    [[ -e "$dest" ]] && sudo rm -rf "$dest"
    sudo git clone -q "$url" "$dest"
  fi
  sudo git -c safe.directory='*' -C "$dest" fetch -q --tags origin || true
  sudo git -c safe.directory='*' -C "$dest" checkout -q "$ref"
  sudo chown -R "$owner:$owner" "$dest"
}

write_root() {  # write_root <path> <mode>   (content on stdin)
  # Stage to a real temp file first: some newer coreutils `install` builds
  # cannot read from /dev/stdin and fail with "install: No such file or
  # directory" (seen on Ubuntu 25.x/26.x).
  local tmp; tmp=$(mktemp)
  cat >"$tmp"
  sudo install -D -m "$2" "$tmp" "$1"
  rm -f "$tmp"
}

# Add an apt keyring from a URL (dearmored). add_key <url> <dest> [armored]
add_key() {  # dest ends in .gpg (binary) or .asc (already-armored)
  local url="$1" dest="$2"
  sudo install -d -m 0755 "$(dirname "$dest")"
  if [[ "$dest" == *.asc ]]; then
    sudo curl -fsSL "$url" -o "$dest"
  else
    curl -fsSL "$url" | gpg --dearmor | sudo tee "$dest" >/dev/null
  fi
  sudo chmod a+r "$dest"
}

# =============================================================================
# Steps
# =============================================================================

step_sudo() {
  # Passwordless sudo + keep PATH under sudo (so impacket etc. resolve).
  local f="/etc/sudoers.d/90-$U-nopasswd"
  printf '# Allow impacket tools to be found via sudo\nDefaults env_keep += "PATH"\n%s ALL=(ALL) NOPASSWD:ALL\n' "$U" \
    | sudo tee "$f.tmp" >/dev/null
  sudo visudo -cf "$f.tmp"
  sudo install -m 0440 "$f.tmp" "$f"; sudo rm -f "$f.tmp"
}

step_base_system() {
  sudo timedatectl set-timezone UTC || true
  echo 'wireshark-common wireshark-common/install-setuid boolean true' | sudo debconf-set-selections
  $APT update || warn "apt update reported errors (continuing)"
  $APT full-upgrade || warn "full-upgrade reported errors (continuing)"
  apt_install \
    apache2 apt-transport-https bat build-essential ca-certificates cmake curl default-jdk \
    dnsutils fd-find flameshot fzf gdb gedit git gnupg hashcat htop jq john \
    keepass2 lcov lsb-release lzma mono-runtime mysql-server ncdu net-tools netcat-openbsd \
    nmap open-vm-tools open-vm-tools-desktop openssh-server openvpn openvpn-systemd-resolved \
    p7zip-full pkg-config proxychains4 pst-utils python3 python3-dev python3-netifaces \
    python3-pip python3-venv ripgrep ruby ruby-dev snmp socat software-properties-common \
    tk-dev tmux traceroute tree uidmap unzip uuid-dev vim wget whois wireshark xclip \
    xdg-utils zlib1g-dev dbus-x11 \
    libbz2-dev libexif-dev libffi-dev libgdbm-compat-dev libgdbm-dev libharfbuzz0b \
    libicu-dev libimage-exiftool-perl liblzma-dev libncurses-dev libpango-1.0-0 \
    libpangoft2-1.0-0 libreadline-dev libsqlite3-dev libssl-dev \
    ubuntu-server ubuntu-server-minimal ubuntu-standard
  # RDP client: the package is freerdp2-x11 on 24.04 but freerdp3-x11 on newer
  # Ubuntu releases. Install whichever one exists.
  if ! $APT install freerdp2-x11 >/dev/null 2>&1; then
    $APT install freerdp3-x11 >/dev/null 2>&1 && ok "installed freerdp3-x11" \
      || warn "no freerdp (xfreerdp) client package found for this release"
  fi
  sudo snap install thunderbird 2>/dev/null || warn "thunderbird snap not installed"
}

# --- third-party repositories ------------------------------------------------
# Each repo is added independently so a broken one can't poison the others.
repo_docker() {
  add_key https://download.docker.com/linux/ubuntu/gpg /etc/apt/keyrings/docker.asc
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
}
repo_vscode() {
  curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor \
    | sudo tee /usr/share/keyrings/microsoft.gpg >/dev/null
  sudo chmod a+r /usr/share/keyrings/microsoft.gpg
  sudo cp /usr/share/keyrings/microsoft.gpg /etc/apt/keyrings/microsoft-vscode.gpg
  write_root /etc/apt/sources.list.d/vscode.sources 0644 <<'EOF'
Types: deb
URIs: https://packages.microsoft.com/repos/code
Suites: stable
Components: main
Architectures: amd64
Signed-By: /usr/share/keyrings/microsoft.gpg
EOF
  echo "code code/add-microsoft-repo boolean false" | sudo debconf-set-selections
}
repo_windsurf() {
  add_key https://windsurf-stable.codeiumdata.com/wVxQEIWkwPUEAGf3/windsurf.gpg /etc/apt/keyrings/windsurf-archive-keyring.gpg
  echo "deb [signed-by=/etc/apt/keyrings/windsurf-archive-keyring.gpg arch=amd64] https://windsurf-stable.codeiumdata.com/wVxQEIWkwPUEAGf3/apt stable main" \
    | sudo tee /etc/apt/sources.list.d/windsurf.list >/dev/null
}
repo_antigravity() {
  add_key https://us-central1-apt.pkg.dev/doc/repo-signing-key.gpg /etc/apt/keyrings/antigravity-repo-key.gpg
  echo "deb [signed-by=/etc/apt/keyrings/antigravity-repo-key.gpg] https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev/ antigravity-debian main" \
    | sudo tee /etc/apt/sources.list.d/antigravity.list >/dev/null
}
repo_metasploit() {
  add_key https://apt.metasploit.com/metasploit-framework.gpg.key /usr/share/keyrings/metasploit-framework.gpg
  echo "deb [signed-by=/usr/share/keyrings/metasploit-framework.gpg] https://downloads.metasploit.com/data/releases/metasploit-framework/apt lucid main" \
    | sudo tee /etc/apt/sources.list.d/metasploit-framework.list >/dev/null
  printf 'Package: metasploit*\nPin: origin downloads.metasploit.com\nPin-Priority: 1000\n' \
    | sudo tee /etc/apt/preferences.d/pin-metasploit.pref >/dev/null
}

step_docker() {
  # Docker is installed FIRST and on its own: many later steps depend on it,
  # so it must not share a fate with the editors' repos.
  sudo install -d -m 0755 /etc/apt/keyrings
  repo_docker
  $APT update || warn "apt update reported errors (continuing)"
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
    docker-compose-plugin docker-ce-rootless-extras docker-model-plugin
  sudo ln -sf /usr/libexec/docker/cli-plugins/docker-compose /usr/local/bin/docker-compose
}

step_third_party_repos() {
  sudo install -d -m 0755 /etc/apt/keyrings
  # Add each repo independently; a failure in one is warned, not fatal.
  repo_vscode     || warn "vscode repo setup failed"
  repo_windsurf   || warn "windsurf repo setup failed"
  repo_antigravity|| warn "antigravity repo setup failed"
  repo_metasploit || warn "metasploit repo setup failed"
  sudo add-apt-repository -y ppa:ansible/ansible || warn "ansible PPA failed"
  $APT update || warn "apt update reported errors (continuing)"
  # Install each app independently — a missing one can't block the others.
  apt_install code
  apt_install windsurf
  apt_install antigravity
  apt_install metasploit-framework
  apt_install ansible

  # Google Chrome (the .deb adds its own repo + key, as on the reference VM)
  if ! dpkg -s google-chrome-stable >/dev/null 2>&1; then
    local d; d=$(mktemp -d)
    if dl https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb "$d/chrome.deb"; then
      apt_install "$d/chrome.deb"
    else
      warn "Chrome download failed"
    fi
    rm -rf "$d"
  fi
}

step_users_groups() {
  for g in lxd wireshark docker; do getent group "$g" >/dev/null || sudo groupadd -r "$g"; done
  sudo usermod -aG adm,cdrom,sudo,dip,www-data,plugdev,lxd,wireshark,docker "$U"
}

step_services() {
  # SSH: password auth on (as on the reference VM)
  write_root /etc/ssh/sshd_config.d/99-packer.conf 0644 <<'EOF'
# Packer provisioning - enable password authentication
PasswordAuthentication yes
KbdInteractiveAuthentication yes
UsePAM yes
PermitRootLogin no
EOF
  # Enable each service on its own so a missing unit can't block the rest.
  for s in ssh apache2 mysql docker containerd; do
    sudo systemctl enable --now "$s" 2>/dev/null && ok "service $s enabled" \
      || warn "could not enable service: $s"
  done
  sudo systemctl restart ssh 2>/dev/null || true
  # ufw is installed but inactive on the reference VM (Ubuntu default)
  sudo ufw disable >/dev/null 2>&1 || true
}

step_rootless_docker() {
  # Reference VM runs BOTH rootful docker (default context) and a rootless
  # user daemon (context "rootless").
  sudo loginctl enable-linger "$U" 2>/dev/null || true
  export XDG_RUNTIME_DIR="/run/user/$(id -u "$U")"
  if [[ ! -f "$H/.config/systemd/user/docker.service" ]]; then
    command -v dockerd-rootless-setuptool.sh >/dev/null \
      && dockerd-rootless-setuptool.sh install --force \
      || warn "rootless setup tool unavailable (docker-ce-rootless-extras not installed?)"
  fi
  docker context use default >/dev/null 2>&1 || true
}

step_vmware() {
  # /mnt/hgfs may already exist as an (unmounted) automount point from a prior
  # run; "already exists" and a chown "no such device" there are harmless.
  sudo mkdir -p /mnt/hgfs 2>/dev/null || true
  sudo chown "$U:$U" /mnt/hgfs 2>/dev/null || true
  local uid gid; uid=$(id -u "$U"); gid=$(id -g "$U")
  if ! grep -q '/mnt/hgfs' /etc/fstab; then
    echo ".host:/  /mnt/hgfs  fuse.vmhgfs-fuse  defaults,allow_other,uid=$uid,gid=$gid,noauto,nofail,_netdev,x-systemd.automount,x-systemd.idle-timeout=5min,x-systemd.device-timeout=1s,x-systemd.mount-timeout=5s  0  0" \
      | sudo tee -a /etc/fstab >/dev/null
  fi
  sudo systemctl daemon-reload
  [[ -e "$H/Shared" ]] || sudo ln -s /mnt/hgfs "$H/Shared"
}

step_network_boot() {
  # DHCP via systemd-networkd on any e* NIC (applies on next boot).
  write_root /etc/netplan/01-netcfg.yaml 0600 <<'EOF'
# Network configuration - DHCP
network:
  version: 2
  renderer: networkd
  ethernets:
    id0:
      match:
        name: "e*"
      dhcp4: true
      dhcp6: false
EOF
  sudo netplan generate || warn "netplan generate failed"
  # Hidden GRUB menu, zero timeout
  sudo sed -i -E 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=hidden/; s/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/; s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=""/' /etc/default/grub
  sudo update-grub || warn "update-grub failed"
}

step_pyenv_goenv() {
  # A half-finished ~/.pyenv from an interrupted run is missing the
  # python-build plugin, so `pyenv install`/`global` report "no such command".
  # Detect that and (re)install pyenv cleanly.
  if [[ ! -x "$H/.pyenv/bin/pyenv" ]] || ! with_envs pyenv commands 2>/dev/null | grep -qx install; then
    rm -rf "$H/.pyenv"
    curl -fsSL https://pyenv.run | bash
  fi
  [[ -x "$H/.goenv/bin/goenv" ]] || { rm -rf "$H/.goenv"; git clone -q https://github.com/go-nv/goenv.git "$H/.goenv"; }
  local rc="$H/.bashrc"
  grep -q 'BEGIN PYENV CONFIG' "$rc" || cat >>"$rc" <<'EOF'
# BEGIN PYENV CONFIG
export PYENV_ROOT="$HOME/.pyenv"
command -v pyenv >/dev/null || export PATH="$PYENV_ROOT/bin:$PATH"
eval "$(pyenv init -)"
# END PYENV CONFIG
EOF
  grep -q 'BEGIN GOENV CONFIG' "$rc" || cat >>"$rc" <<'EOF'
# BEGIN GOENV CONFIG
export GOENV_ROOT="$HOME/.goenv"
export PATH="$GOENV_ROOT/bin:$PATH"
eval "$(goenv init -)"
# END GOENV CONFIG
EOF
  grep -qxF 'export PATH="$HOME/.local/bin:$PATH"' "$rc" || echo 'export PATH="$HOME/.local/bin:$PATH"' >>"$rc"
  with_envs pyenv install -s "$PYTHON_VERSION"
  with_envs pyenv global "$PYTHON_VERSION"
  with_envs goenv install -s "$GO_VERSION"
}

step_empire() {
  if [[ ! -d /opt/empire/.git ]]; then
    sudo git clone -q --recursive --branch "$EMPIRE_TAG" https://github.com/BC-SECURITY/Empire.git /opt/empire
  fi
  sudo chown -R "$U:$U" /opt/empire
  # Empire's installer hard-gates on Ubuntu 20.04/22.04/24.04 and `exit`s on
  # anything else. That gate is only a guard — nothing downstream branches on
  # the version (OS_NAME stays UBUNTU and Empire installs its own Python 3.13
  # via pyenv), so on a newer Ubuntu drop the `&& exit` to let it proceed.
  # The sed is idempotent and only touches the Ubuntu-gate line.
  local rel; rel=$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-?}")
  case "$rel" in
    20.04|22.04|24.04) : ;;
    *) warn "Ubuntu $rel is newer than Empire officially supports; patching its installer to continue."
       sed -i "/Ubuntu must be 20.04, 22.04, or 24.04/ s/ \&\& exit/ || true/" /opt/empire/setup/install.sh ;;
  esac
  # Empire's own installer: PowerShell 7.4.6 (/opt/microsoft/powershell/7),
  # Go via goenv, Mono, MySQL + empire_user, default-jdk, Python via pyenv,
  # Poetry, and the Poetry venv in /opt/empire/.venv.
  ( cd /opt/empire && with_envs ./ps-empire install -y ) || warn "Empire install did not complete (see messages above)"
  # Local tweaks present on the reference VM
  sed -i 's/^\(\s*\)auto_update: true/\1auto_update: false/' /opt/empire/empire/server/config.yaml || true
  python3 - <<'PY' || true
import pathlib
p = pathlib.Path("/opt/empire/empire/server/modules/csharp/code_execution/Assembly.yaml")
if p.exists():
    s = p.read_text()
    old = "      Language: CSharp\n      CompatibleDotNetVersions: ''\n      ReferenceAssemblies:\n        - Name: System.Management.Automation.dll"
    new = "      Language: CSharp\n      CompatibleDotNetVersions:\n        - Net35\n        - Net40\n\n      ReferenceAssemblies:\n        - Name: System.Management.Automation.dll"
    if old in s:
        p.write_text(s.replace(old, new, 1))
PY
  # Poetry lives in ~/.local/bin, linked from /usr/local/bin (not /usr/bin)
  sudo rm -f /usr/bin/poetry
  [[ -x "$H/.local/bin/poetry" ]] && sudo ln -sf "$H/.local/bin/poetry" /usr/local/bin/poetry || true
}

step_impacket() {
  clone_at https://github.com/fortra/impacket.git /opt/impacket/src "$IMPACKET_REF"
  local py; py=$(with_envs pyenv which python3)
  [[ -x /opt/impacket/venv/bin/python ]] || sudo "$py" -m venv /opt/impacket/venv
  sudo /opt/impacket/venv/bin/pip install -q --upgrade pip
  sudo /opt/impacket/venv/bin/pip install -q /opt/impacket/src
  for f in /opt/impacket/venv/bin/*.py; do sudo ln -sf "$f" "/usr/local/bin/$(basename "$f")"; done
  printf '# Impacket tools PATH\nexport PATH="/opt/impacket/venv/bin:$PATH"\n' \
    | sudo tee /etc/profile.d/impacket.sh >/dev/null
}

step_responder() {
  clone_at https://github.com/lgandx/Responder.git /opt/responder "$RESPONDER_REF"
  local py; py=$(with_envs pyenv which python3)
  [[ -x /opt/responder/venv/bin/python ]] || sudo "$py" -m venv /opt/responder/venv
  sudo /opt/responder/venv/bin/pip install -q -r /opt/responder/requirements.txt
  write_root /opt/responder/bin/responder 0755 <<'EOF'
#!/usr/bin/env bash
# Always run Responder from the role-managed venv.
set -euo pipefail
RESPONDER_BIN="/opt/responder/venv/bin/python"
if [[ ! -x "$RESPONDER_BIN" ]]; then
  echo "Responder venv is missing: /opt/responder/venv"
  echo "Run the responder step again to rebuild dependencies."
  exit 1
fi
exec "$RESPONDER_BIN" "/opt/responder/Responder.py" "$@"
EOF
  sudo ln -sf /opt/responder/bin/responder /usr/local/bin/responder
}

step_ruby_tools() {
  clone_at https://github.com/digininja/CeWL.git /opt/cewl "$CEWL_REF"
  # Install CeWL's gem dependencies system-wide FIRST. cewl.rb runs against
  # these even if `bundle install` is skipped, and having them present makes
  # the bundle step fast (no compiling from scratch) instead of appearing to
  # hang. Covers CeWL's full Gemfile.
  sudo gem install --no-document mime mime-types mini_exiftool nokogiri rexml rubyzip spider \
    || warn "some CeWL gems failed"
  sudo gem install --no-document evil-winrm -v "$EVILWINRM_VERSION" || warn "evil-winrm gem failed"
  # CeWL's Gemfile.lock pins a newer bundler than Ubuntu ships (system
  # bundle3.2 is 2.4.19). Install that exact bundler so `bundle install`
  # doesn't try to download-and-self-install one mid-run. gem puts its `bundle`
  # binary in /usr/local/bin.
  local lockver
  lockver=$(awk '/^BUNDLED WITH/{getline; gsub(/[^0-9.]/,""); print; exit}' /opt/cewl/Gemfile.lock 2>/dev/null || true)
  [[ -n "$lockver" ]] && { sudo gem install --no-document bundler -v "$lockver" || warn "bundler $lockver failed"; }
  local BUNDLE; BUNDLE=$(command -v bundle || command -v bundle3.2 || echo bundle)
  # Non-fatal: the system gems above already make cewl work.
  ( cd /opt/cewl && sudo "$BUNDLE" install ) || warn "cewl bundle install skipped (system gems installed; cewl still works)"
  sudo chmod +x /opt/cewl/cewl.rb
  sudo ln -sf /opt/cewl/cewl.rb /usr/local/bin/cewl
}

step_binaries() {
  local d; d=$(mktemp -d)
  # ffuf
  if dl "https://github.com/ffuf/ffuf/releases/download/v${FFUF_VERSION}/ffuf_${FFUF_VERSION}_linux_amd64.tar.gz" "$d/ffuf.tgz"; then
    tar -xzf "$d/ffuf.tgz" -C "$d" ffuf || warn "ffuf archive did not extract"
    if [[ -f "$d/ffuf" ]]; then
      sudo install -m 0755 "$d/ffuf" /usr/local/bin/ffuf
    else
      warn "ffuf binary missing after extract; skipping"
    fi
  else
    warn "ffuf download failed"
  fi
  # uv / uvx
  if dl "https://astral.sh/uv/${UV_VERSION}/install.sh" "$d/uv.sh"; then
    sudo env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh "$d/uv.sh" || warn "uv install failed"
  else
    warn "uv download failed"
  fi
  rm -rf "$d"
}

step_burp() {
  if [[ ! -x /opt/BurpSuiteCommunity/BurpSuiteCommunity ]]; then
    local d; d=$(mktemp -d)
    if dl "https://portswigger.net/burp/releases/download?product=community&version=${BURP_VERSION}&type=Linux" "$d/burp.sh"; then
      sudo sh "$d/burp.sh" -q -dir /opt/BurpSuiteCommunity || warn "Burp installer returned an error"
    else
      warn "Burp download failed"
    fi
    rm -rf "$d"
  fi
  if [[ -x /opt/BurpSuiteCommunity/BurpSuiteCommunity ]]; then
    sudo ln -sf /opt/BurpSuiteCommunity/BurpSuiteCommunity /usr/local/bin/burpsuite
    sudo ln -sf /opt/BurpSuiteCommunity/BurpSuiteCommunity /usr/local/bin/BurpSuiteCommunity
    write_root /usr/share/applications/burpsuite.desktop 0644 <<'EOF'
[Desktop Entry]
Type=Application
Name=Burp Suite Community
Comment=Web Security Testing
Exec=/opt/BurpSuiteCommunity/BurpSuiteCommunity
Icon=/opt/BurpSuiteCommunity/.install4j/BurpSuiteCommunity.png
Terminal=false
Categories=Development;Security;
EOF
  fi
}

step_bloodhound() {
  sudo install -d -o "$U" -g docker /opt/bloodhound
  if [[ ! -x /opt/bloodhound/bloodhound-cli ]]; then
    local d; d=$(mktemp -d)
    if dl "https://github.com/SpecterOps/bloodhound-cli/releases/download/${BLOODHOUND_CLI_VERSION}/bloodhound-cli-linux-amd64.tar.gz" "$d/bh.tgz"; then
      tar -xzf "$d/bh.tgz" -C "$d" || warn "bloodhound-cli archive did not extract"
      local src; src="$(find "$d" -name bloodhound-cli -type f | head -1)"
      if [[ -n "$src" && -f "$src" ]]; then
        sudo install -o root -g root -m 0755 "$src" /opt/bloodhound/bloodhound-cli
      else
        warn "bloodhound-cli binary not found in archive; skipping"
      fi
    else
      warn "bloodhound-cli download failed"
    fi
    rm -rf "$d"
  fi
  [[ -x /opt/bloodhound/bloodhound-cli ]] || { warn "bloodhound-cli missing; skipping"; return 0; }
  sudo ln -sf /opt/bloodhound/bloodhound-cli /usr/local/bin/bloodhound-cli

  for action in start stop status; do
    case $action in
      start)  body='echo "Starting BloodHound..."
if [ "$(id -un)" = "'"$U"'" ]; then
  sg docker -c "bloodhound-cli containers start"
else
  sudo -u '"$U"' -H sg docker -c "bloodhound-cli containers start"
fi
echo "BloodHound started. Access at http://localhost:8080/ui/login"
echo "Check /opt/bloodhound/install-output.txt for admin credentials"' ;;
      stop)   body='echo "Stopping BloodHound..."
if [ "$(id -un)" = "'"$U"'" ]; then
  sg docker -c "bloodhound-cli containers stop"
else
  sudo -u '"$U"' -H sg docker -c "bloodhound-cli containers stop"
fi
echo "BloodHound stopped."' ;;
      status) body='if [ "$(id -un)" = "'"$U"'" ]; then
  sg docker -c "bloodhound-cli running" 2>/dev/null || echo "BloodHound is not running"
else
  sudo -u '"$U"' -H sg docker -c "bloodhound-cli running" 2>/dev/null || echo "BloodHound is not running"
fi' ;;
    esac
    printf '#!/bin/bash\n%s\n' "$body" | write_root "/usr/local/bin/bloodhound-$action" 0755
  done

  # Install (pulls images, creates containers + admin password), then stop.
  # Sentinel is bloodhound-cli's real compose file (in the user's ~/.config),
  # not install-output.txt — a partial earlier run can leave the latter behind
  # without ever creating the compose, which made `install` get skipped.
  if ! dockeru 'test -f "$HOME/.config/bloodhound/docker-compose.yml"'; then
    ( cd /opt/bloodhound && dockeru "bloodhound-cli install" ) 2>&1 | tee /opt/bloodhound/install-output.txt
    chmod 600 /opt/bloodhound/install-output.txt || true
  fi
  dockeru 'test -f "$HOME/.config/bloodhound/docker-compose.yml"' && dockeru "bloodhound-cli containers stop" || true
}

step_vectr() {
  if [[ ! -f /opt/vectr/docker-compose.yml ]]; then
    local d; d=$(mktemp -d)
    if dl "https://github.com/SecurityRiskAdvisors/VECTR/releases/download/ce-${VECTR_VERSION}/sra-vectr-runtime-${VECTR_VERSION}-ce.zip" "$d/vectr.zip"; then
      sudo install -d /opt/vectr
      sudo unzip -o -q "$d/vectr.zip" -d /opt/vectr
      sudo chmod 666 /opt/vectr/docker-compose.yml /opt/vectr/.env /opt/vectr/README.md 2>/dev/null || true
    else
      warn "VECTR download failed"
    fi
    rm -rf "$d"
  fi
  [[ -f /opt/vectr/docker-compose.yml ]] || { warn "VECTR not present; skipping"; return 0; }
  # NOTE: VECTR's stock .env has '$' characters in JWS_KEY/JWE_KEY, so
  # `docker compose` prints harmless 'variable is not set' WARNINGS here.
  # They are not errors — the pull still succeeds. Pulls several GB of images.
  if ! dockeru "cd /opt/vectr && docker compose pull"; then
    warn "VECTR image pull failed — usually a transient registry error or low disk."
    warn "Re-run it later with:  ONLY=step_vectr ./setup-red-team-workstation.sh   (or: vectr-start)"
  fi

  grep -q 'sravectr.internal' /etc/hosts || echo '127.0.0.1 sravectr.internal' | sudo tee -a /etc/hosts >/dev/null

  write_root /etc/systemd/system/vectr.service 0644 <<'EOF'
[Unit]
Description=VECTR Adversary Emulation Platform
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/vectr
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload   # installed but left disabled, as on the reference VM

  printf '#!/bin/bash\necho "Starting VECTR..."\ncd /opt/vectr && sudo docker compose up -d\necho "VECTR started. Access at https://localhost:8081"\n' \
    | write_root /usr/local/bin/vectr-start 0755
  printf '#!/bin/bash\necho "Stopping VECTR..."\ncd /opt/vectr && sudo docker compose down\necho "VECTR stopped."\n' \
    | write_root /usr/local/bin/vectr-stop 0755
  printf '#!/bin/bash\ncd /opt/vectr && sudo docker compose ps\n' \
    | write_root /usr/local/bin/vectr-status 0755
}

step_librechat() {
  clone_at https://github.com/danny-avila/LibreChat.git /opt/librechat "$LIBRECHAT_REF" "$U"
  if [[ ! -f /opt/librechat/.env ]]; then
    cat >/opt/librechat/.env <<EOF
HOST=localhost
PORT=3080
MONGO_URI=mongodb://mongodb:27017/LibreChat
DOMAIN_CLIENT=http://localhost:3080
DOMAIN_SERVER=http://localhost:3080
ALLOW_EMAIL_LOGIN=true
ALLOW_REGISTRATION=true
ALLOW_SOCIAL_LOGIN=false
ALLOW_SOCIAL_REGISTRATION=false
JWT_SECRET=$(openssl rand -hex 32)
JWT_REFRESH_SECRET=$(openssl rand -hex 32)
CREDS_KEY=$(openssl rand -hex 32)
CREDS_IV=$(openssl rand -hex 16)
ALLOW_UNVERIFIED_EMAIL_LOGIN=true
DEBUG_LOGGING=false
DEBUG_CONSOLE=false
SEARCH=true
MEILI_HOST=http://meilisearch:7700
MEILI_MASTER_KEY=$(openssl rand -hex 32)
RAG_API_URL=http://rag_api:8000
LIMIT_CONCURRENT_MESSAGES=false
LIMIT_MESSAGE_IP=false
LIMIT_MESSAGE_USER=false
APP_TITLE=LibreChat
HELP_AND_FAQ_URL=https://www.librechat.ai/docs
EOF
    chmod 600 /opt/librechat/.env
  fi
  cat >/opt/librechat/docker-compose.override.yml <<'EOF'
version: "3"
services:
  librechat:
    restart: "no"
  mongodb:
    restart: "no"
  meilisearch:
    restart: "no"
  meilisearch-init:
    restart: "no"
  rag_api:
    restart: "no"
  vectordb:
    restart: "no"
EOF
  chmod 644 /opt/librechat/docker-compose.override.yml
  printf '#!/bin/bash\ncd "/opt/librechat"\ndocker compose up -d\necho "LibreChat starting at http://localhost:3080"\necho "Wait ~30 seconds for services to initialize"\n' >/opt/librechat/start-librechat.sh
  printf '#!/bin/bash\ncd "/opt/librechat"\ndocker compose down\necho "LibreChat stopped"\n' >/opt/librechat/stop-librechat.sh
  chmod 775 /opt/librechat/start-librechat.sh /opt/librechat/stop-librechat.sh
  grep -q 'BEGIN LIBRECHAT ALIASES' "$H/.bashrc" || cat >>"$H/.bashrc" <<'EOF'
# BEGIN LIBRECHAT ALIASES
alias librechat-start='/opt/librechat/start-librechat.sh'
alias librechat-stop='/opt/librechat/stop-librechat.sh'
alias librechat-logs='cd /opt/librechat && docker compose logs -f'
# END LIBRECHAT ALIASES
EOF
  # Images are NOT pre-pulled on the reference VM; first librechat-start pulls them.
}

step_tools_dir() {
  local T="$H/tools"
  if [[ -f "$SCRIPT_DIR/assets/tools.tar.gz" ]]; then
    tar -xzf "$SCRIPT_DIR/assets/tools.tar.gz" -C "$H"
    return 0
  fi
  warn "assets/tools.tar.gz not found: downloading public upstream builds instead (hashes will differ; SharpRPortFrwd.exe has no public build)"
  mkdir -p "$T"
  local SC=https://raw.githubusercontent.com/Flangvik/SharpCollection/master/NetFramework_4.7_x64
  local PSP=https://raw.githubusercontent.com/S3cur3Th1sSh1t/PowerSharpPack/master/PowerSharpBinaries
  local -A files=(
    [Rubeus.exe]=$SC/Rubeus.exe
    [Certify.exe]=$SC/Certify.exe
    [SharpMove.exe]=$SC/SharpMove.exe
    [SharpView.exe]=$SC/SharpView.exe
    [StandIn.exe]=$SC/StandIn.exe
    [Whisker.exe]=$SC/Whisker.exe
    [sharpshares.exe]=$SC/SharpShares.exe
    [SpoolSample.exe]=https://raw.githubusercontent.com/r3motecontrol/Ghostpack-CompiledBinaries/master/SpoolSample.exe
    [PetitPotam.exe]=https://raw.githubusercontent.com/topotam/PetitPotam/main/PetitPotam.exe
    [PsExec64.exe]=https://live.sysinternals.com/PsExec64.exe
    [PowerView.ps1]=https://raw.githubusercontent.com/PowerShellMafia/PowerSploit/dev/Recon/PowerView.ps1
    [Invoke-Rubeus.ps1]=$PSP/Invoke-Rubeus.ps1
    [Invoke-Certify.ps1]=$PSP/Invoke-Certify.ps1
    [Invoke-Whisker.ps1]=$PSP/Invoke-Whisker.ps1
    [Invoke-StandIn.ps1]=$PSP/Invoke-StandIn.ps1
    [Invoke-Sharpshares.ps1]=$PSP/Invoke-Sharpshares.ps1
    [aspxspy.aspx]=https://raw.githubusercontent.com/tennc/webshell/master/net-friend/aspx/aspxspy.aspx
  )
  local f
  for f in "${!files[@]}"; do
    [[ -s "$T/$f" ]] || dl "${files[$f]}" "$T/$f" || warn "could not fetch $f"
  done
  # From Empire's module_source (identical to the reference VM's copies)
  cp -n /opt/empire/empire/test/data/module_source/credentials/Invoke-Mimikatz.ps1 "$T/" 2>/dev/null \
    || cp -n /opt/empire/empire/server/data/module_source/credentials/Invoke-Mimikatz.ps1 "$T/" 2>/dev/null || true
  cp -n /opt/empire/empire/server/data/module_source/management/Invoke-RunAs.ps1 "$T/" 2>/dev/null || true
  [[ -d "$T/ntlm_theft/.git" ]] || git clone -q https://github.com/Greenwolf/ntlm_theft "$T/ntlm_theft" || true
  git -C "$T/ntlm_theft" checkout -q "$NTLM_THEFT_REF" 2>/dev/null || true
  [[ -d "$T/Responder/.git" ]] || git clone -q https://github.com/lgandx/Responder "$T/Responder" || true
  git -C "$T/Responder" checkout -q "$RESPONDER_REF" 2>/dev/null || true
  if [[ ! -d "$T/Invoke-SocksProxy" ]]; then
    git clone -q --depth 1 https://github.com/p3nt4/Invoke-SocksProxy "$T/Invoke-SocksProxy" || true
    rm -rf "$T/Invoke-SocksProxy/.git"
  fi
  # curl logging wrappers
  cat >"$T/wrapper-verbose.py" <<'EOF'
#!/usr/bin/env python3
#================================================================
#     Author          @pwneip
#     Date            1 Dec 2019
#
#     Custom wrapper that logs all curl requests
#================================================================

import logging
import sys
from subprocess import call
from os import environ, uname
from time import gmtime

if 'SUDO_USER' in environ.keys():
    user = environ["SUDO_USER"]
else:
    user = environ["USER"]

log_file = environ["HOME"] + "/.curl.log"

logging.basicConfig(level=logging.DEBUG, filename=log_file, filemode="a+",
    format="%(asctime)s " + uname()[1] + " - " + user + " - %(message)s",
    datefmt='%Y-%m-%dT%H:%M:%SZ -')

logging.Formatter.converter = gmtime

logger = logging.getLogger("tool_logger")

logger.debug("curl " + ' '.join(sys.argv[1:]))

call(['curl']+sys.argv[1:]) #direct to curl to bypass alias
EOF
  cat >"$T/wrapper-terse.py" <<'EOF'
#!/usr/bin/env python3
import logging, sys
from subprocess import call
from os import environ, uname
from time import gmtime
user = (environ["SUDO_USER"] if 'SUDO_USER' in environ.keys() else
    environ["USER"])

log_file = environ["HOME"] + "/.curl.log"
logging.basicConfig(level=logging.DEBUG, filename=log_file, filemode="a+",
    format="%(asctime)s " + uname()[1] + " - " + user + " - %(message)s",
    datefmt='%Y-%m-%dT%H:%M:%SZ -')
logging.Formatter.converter = gmtime
logger = logging.getLogger("tool_logger")
logger.debug("curl " + ' '.join(sys.argv[1:]))
call(['curl']+sys.argv[1:])
EOF
  chmod 755 "$T"/*.py 2>/dev/null || true
}

step_ssh_client() {
  install -d -m 700 "$H/.ssh"
  [[ -f "$H/.ssh/authorized_keys" ]] || install -m 600 /dev/null "$H/.ssh/authorized_keys"
  if [[ ! -f "$H/.ssh/config" ]]; then
    cat >"$H/.ssh/config" <<'EOF'
Host *
    IdentitiesOnly yes

Host *
    ServerAliveCountMax 4
    ServerAliveInterval 15
    ForwardAgent yes
    # So that the keys in your localmachine are used across hops
EOF
    chmod 600 "$H/.ssh/config"
  fi
}

step_desktop_system_dconf() {
  write_root /etc/dconf/profile/user 0644 <<'EOF'
user-db:user
system-db:local
EOF
  write_root /etc/dconf/db/local.d/01-desktop-icons 0644 <<'EOF'
[org/gnome/shell/extensions/ding]
start-corner='top-left'
EOF
  write_root /etc/dconf/db/local.d/02-favorite-apps 0644 <<'EOF'
[org/gnome/shell]
favorite-apps=['org.gnome.Terminal.desktop', 'org.gnome.Nautilus.desktop', 'firefox_firefox.desktop', 'code.desktop']
EOF
  write_root /etc/dconf/db/local.d/03-convenience 0644 <<'EOF'
[org/gnome/desktop/session]
idle-delay=uint32 0

[org/gnome/desktop/screensaver]
lock-enabled=false
idle-activation-enabled=false

[org/gnome/settings-daemon/plugins/power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
power-button-action='nothing'
idle-dim=false

[org/gnome/desktop/notifications]
show-in-lock-screen=false

[org/gnome/shell]
disable-user-extensions=false

[org/gnome/desktop/interface]
clock-show-seconds=true
clock-show-weekday=true

[org/gnome/desktop/privacy]
remember-recent-files=true
recent-files-max-age=30
EOF
  sudo dconf update || warn "dconf update failed"
}

step_desktop_user() {
  # Desktop/terminal settings (the user DB overrides the system defaults above).
  # No `set -e` here: a schema missing outside a GNOME session must not abort.
  user_dconf bash -s <<'EOF'
gs() { gsettings set "$@" 2>/dev/null || true; }
gs org.gnome.desktop.interface font-name 'Ubuntu Sans 11'
gs org.gnome.desktop.interface monospace-font-name 'Ubuntu Sans Mono 13'
gs org.gnome.desktop.interface color-scheme 'default'
gs org.gnome.desktop.interface clock-show-seconds true
gs org.gnome.desktop.interface clock-show-weekday true
gs org.gnome.desktop.session idle-delay 'uint32 0'
gs org.gnome.desktop.screensaver lock-enabled false
gs org.gnome.desktop.screensaver idle-activation-enabled false
gs org.gnome.settings-daemon.plugins.power idle-dim false
gs org.gnome.settings-daemon.plugins.power power-button-action 'nothing'
gs org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing'
gs org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type 'nothing'
gs org.gnome.desktop.notifications show-in-lock-screen false
gs org.gnome.desktop.privacy remember-recent-files true
gs org.gnome.desktop.input-sources sources "[('xkb', 'us')]"
gs org.gnome.shell favorite-apps "['org.gnome.Terminal.desktop', 'org.gnome.Nautilus.desktop', 'firefox_firefox.desktop', 'code.desktop']"
gs org.gnome.shell disable-user-extensions false
gs org.gnome.shell.extensions.ding start-corner 'top-left'
gs org.gnome.nautilus.preferences default-folder-viewer 'icon-view'
gs org.gtk.gtk4.Settings.FileChooser sort-directories-first true

# GNOME Terminal default profile (GNOME's built-in default UUID).
# Font: system monospace = Ubuntu Sans Mono 13 (profile's own font is Monospace 12, unused).
P=b1dcc9dd-5262-4d8d-a863-c897e6d979b9
gs org.gnome.Terminal.ProfilesList list "['$P']"
gs org.gnome.Terminal.ProfilesList default "'$P'"
PP="org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:$P/"
gs "$PP" use-system-font true
gs "$PP" font 'Monospace 12'
gs "$PP" use-theme-colors true
gs "$PP" use-theme-transparency true
gs "$PP" scrollback-lines 10000
gs "$PP" scrollback-unlimited false
gs "$PP" default-size-columns 80
gs "$PP" default-size-rows 24
EOF

  # Desktop launchers. GNOME's desktop (DING) draws a blank/generic ("looks
  # like a file") icon when it can't resolve a bare icon *name*, so resolve to
  # an absolute icon path that actually exists on this machine.
  local D="$H/Desktop"; mkdir -p "$D"
  resolve_icon() {  # echo an absolute icon path, else the bare name unchanged
    local n="$1" p ic
    [[ "$n" == /* ]] && { echo "$n"; return; }
    for p in "/usr/share/pixmaps/$n.png" "/usr/share/pixmaps/$n.xpm" \
             /usr/share/icons/hicolor/*/apps/"$n".png; do
      [[ -f "$p" ]] && { echo "$p"; return; }
    done
    # Fall back to the Icon= of the app's own packaged .desktop, resolved to a
    # file (handles apps that ship their icon outside /usr/share/pixmaps).
    if [[ -f "/usr/share/applications/$n.desktop" ]]; then
      ic=$(awk -F= '/^Icon=/{print $2; exit}' "/usr/share/applications/$n.desktop")
      [[ "$ic" == /* && -f "$ic" ]] && { echo "$ic"; return; }
      for p in "/usr/share/pixmaps/$ic.png" /usr/share/icons/hicolor/*/apps/"$ic".png; do
        [[ -f "$p" ]] && { echo "$p"; return; }
      done
    fi
    echo "$n"
  }
  mk() {
    local icon; icon=$(resolve_icon "$5")
    printf '[Desktop Entry]\nVersion=1.0\nType=Application\nName=%s\nComment=%s\nExec=%s\nIcon=%s\nTerminal=false\nCategories=%s\n' "$2" "$3" "$4" "$icon" "$6" >"$D/$1"
    chmod 755 "$D/$1"
  }
  mk antigravity.desktop    "Google Antigravity" "AI-powered IDE by Google"  "/usr/bin/antigravity --no-sandbox %F" antigravity "Development;IDE;"
  mk code.desktop           "Visual Studio Code" "Code Editing. Redefined."  "/usr/bin/code --no-sandbox %F"        vscode      "Development;IDE;"
  mk windsurf.desktop       "Windsurf"           "AI-powered IDE by Codeium" "/usr/bin/windsurf --no-sandbox %F"    windsurf    "Development;IDE;"
  mk librechat.desktop      "LibreChat"          "Open LibreChat in browser" "xdg-open http://localhost:3080"       web-browser "Network;Chat;"
  mk firefox.desktop        "Firefox"            "Web Browser"               "firefox %u"                           firefox     "Network;WebBrowser;"
  mk google-chrome.desktop  "Google Chrome"      "Web Browser"               "/usr/bin/google-chrome-stable %U"     google-chrome "Network;WebBrowser;"
  for f in "$D"/*.desktop; do user_dconf gio set "$f" metadata::trusted true 2>/dev/null || true; done
  sudo gtk-update-icon-cache -f /usr/share/icons/hicolor >/dev/null 2>&1 || true

  # Chrome as default browser
  user_dconf xdg-settings set default-web-browser google-chrome.desktop 2>/dev/null || true
  xdg-mime default google-chrome.desktop text/html x-scheme-handler/http x-scheme-handler/https x-scheme-handler/about x-scheme-handler/unknown 2>/dev/null || true

  # VS Code extension (Cline)
  command -v code >/dev/null && code --install-extension saoudrizwan.claude-dev --force >/dev/null 2>&1 || true
}

step_display_manager() {
  # Ubuntu 24.04 defaults to a Wayland GNOME session, under which VMware
  # host<->guest copy/paste and drag-and-drop DO NOT work. The reference VM
  # runs Xorg (WaylandEnable=false) with autologin, which is what makes the
  # clipboard work. Replicate that. (Takes effect after a reboot / GDM restart.)
  [[ -d /etc/gdm3 ]] || { warn "gdm3 not present (not Ubuntu Desktop?); skipping"; return 0; }
  write_root /etc/gdm3/custom.conf 0644 <<EOF
[daemon]
AutomaticLoginEnable=true
AutomaticLogin=$U
WaylandEnable=false
[security]
[xdmcp]
[chooser]
[debug]
EOF
  # open-vm-tools-desktop provides the clipboard agent; make sure it's enabled.
  sudo systemctl enable --now open-vm-tools 2>/dev/null || true
}

step_cleanup() {
  $APT autoremove || true
  sudo chown -R "$U:$U" "$H/.config" "$H/.local" 2>/dev/null || true
}

# =============================================================================
main() {
  exec > >(tee -a "$LOG") 2>&1
  log "Building VM for user '$U' — $(date -u)"
  sudo -v || { echo "sudo is required"; exit 1; }
  # keep sudo alive until passwordless sudo is in place
  ( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &

  run_step "Passwordless sudo"                 step_sudo
  run_step "Base system + apt packages"        step_base_system
  run_step "Docker CE (standalone)"            step_docker
  run_step "Third-party repos + apps"          step_third_party_repos
  run_step "Users & groups"                    step_users_groups
  run_step "System services (ssh/apache/mysql/docker)" step_services
  run_step "VMware shared folders"             step_vmware
  run_step "pyenv + goenv"                     step_pyenv_goenv
  run_step "Empire (+pwsh, mono, mysql, poetry)" step_empire
  run_step "Impacket"                          step_impacket
  run_step "Responder"                         step_responder
  run_step "Ruby tools (CeWL, evil-winrm)"     step_ruby_tools
  run_step "ffuf + uv"                         step_binaries
  run_step "Burp Suite Community"              step_burp
  # docker group membership isn't active in this shell yet: steps use sg / sudo
  run_step "BloodHound CE"                     step_bloodhound
  run_step "VECTR"                             step_vectr
  run_step "Rootless Docker"                   step_rootless_docker
  run_step "LibreChat"                         step_librechat
  run_step "Home tools folder"                 step_tools_dir
  run_step "SSH client config"                 step_ssh_client
  run_step "GNOME system defaults"             step_desktop_system_dconf
  run_step "GNOME user/terminal settings"      step_desktop_user
  run_step "Display manager (Xorg + autologin, fixes VMware clipboard)" step_display_manager
  run_step "Netplan + GRUB"                    step_network_boot
  run_step "Cleanup"                           step_cleanup

  echo
  if ((${#FAILED[@]})); then
    warn "Finished with ${#FAILED[@]} failed step(s): ${FAILED[*]}"
    warn "Fix the cause and re-run; completed steps are skipped or harmless to repeat."
    warn "Re-run only the failed ones, e.g.:  ONLY=\"step_vectr step_empire\" ./setup-red-team-workstation.sh"
  else
    log "All steps completed."
  fi
  echo "Reboot now to apply group membership, networking and GNOME settings:  sudo reboot"
}

main "$@"
