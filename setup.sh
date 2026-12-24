#!/usr/bin/env bash
#
# Sets up a homelab host: Docker, Tailscale, and every service under services/.
#
#   curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/setup.sh | sudo bash
#   curl -fsSL .../setup.sh | sudo bash -s -- athenaeum     # only the named services
#
#   ./setup.sh               # the same, from a checkout of the repository
#   ./setup.sh athenaeum
#
# Piped from curl it has no services/ folder beside it, so it first clones the
# repository into HOMELAB_DIR, or updates the clone already there, and then
# runs the setup.sh of that clone.
#
# It is idempotent: run it again after pushing changes, adding a service, or
# to pull newer images. Anything already in place is left alone.
#
# Environment (all optional):
#   TS_AUTHKEY     Tailscale auth key, for a first-time unattended `tailscale up`.
#                  Without it, `tailscale up` prints a login URL to open.
#   TS_HOSTNAME    Name this machine gets on the tailnet (first login only).
#   TS_TAGS        Tailscale tags it logs in with (first login only). Services
#                  can only be published by a tagged machine. Default:
#                  tag:homelab, which the tailnet policy file must define.
#   HOMELAB_DATA   Where services keep their data. Default: /mnt/Datos, the
#                  machine's second disk.
#   HOMELAB_REPO   Repository cloned when piped from curl.
#                  Default: https://github.com/manzanit0/homelab.git.
#   HOMELAB_DIR    Where that clone lives. Default: /opt/homelab.
#
# A service is a folder under services/ holding a compose.yaml. See README.md.

set -euo pipefail

