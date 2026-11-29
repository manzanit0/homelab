#!/usr/bin/env bash
#
# One-time bootstrap, run on the homelab machine itself as root, from its own
# keyboard or console. It makes the machine reachable over SSH from your
# computer, so that everything after it (setup.sh) can be done remotely.
#
#   curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/bootstrap.sh | bash -s -- <user> <key>
#   ./bootstrap.sh <user> <key>
#
#   <user>  Account to administer the machine with. Created if missing.
#   <key>   The SSH public key allowed to log in as <user>, one of:
#             gh:<github-user>           every key on that GitHub account
#             "ssh-ed25519 AAAA... me"   a public key, quoted
#             /path/to/key.pub           a file of public keys
#
# What it does, skipping whatever is already in place:
#   1. installs the SSH server and sudo
#   2. creates <user>, asks for its password (sudo needs one), adds it to sudo
#   3. authorizes <key> for <user>
#   4. turns off password logins and root logins over SSH
#
# It is safe to run again, for example to authorize another key.

set -euo pipefail

{ # Braces make bash read the whole script before running any of it, so a
  # download cut short runs nothing and no command can swallow the rest.

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# -- preflight ----------------------------------------------------------------

if [[ $# -ne 2 ]]; then
  echo "usage: bootstrap.sh <user> <gh:github-user | \"public key\" | key-file.pub>" >&2
  echo "       curl -fsSL <url of bootstrap.sh> | bash -s -- <user> <key>" >&2
  exit 2
fi
user="$1" key="$2"

[[ "$(uname -s)" == "Linux" ]] || die "run this on the homelab machine, not on your computer"
[[ $EUID -eq 0 ]] || die "run as root"
have apt-get || die "only Debian and Ubuntu are supported"
[[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "not a valid user name: $user"
[[ "$user" != root ]] || die "pick a user other than root; root logins over SSH get turned off"

has_systemd() { have systemctl && [[ -d /run/systemd/system ]]; }

# -- packages -----------------------------------------------------------------

installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

need=()
for pkg in openssh-server sudo adduser; do
  installed "$pkg" || need+=("$pkg")
done
if [[ "$key" == gh:* ]] && ! installed ssh-import-id; then
  need+=(ssh-import-id)
fi

if [[ ${#need[@]} -gt 0 ]]; then
  log "installing ${need[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q "${need[@]}"
else
  log "ssh server and sudo already installed"
fi

if has_systemd; then
  systemctl enable --now ssh
fi

# -- user ---------------------------------------------------------------------

if id "$user" >/dev/null 2>&1; then
  log "user $user already exists"
else
  log "creating user $user"
  adduser --disabled-password --gecos "" "$user"
fi

# sudo asks for the user's own password, so the account needs one. It is never
# accepted over SSH: step 4 turns password logins off.
#
# The prompt reads the terminal itself, not standard input, which is the
# script when it is piped from curl.
if [[ "$(passwd -S "$user" | awk '{print $2}')" != P ]]; then
  { : </dev/tty; } 2>/dev/null \
    || die "$user has no password yet; run this from a terminal so it can ask for one"
  log "choose a password for $user (sudo will ask for it)"
  passwd "$user" </dev/tty
fi

if id -nG "$user" | grep -qw sudo; then
  log "$user can already use sudo"
else
  log "adding $user to the sudo group"
  usermod -aG sudo "$user"
fi

# -- ssh key ------------------------------------------------------------------

home="$(getent passwd "$user" | cut -d: -f6)"
group="$(id -gn "$user")"
auth="$home/.ssh/authorized_keys"

install -d -m 700 -o "$user" -g "$group" "$home/.ssh"
touch "$auth"

if [[ "$key" == gh:* ]]; then
  log "authorizing the keys of GitHub account ${key#gh:}"
  ssh-import-id -o "$auth" "$key"
else
  if [[ -f "$key" ]]; then
    src="$key"
  else
    src="$(mktemp)"
    printf '%s\n' "$key" >"$src"
  fi
  ssh-keygen -l -f "$src" >/dev/null 2>&1 \
    || die "not an SSH public key. Pass the contents of your .pub file in quotes, a path to it, or gh:<github-user>"

  added=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    if ! grep -qxF "$line" "$auth"; then
      printf '%s\n' "$line" >>"$auth"
      added=$((added + 1))
    fi
  done <"$src"
  [[ "$src" == "$key" ]] || rm -f "$src"
  log "authorized $added new key(s) for $user"
fi

chown "$user:$group" "$auth"
chmod 600 "$auth"

# Never lock the door without a key in hand.
ssh-keygen -l -f "$auth" >/dev/null 2>&1 \
  || die "$auth holds no usable key; leaving SSH settings as they are"

# -- ssh hardening ------------------------------------------------------------

# The first value sshd reads for a setting wins, and Ubuntu's cloud images ship
# a 50-cloud-init.conf that can turn passwords back on, hence the 00- prefix.
conf=/etc/ssh/sshd_config.d/00-homelab.conf
tmp="$(mktemp)"
cat >"$tmp" <<'EOF'
# Written by homelab's bootstrap.sh.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF

mkdir -p /etc/ssh/sshd_config.d /run/sshd
if [[ -f "$conf" ]] && cmp -s "$tmp" "$conf"; then
  log "ssh already accepts keys only"
  rm -f "$tmp"
else
  log "turning off password and root logins over ssh"
  install -m 644 "$tmp" "$conf"
  rm -f "$tmp"
  if ! sshd -t; then
    rm -f "$conf"
    die "sshd rejected the new settings; they were removed and nothing changed"
  fi
  if has_systemd; then
    systemctl try-reload-or-restart ssh
  fi
fi

# Check what sshd will really do, in case the main config never reads the
# drop-in folder or something ahead of it says otherwise.
effective="$(sshd -T 2>/dev/null || true)"
for setting in "passwordauthentication no" "permitrootlogin no"; do
  grep -qx "$setting" <<<"$effective" \
    || warn "sshd is not applying '$setting'; check /etc/ssh/sshd_config for an Include of sshd_config.d and for a conflicting line"
done

# -- done ---------------------------------------------------------------------

addresses="$(hostname -I 2>/dev/null || true)"
log "done. From your computer, before you close this session, check that this logs in:"
for address in $addresses; do
  echo "    ssh $user@$address"
done

exit 0
}