{ # Braces make bash read the whole script before running any of it, so a
  # download cut short runs nothing and no command can swallow the rest.

export HOMELAB_DATA="${HOMELAB_DATA:-/mnt/Datos}"
HOMELAB_REPO="${HOMELAB_REPO:-https://github.com/manzanit0/homelab.git}"
HOMELAB_DIR="${HOMELAB_DIR:-/opt/homelab}"
TS_TAGS="${TS_TAGS-tag:homelab}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# -- preflight ----------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "this script provisions a Linux host; run it on the homelab machine"

# Piped from curl there is no script file: nothing to re-run under sudo, and no
# services/ folder next to it.
piped=1
[[ -f "${BASH_SOURCE[0]:-}" ]] && piped=0

if [[ $EUID -ne 0 ]]; then
  [[ $piped -eq 0 ]] || die "run it as root: curl -fsSL <url of setup.sh> | sudo bash"
  have sudo || die "run as root, or install sudo"
  exec sudo --preserve-env=TS_AUTHKEY,TS_HOSTNAME,TS_TAGS,HOMELAB_DATA,HOMELAB_REPO,HOMELAB_DIR \
    bash "${BASH_SOURCE[0]}" "$@"
fi

have curl || die "curl is required"

# fetch_checkout: clone the repository into HOMELAB_DIR, or bring the clone
# there up to date. Files git ignores, such as a service's .env, are kept.
fetch_checkout() {
  if ! have git; then
    have apt-get || die "git is required"
    log "installing git"
    DEBIAN_FRONTEND=noninteractive apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q git
  fi

  if [[ -d "$HOMELAB_DIR/.git" ]]; then
    log "updating $HOMELAB_DIR"
    git -C "$HOMELAB_DIR" pull --ff-only --quiet \
      || die "could not update $HOMELAB_DIR: it has local changes or no longer follows $HOMELAB_REPO"
  elif [[ -e "$HOMELAB_DIR" && -n "$(ls -A "$HOMELAB_DIR" 2>/dev/null)" ]]; then
    die "$HOMELAB_DIR exists and is not a clone of the homelab repository"
  else
    log "cloning $HOMELAB_REPO into $HOMELAB_DIR"
    git clone --quiet "$HOMELAB_REPO" "$HOMELAB_DIR"
  fi
}

if [[ $piped -eq 1 ]]; then
  fetch_checkout
  exec bash "$HOMELAB_DIR/setup.sh" "$@"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# download_and_run URL: fetch an installer to a file, then run it. Kept apart
# from a `curl | sh` so a dropped connection cannot run half a script.
download_and_run() {
  local tmp
  tmp="$(mktemp)"
  curl -fsSL "$1" -o "$tmp"
  sh "$tmp"
  rm -f "$tmp"
}

# enable_service NAME: start NAME now and on every boot. A no-op on hosts
# without systemd, where the package's own init takes care of it.
enable_service() {
  if have systemctl && [[ -d /run/systemd/system ]]; then
    systemctl enable --now "$1"
  fi
}

# -- docker -------------------------------------------------------------------

install_docker() {
  if have docker && docker compose version >/dev/null 2>&1; then
    log "docker already installed ($(docker --version))"
  else
    log "installing docker"
    download_and_run https://get.docker.com
  fi

  # Containers only come back after a reboot if the daemon does.
  enable_service docker
  enable_service containerd

  # Nobody is added to the docker group: membership is root without a
  # password. Use `sudo docker ...`, which asks for one.
}

# -- tailscale ----------------------------------------------------------------

tailscale_running() {
  tailscale status --json 2>/dev/null | grep -q '"BackendState": "Running"'
}

# tailscale_tagged: whether this machine is on the tailnet under a tag, not
# under the person who logged it in. Only a tagged machine may host Tailscale
# Services. Without its peers, the status holds a "Tags" key only for itself.
tailscale_tagged() {
  tailscale status --json --peers=false 2>/dev/null | grep -q '"Tags"'
}

install_tailscale() {
  if have tailscale; then
    log "tailscale already installed ($(tailscale version | head -n1))"
  else
    log "installing tailscale"
    download_and_run https://tailscale.com/install.sh
  fi
  enable_service tailscaled

  if tailscale_running; then
    log "tailscale already connected"
    return
  fi

  log "connecting to tailscale"
  local args=(up) keyfile=""
  [[ -n "${TS_HOSTNAME:-}" ]] && args+=("--hostname=$TS_HOSTNAME")
  [[ -n "$TS_TAGS" ]] && args+=("--advertise-tags=$TS_TAGS")
  if [[ -n "${TS_AUTHKEY:-}" ]]; then
    # Via a file so the key never shows up in the process list.
    keyfile="$(mktemp)"
    chmod 600 "$keyfile"
    printf '%s' "$TS_AUTHKEY" >"$keyfile"
    args+=("--auth-key=file:$keyfile")
  fi
  tailscale "${args[@]}" || {
    [[ -z "$keyfile" ]] || rm -f "$keyfile"
    die "tailscale up failed. If it refused the tag, define $TS_TAGS in the tailnet policy file first: see 'Tailscale setup' in README.md"
  }
  [[ -z "$keyfile" ]] || rm -f "$keyfile"
}

# -- sleep --------------------------------------------------------------------

# disable_sleep: a desktop install suspends the machine when it sits idle,
# which takes every service offline. Masking the sleep targets stops anything
# from suspending or hibernating it: the idle timer, the power button, a menu.
disable_sleep() {
  if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
    return
  fi

  local target todo=()
  for target in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target; do
    [[ "$(systemctl is-enabled "$target" 2>/dev/null || true)" == masked ]] || todo+=("$target")
  done

  if [[ ${#todo[@]} -eq 0 ]]; then
    log "suspend and hibernate already disabled"
    return
  fi
  log "disabling suspend and hibernate"
  systemctl mask "${todo[@]}"
}

# write_file PATH MODE: install stdin at PATH unless it already has exactly
# that content. Succeeds when it wrote the file, fails when nothing changed.
write_file() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  install -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
}

# -- security updates ---------------------------------------------------------

# auto_updates: have the OS install its own security updates every day. Only
# the distribution's packages are covered: not Docker, Tailscale or the
# service images. It never reboots the machine, so a new kernel waits for the
# next reboot.
auto_updates() {
  if ! have apt-get; then
    warn "not a Debian or Ubuntu host: skipping automatic security updates"
    return
  fi

  if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q 'install ok installed'; then
    log "installing unattended-upgrades"
    DEBIAN_FRONTEND=noninteractive apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q unattended-upgrades
  fi

  # Its own file, sorted after the package's 20auto-upgrades: the last value
  # apt reads wins, and the package is free to rewrite its own file.
  if write_file /etc/apt/apt.conf.d/99homelab-auto-upgrades 644 <<'EOF'
// Written by homelab's setup.sh.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  then
    log "turned on automatic security updates"
  else
    log "automatic security updates already on"
  fi

  enable_service apt-daily.timer
  enable_service apt-daily-upgrade.timer
}

# -- service account ----------------------------------------------------------

# service_account: services run as an unprivileged `homelab` account, not as
# root, so a service that gets broken into holds no privileges on the host. It
# has no password, home or shell. Compose files run their containers as it
# with `user: "${HOMELAB_UID}:${HOMELAB_GID}"`.
service_account() {
  if id homelab >/dev/null 2>&1; then
    log "service account homelab already exists"
  else
    log "creating the homelab service account"
    useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin homelab
  fi
  HOMELAB_UID="$(id -u homelab)"
  HOMELAB_GID="$(id -g homelab)"
  export HOMELAB_UID HOMELAB_GID

  # The group that may talk to Docker, for the rare service that has to:
  # compose adds it to that container alone, with `group_add`. Nobody is a
  # member of it.
  HOMELAB_DOCKER_GID="$(getent group docker | cut -d: -f3)"
  export HOMELAB_DOCKER_GID

  # The group that may use the graphics chip, for a service that converts
  # video on it. Empty on a host without one.
  HOMELAB_RENDER_GID="$(getent group render | cut -d: -f3 || true)"
  export HOMELAB_RENDER_GID
}

# -- data disk ----------------------------------------------------------------

# data_disk: when HOMELAB_DATA is a disk of its own, listed in /etc/fstab, it
# has to be mounted. Without it every service would start with an empty
# folder on the system disk, where the mount point is. That holds at boot
# too, so Docker is made to wait for the disk and to stay down without it.
data_disk() {
  if findmnt --fstab -n -M "$HOMELAB_DATA" >/dev/null 2>&1 && ! mountpoint -q "$HOMELAB_DATA"; then
    die "$HOMELAB_DATA is not mounted. Mount it (sudo mount $HOMELAB_DATA) and run this again"
  fi
  mkdir -p "$HOMELAB_DATA"

  if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
    return
  fi
  mkdir -p /etc/systemd/system/docker.service.d
  if write_file /etc/systemd/system/docker.service.d/homelab-data.conf 644 <<EOF
# Written by homelab's setup.sh.
[Unit]
RequiresMountsFor=$HOMELAB_DATA
EOF
  then
    log "docker now waits for $HOMELAB_DATA when the machine boots"
    systemctl daemon-reload
  fi
}

# -- kindle -------------------------------------------------------------------

# kindle_mount: a Kindle plugged in over USB shows up as a small disk
# labelled Kindle, and a machine without a desktop leaves it unmounted. A
# systemd unit mounts it at /mnt/kindle/disk when it appears, writable by the
# service account, and systemd unmounts it when it is unplugged.
#
# Athenaeum has the folder above, /mnt/kindle, as its /kindle, and looks for
# the Kindle in /kindle/disk. The Kindle is mounted one level down on
# purpose. Docker binds whatever is at the top of the path when the container
# starts: were the Kindle mounted on /mnt/kindle itself, a container started
# while it was plugged in would be handed the Kindle's own filesystem, not
# the folder under it. It would then hold on to that filesystem after the
# Kindle was unplugged, and never see the next one. /mnt/kindle is always a
# plain folder, so the container gets the folder, and the Kindle comes and
# goes inside it (see `rslave` in services/athenaeum/compose.yaml).
kindle_mount() {
  # Earlier versions mounted the Kindle on /mnt/kindle itself.
  if [[ -e /etc/systemd/system/mnt-kindle.mount ]]; then
    log "removing mnt-kindle.mount: the Kindle is now mounted at /mnt/kindle/disk"
    systemctl disable --now mnt-kindle.mount >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/mnt-kindle.mount
    systemctl daemon-reload
  fi
  # Anything still mounted there has to go first: /mnt/kindle/disk would
  # otherwise be created on the Kindle, and Docker would bind the Kindle.
  if mountpoint -q /mnt/kindle; then
    umount /mnt/kindle 2>/dev/null || true
    if mountpoint -q /mnt/kindle; then
      warn "/mnt/kindle is mounted and busy: unmount it and run setup.sh again for the Kindle to work"
      return
    fi
  fi
  mkdir -p /mnt/kindle/disk
  if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
    warn "no systemd: a Kindle will not be mounted when it is plugged in"
    return
  fi
  # The container sees mounts made after it started only if the host mount
  # holding /mnt/kindle passes them on, which is what `shared` means. systemd
  # makes every mount shared at boot, so this only fails on a host set up
  # otherwise, where Docker would refuse the `rslave` bind with a vaguer error.
  local propagation
  propagation="$(findmnt -no PROPAGATION -T /mnt/kindle 2>/dev/null || true)"
  [[ "$propagation" == *shared* ]] \
    || warn "the mount holding /mnt/kindle is '${propagation:-unknown}', not shared: Athenaeum will not see a Kindle plugged in after it started"
  # The unit is named after the folder, as systemd requires. `flush` writes
  # a copied book out at once, since a Kindle is pulled out without ejecting.
  if write_file /etc/systemd/system/mnt-kindle-disk.mount 644 <<EOF
# Written by homelab's setup.sh.
[Unit]
Description=Kindle plugged in over USB

[Mount]
What=/dev/disk/by-label/Kindle
Where=/mnt/kindle/disk
Type=vfat
Options=uid=$HOMELAB_UID,gid=$HOMELAB_GID,umask=022,nosuid,nodev,noexec,flush

[Install]
WantedBy=dev-disk-by\x2dlabel-Kindle.device
EOF
  then
    log "a Kindle is now mounted at /mnt/kindle/disk when it is plugged in"
    systemctl daemon-reload
    # Applies new options to one that is mounted already.
    systemctl stop mnt-kindle-disk.mount 2>/dev/null || true
  fi
  systemctl enable mnt-kindle-disk.mount >/dev/null 2>&1 || warn "could not enable mnt-kindle-disk.mount"
  # Enabling only covers the next time it is plugged in.
  if [[ -e /dev/disk/by-label/Kindle ]] && ! mountpoint -q /mnt/kindle/disk; then
    systemctl start mnt-kindle-disk.mount || warn "the Kindle that is plugged in could not be mounted"
  fi
}

# -- watchdog -----------------------------------------------------------------

# install_watchdog: a restart policy only reacts to a container that exits.
# One that stays alive but stops answering is marked `unhealthy` by its
# healthcheck and then left alone. A systemd timer restarts those once a
# minute. Only containers with a restart policy are touched, so one stopped
# or run by hand on purpose is not.
install_watchdog() {
  if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
    warn "no systemd: skipping the watchdog, hung containers will not be restarted"
    return
  fi

  local changed=0
  write_file /usr/local/bin/homelab-watchdog 755 <<'EOF' && changed=1
#!/bin/sh
# Installed by homelab's setup.sh. Restarts unhealthy containers that have a
# restart policy.
docker ps --filter health=unhealthy --format '{{.ID}} {{.Names}}' |
while read -r id name; do
  policy="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$id")"
  case "$policy" in "" | no) continue ;; esac
  echo "restarting unhealthy container $name"
  docker restart "$id" >/dev/null
done
EOF

  write_file /etc/systemd/system/homelab-watchdog.service 644 <<'EOF' && changed=1
[Unit]
Description=Restart unhealthy Docker containers
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/homelab-watchdog
EOF

  write_file /etc/systemd/system/homelab-watchdog.timer 644 <<'EOF' && changed=1
[Unit]
Description=Check for unhealthy Docker containers every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

  if [[ $changed -eq 1 ]]; then
    log "installed the container watchdog"
    systemctl daemon-reload
  else
    log "container watchdog already installed"
  fi
  enable_service homelab-watchdog.timer
}

# -- services -----------------------------------------------------------------

# expose NAME DIR: publish the service on the tailnet according to DIR/serve.
# Each non-comment line is "<https|http> <tailnet port> <local port>". The
# local side is always 127.0.0.1, so the service is not reachable from the LAN
# and the tailnet is the only way in. Re-applying an identical mapping is a
# no-op for `tailscale serve`.
#
# It is published as the Tailscale Service svc:NAME, which gives it a name of
# its own on the tailnet, NAME.<tailnet>.ts.net, apart from the machine's.
# That takes three things done once in the admin console, described under
# "Tailscale setup" in README.md: this machine has a tag, the Service is
# defined there, and this machine is approved as its host.
expose() {
  local name="$1" file="$2/serve" scheme tsport local_port _
  [[ -f "$file" ]] || return 0

  if [[ ! "$name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    warn "$name: not published. The folder name becomes its name on the tailnet, so use only a-z, 0-9 and -"
    return 0
  fi
  if ! tailscale_tagged; then
    warn "$name: not published. This machine has no Tailscale tag yet: see 'Tailscale setup' in README.md"
    return 0
  fi

  while read -r scheme tsport local_port _ || [[ -n "${scheme:-}" ]]; do
    [[ -z "${scheme:-}" || "$scheme" == \#* ]] && { scheme=""; continue; }
    case "$scheme" in
      https | http) ;;
      *) warn "$name: bad line in serve file (scheme must be http or https): $scheme $tsport $local_port"; scheme=""; continue ;;
    esac
    [[ "$tsport" =~ ^[0-9]+$ && "$local_port" =~ ^[0-9]+$ ]] \
      || { warn "$name: bad ports in serve file: $tsport $local_port"; scheme=""; continue; }

    log "$name: svc:$name $scheme:$tsport -> 127.0.0.1:$local_port"
    # `timeout` and `--yes` because serve can wait for a human, for one when
    # HTTPS is not enabled on the tailnet yet; that should be a warning, not
    # a hang.
    if ! timeout 60 tailscale serve --service="svc:$name" --yes "--$scheme=$tsport" "http://127.0.0.1:$local_port"; then
      warn "$name: tailscale serve failed. Check 'Tailscale setup' in README.md: HTTPS certificates are enabled, and the Service svc:$name is defined in the admin console."
    fi
    scheme=""
  done <"$file"
}

# compose NAME ARGS...: run docker compose for the service NAME.
compose() {
  local name="$1" dir="$ROOT/services/$1"
  shift
  docker compose -p "homelab-$name" --project-directory "$dir" -f "$dir/compose.yaml" "$@"
}

# secrets NAME: on the first deploy, create the service's .env from its
# .env.example, with a random secret in place of each <generate>. The .env is
# readable by root only and git ignores it. On later deploys nothing in it is
# changed; a variable the example has gained since is added at the end.
secrets() {
  local dir="$ROOT/services/$1" line secret
  [[ -f "$dir/.env.example" ]] || return 0

  local first=1
  [[ -e "$dir/.env" ]] && first=0
  [[ $first -eq 0 ]] || log "$1: creating .env from .env.example"
  (
    umask 077
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ $first -eq 0 ]]; then
        # Only variables, and only the ones the .env does not set yet.
        [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
        ! grep -q "^${line%%=*}=" "$dir/.env" || continue
        log "$1: adding ${line%%=*} to .env"
      fi
      # Comments keep the word, so the file still explains itself.
      while [[ "$line" != \#* && "$line" == *"<generate>"* ]]; do
        secret="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" || exit 1
        line="${line/<generate>/$secret}"
      done
      printf '%s\n' "$line" >>"$dir/.env"
    done <"$dir/.env.example"
  ) || return 1
}

# data_folders NAME: create every folder under HOMELAB_DATA that the
# service's compose file mounts. They are created for the service account, so
# a container running as it can write there and nobody else can read them;
# Docker would create a missing one owned by root. A folder already there is
# left as it is.
data_folders() {
  local name="$1" sources src dir part parts

  # `config` prints the file with variables filled in and every mount in its
  # long form, one `source:` line each.
  sources="$(compose "$name" config | sed -n 's/^ *source: //p')" || return 1
  while IFS= read -r src; do
    [[ "$src" == "$HOMELAB_DATA"/* ]] || continue
    # One level at a time, so the folders in between are created the same way.
    dir="$HOMELAB_DATA"
    IFS=/ read -ra parts <<<"${src#"$HOMELAB_DATA"/}"
    for part in "${parts[@]}"; do
      dir="$dir/$part"
      [[ -e "$dir" ]] || install -d -m 750 -o homelab -g homelab "$dir" || return 1
    done
  done <<<"$sources"
}

# deploy NAME: pull the service's images, bring it up, then publish it. Every
# service runs images from a registry; nothing is built on the host. `up -d`
# only touches containers whose config or image changed, so this is cheap when
# nothing did.
#
# Each step returns on failure by hand: deploy_services calls this on the left
# of `||`, where bash ignores `set -e`.
deploy() {
  local name="$1" dir="$ROOT/services/$1"
  [[ -f "$dir/compose.yaml" ]] || die "no services/$name/compose.yaml"

  log "$name: deploying"
  secrets "$name" || return 1
  data_folders "$name" || return 1
  compose "$name" up -d --pull always --remove-orphans || return 1
  expose "$name" "$dir"
}

deploy_services() {
  local names=("$@") dir
  if [[ ${#names[@]} -eq 0 ]]; then
    for dir in "$ROOT"/services/*/; do
      [[ -f "$dir/compose.yaml" ]] && names+=("$(basename "$dir")")
    done
  fi
  [[ ${#names[@]} -gt 0 ]] || { warn "no services found under $ROOT/services"; return; }

  local name failed=()
  for name in "${names[@]}"; do
    # One broken service must not stop the others from coming up.
    ( deploy "$name" ) || failed+=("$name")
  done
  [[ ${#failed[@]} -eq 0 ]] || die "failed to deploy: ${failed[*]}"
}

# -- granum -------------------------------------------------------------------

# The parts of services/granum that are not containers: the model, which
# Docker Model Runner serves, and the agent, which runs in a Docker sandbox
# (sbx) kept up by the systemd unit homelab-granum. Its two containers are
# deployed with every other service. See services/granum/README.md.

GRANUM_MODEL="ai/qwen3:8B-Q4_K_M"
# The account the sandbox runs as, and its home. sbx keeps its sandboxes and
# its Docker sign-in under the home of whoever runs it.
GRANUM_HOME=/var/lib/granum

# granum_wanted NAMES...: whether this run deploys granum: it is named, or
# nothing is and so everything is deployed.
granum_wanted() {
  [[ -f "$ROOT/services/granum/sbxenv.yaml" ]] || return 1
  [[ $# -eq 0 ]] && return 0
  local name
  for name in "$@"; do
    [[ "$name" == granum ]] && return 0
  done
  return 1
}

# as_granum CMD...: run CMD as the granum account.
as_granum() {
  ( cd "$GRANUM_HOME" && runuser -u granum -- env HOME="$GRANUM_HOME" "$@" )
}

# granum_model: install Docker Model Runner and download the model, 5 GB,
# once.
granum_model() {
  if docker model version >/dev/null 2>&1; then
    log "granum: docker model runner already installed"
  else
    have apt-get || { warn "granum: not a Debian or Ubuntu host: install Docker Model Runner by hand"; return 1; }
    log "granum: installing docker model runner"
    DEBIAN_FRONTEND=noninteractive apt-get update -q || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q docker-model-plugin || return 1
  fi

  if docker model inspect "$GRANUM_MODEL" >/dev/null 2>&1; then
    log "granum: model $GRANUM_MODEL already downloaded"
  else
    log "granum: downloading the model $GRANUM_MODEL (5 GB)"
    docker model pull "$GRANUM_MODEL" || return 1
  fi
}

# granum_sbx: install sbx and create the account the sandbox runs as. A
# sandbox is a small virtual machine, so the CPU has to offer KVM and the
# account has to be allowed to use it.
granum_sbx() {
  if [[ ! -e /dev/kvm ]]; then
    warn "granum: no /dev/kvm. Turn on hardware virtualization in the BIOS setup; sandboxes need it"
    return 1
  fi

  if have sbx; then
    log "granum: sbx already installed"
  else
    have apt-get || { warn "granum: not a Debian or Ubuntu host: install sbx by hand"; return 1; }
    log "granum: installing sbx"
    # From Docker's package repository, which installing Docker added.
    DEBIAN_FRONTEND=noninteractive apt-get update -q || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q docker-sbx || return 1
  fi

  if id granum >/dev/null 2>&1; then
    log "granum: account granum already exists"
  else
    log "granum: creating the granum account"
    useradd --system --user-group --create-home --home-dir "$GRANUM_HOME" \
      --shell /usr/sbin/nologin granum || return 1
  fi
  chmod 750 "$GRANUM_HOME"
  if getent group kvm >/dev/null 2>&1; then
    usermod -aG kvm granum || return 1
  fi
}

# granum_sign_in: sbx only works signed in to Docker. It keeps the session
# itself, so this asks once: for a Docker username and an access token,
# created under Account settings, Personal access tokens on Docker Hub.
#
# The token is typed at a prompt that does not show it. It is never an
# argument or a variable in the environment, so it reaches neither the
# screen, the shell's history nor the process list, and it is not written
# anywhere by this script. The prompt reads the terminal, not stdin, which is
# the script itself when it is piped from curl.
granum_sign_in() {
  if as_granum sbx --no-input ls >/dev/null 2>&1; then
    log "granum: sbx already signed in to Docker"
    return 0
  fi

  if ! { : </dev/tty; } 2>/dev/null; then
    warn "granum: sbx is not signed in to Docker and there is no terminal to ask at. Run setup.sh again from one (ssh -t)"
    return 1
  fi

  local user="" token=""
  log "granum: sbx needs a Docker sign-in, once"
  printf 'Docker username: ' >/dev/tty
  IFS= read -r user </dev/tty || true
  # The prompt is read's own (-p), so that echo is off before it shows: a
  # token pasted the instant it appears is not shown either.
  IFS= read -rs -p 'Docker access token (not shown): ' token </dev/tty 2>/dev/tty || true
  printf '\n' >/dev/tty
  if [[ -z "$user" || -z "$token" ]]; then
    warn "granum: no username or token given: sbx is not signed in"
    return 1
  fi

  # `printf` is part of bash, so the token is in no command line.
  if ! printf '%s' "$token" | as_granum sbx --no-input login --username "$user" --password-stdin; then
    warn "granum: the Docker sign-in failed"
    return 1
  fi
  token=""
}

# granum_policy: sbx refuses to create a sandbox until the account has a
# global network policy, chosen once. deny-all: a sandbox reaches nothing but
# what its kits allow, which for granum is the list in kit/map-tools and the
# docker-agent kit's own. The agent acts on what web pages tell it, so where
# it can connect is worth keeping short.
#
# A policy already there is left alone, whichever it is: to change it, run
# `sbx policy reset` as the granum account and then setup.sh again.
granum_policy() {
  # Once initialized, the list holds the account's own ("local") policies.
  if as_granum sbx --no-input policy ls 2>/dev/null | grep -qw local; then
    log "granum: sbx network policy already set"
    return 0
  fi
  log "granum: setting the sbx network policy to deny-all"
  if ! as_granum sbx --no-input policy init deny-all; then
    warn "granum: could not set the sbx network policy"
    return 1
  fi
}

# granum_unit: copy what the sandbox is made from into the account's home,
# and install the systemd unit that runs the agent in it and starts it again
# when it stops.
#
# The copy is what the sandbox mounts as its workspace, so the agent sees
# those few files and not the service folder, which holds the .env. It is
# also what tells a change apart: when a copied file differs from the one in
# the repository, the sandbox is removed and made again, because sbx applies
# some settings, its ports among them, only when it creates one.
granum_unit() {
  if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
    warn "granum: no systemd: the agent is not started"
    return 1
  fi

  local src="$ROOT/services/granum" env="$GRANUM_HOME/env" new changed=0 sbx
  sbx="$(command -v sbx)" || return 1

  new="$(mktemp -d)" || return 1
  cp "$src/agent.yaml" "$src/sbxenv.yaml" "$new/" && cp -R "$src/kit" "$new/kit" || { rm -rf "$new"; return 1; }
  if [[ -d "$env" ]] && diff -rq "$new" "$env" >/dev/null 2>&1; then
    rm -rf "$new"
  else
    changed=1
    systemctl stop homelab-granum.service 2>/dev/null || true
    # Nothing to remove on the first run.
    [[ ! -d "$env" ]] || as_granum "$sbx" --no-input env rm --force "$env" >/dev/null 2>&1 || true
    rm -rf "$env"
    mv "$new" "$env" || return 1
    chown -R granum:granum "$env"
    chmod -R u=rwX,go= "$env"
  fi

  # The server binds every interface inside the sandbox so the published
  # port can reach it; sbxenv.yaml publishes that port on the host's loopback
  # only, which is why it runs without a key. --force applies the plan in
  # sbxenv.yaml without asking, as there is nobody to ask.
  if write_file /etc/systemd/system/homelab-granum.service 644 <<EOF
# Written by homelab's setup.sh.
[Unit]
Description=granum, an AI agent, in a Docker sandbox
After=network-online.target docker.service
Wants=network-online.target

[Service]
User=granum
Environment=HOME=$GRANUM_HOME
WorkingDirectory=$env
ExecStart=$sbx --no-input env run --force . -- serve chat /tmp/agent.yaml --listen 0.0.0.0:8085 --insecure-no-auth
# Or the server would keep running inside the sandbox.
ExecStopPost=-$sbx --no-input stop granum
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF
  then
    changed=1
    systemctl daemon-reload
  fi

  if [[ $changed -eq 1 ]]; then
    log "granum: starting the agent in its sandbox"
    systemctl enable homelab-granum.service >/dev/null 2>&1 || return 1
    systemctl restart homelab-granum.service || return 1
  else
    log "granum: agent already set up"
    systemctl enable --now homelab-granum.service >/dev/null 2>&1 || return 1
  fi
}

# granum_agent: everything above, in order. Each step returns on failure by
# hand: this is called on the left of `||`, where bash ignores `set -e`.
granum_agent() {
  granum_model || return 1
  granum_sbx || return 1
  granum_sign_in || return 1
  granum_policy || return 1
  granum_unit || return 1
}

# -- main ---------------------------------------------------------------------

install_docker
install_tailscale
disable_sleep
auto_updates
install_watchdog
service_account
data_disk
kindle_mount

# The tailnet's DNS suffix, such as tail1234.ts.net, for the compose file of
# a service that has to know its own address: <name>.$HOMELAB_TAILNET.
HOMELAB_TAILNET="$(tailscale status --json --peers=false 2>/dev/null \
  | sed -n 's/.*"MagicDNSSuffix": *"\([^"]*\)".*/\1/p' | head -n 1 || true)"
export HOMELAB_TAILNET
[[ -n "$HOMELAB_TAILNET" ]] \
  || warn "the tailnet has no MagicDNS name; a service that needs its own address will not deploy"

deploy_services "$@"

# After its containers: the agent searches through one of them. A failure
# here leaves every service deployed and only the agent down.
if granum_wanted "$@"; then
  granum_agent || warn "granum: the agent is not running. Fix the above and run setup.sh again; see services/granum/README.md"
fi

log "done"
tailscale serve status 2>/dev/null || true

exit 0
}
