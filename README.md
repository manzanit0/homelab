# homelab

Two scripts that turn a fresh Ubuntu or Debian box into a homelab host:
Docker, Tailscale, and a set of containers that restart on their own and
are reachable only over your tailnet.

Both run straight from this repository, with nothing to copy onto the
machine first:

```sh
# 1. Once, at the machine's own keyboard, as root: admin user and SSH access.
curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/bootstrap.sh | bash -s -- <user> gh:<github-user>

# 2. Whenever something changes, on the machine or over SSH: everything else.
curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/setup.sh | sudo bash
```

A minimal install may lack curl: `apt-get install -y curl`.

## 1. First-time access: `bootstrap.sh`

A machine with only a root account and no SSH access needs one step at its
own keyboard. As root:

```sh
curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/bootstrap.sh | bash -s -- <user> gh:<github-user>
```

It creates `<user>` and asks for a password for it, which `sudo` will ask
for later. It authorizes the SSH keys of that GitHub account to log in as
`<user>`, and turns off password and root logins over SSH. It ends by
printing the `ssh <user>@<address>` command to try from your computer; try
it before leaving the machine.

Instead of `gh:<github-user>`, the key can be a public key in quotes
(`"ssh-ed25519 AAAA... me"`) or the path of a `.pub` file on the machine.
Run it again to authorize another key; what is already in place is left
alone.

## 2. Everything else: `setup.sh`

On the machine, or from your computer:

```sh
ssh -t <user>@<address> 'curl -fsSL https://raw.githubusercontent.com/manzanit0/homelab/master/setup.sh | sudo bash'
```

`-t` lets `sudo` ask for the password and shows the Tailscale login link.

Piped from curl, the script clones this repository into `/opt/homelab`, or
updates the clone already there, and runs the `setup.sh` of that clone. So
the way to change the machine is to push to this repository and run the
command again. Files git ignores, such as a service's `.env`, stay where
they are; an update stops with an error if tracked files were edited on
the machine.

It then installs Docker and Tailscale, turns off suspend and hibernate,
turns on automatic security updates, installs the watchdog described under
[Staying up](#staying-up), and deploys every service. Steps already
done are skipped, so run it whenever you like: after pushing a change,
after adding a service, or to pull newer images.

- **First run:** `tailscale up` prints a login URL. For an unattended run,
  pass an auth key: `curl ... | sudo TS_AUTHKEY=tskey-... bash`.
- **Some services only:** `curl ... | sudo bash -s -- athenaeum`.
- **From a checkout:** `sudo ./setup.sh` and `sudo ./setup.sh athenaeum` do
  the same with the files in that checkout, and fetch nothing.

Every service runs an image from a registry; nothing is built on the host.
Each run pulls every image again, so a moving tag such as `latest` is updated
and a pinned one is left as it is. For a private registry, run
`sudo docker login <registry>` on the host once.

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOMELAB_DATA` | `/mnt/Datos` | Parent of every service's data folder: the machine's second disk. |
| `TS_AUTHKEY` | none | Tailscale auth key for a non-interactive login. |
| `TS_HOSTNAME` | system hostname | Name on the tailnet, used at first login. |
| `HOMELAB_REPO` | `https://github.com/manzanit0/homelab.git` | Repository cloned when piped from curl. |
| `HOMELAB_DIR` | `/opt/homelab` | Where that clone lives. |

Tailscale HTTPS must be enabled for the tailnet (admin console, DNS page) for
`https` entries to work. Use `http` in a service's `serve` file if you would
rather not.

## Layout

```
bootstrap.sh                  once, on the machine: admin user and SSH access
setup.sh                      provisions the host, deploys every service
services/<name>/compose.yaml  the service (required)
services/<name>/serve         how to publish it on the tailnet (optional)
services/<name>/.env          secrets, git-ignored (optional)
```

Each service is its own compose project (`homelab-<name>`), so one failing or
being removed never affects another. Its data lives in
`$HOMELAB_DATA/<name>`, which `setup.sh` creates, owned by the `homelab`
account described under [Privileges](#privileges). It also creates any
folder beneath that one which the compose file mounts.

`HOMELAB_DATA` is a disk of its own, mounted through `/etc/fstab`.
`setup.sh` refuses to deploy while it is not mounted, and makes Docker wait
for it at boot and stay down without it. Otherwise every service would
start with an empty folder on the system disk.

Athenaeum is at `services/athenaeum`, running
`ghcr.io/manzanit0/athenaeum:latest`. It listens on `127.0.0.1:9000` and is
published at `https://<machine>.<tailnet>.ts.net/`. Its books and database
are in `/mnt/Datos/athenaeum/data`.

## Adding a service

1. Create `services/<name>/compose.yaml`:

   ```yaml
   services:
     myapp:
       image: example/myapp:1.2.3
       restart: unless-stopped
       user: "${HOMELAB_UID:?deploy with setup.sh}:${HOMELAB_GID:?deploy with setup.sh}"
       cap_drop: [ALL]
       security_opt: ["no-new-privileges:true"]
       ports:
         - "127.0.0.1:9100:80"          # loopback only
       volumes:
         - ${HOMELAB_DATA:?deploy with setup.sh}/myapp/data:/data
       logging:
         driver: json-file
         options: { max-size: 10m, max-file: "3" }
   ```

2. To reach it over Tailscale, add `services/<name>/serve`:

   ```
   https 8443 9100
   ```

   The machine has one name on the tailnet, so each service takes its own
   tailnet port (443, 8443, 10000 are the ports Tailscale serves over
   HTTPS), and its own local port.

3. Push, then run the `setup.sh` command from step 2 again.

## Staying up

- `restart: unless-stopped` brings a container back after a crash, an
  out-of-memory kill or a Docker restart.
- `setup.sh` enables the `docker` and `tailscaled` systemd units, so
  everything comes back after a reboot.
- `setup.sh` masks the systemd sleep targets, so a desktop install cannot
  suspend or hibernate the machine when it sits idle. To undo it:
  `sudo systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target`.
- Coming back after a power cut is a firmware setting that no script can
  change. Set it once by hand: enter the BIOS setup at boot and set the
  option for what happens when power returns (named along the lines of
  "AC power loss" or "restore on AC power loss") to power on.
- Docker restarts crashed containers but not ones that are alive and
  unhealthy (a hung process still passing as running). `setup.sh` installs
  `homelab-watchdog` and a systemd timer that runs it every minute and
  restarts any unhealthy container that has a restart policy. A service
  needs a `healthcheck` (Athenaeum's image has one) for this to apply.
  See what it did with `journalctl -u homelab-watchdog`.

## Privileges

- **Services do not run as root.** `setup.sh` creates a `homelab` account
  with no password, home or shell, and passes its ids to compose as
  `HOMELAB_UID` and `HOMELAB_GID`. A service runs as it through the `user`,
  `cap_drop` and `security_opt` lines shown under
  [Adding a service](#adding-a-service). An image that has to start as root,
  or needs a port below 1024, leaves those lines out or adds back the
  capability it needs.
- **Data folders belong to `homelab`.** `setup.sh` creates
  `$HOMELAB_DATA/<name>` for it, closed to other accounts, and leaves a
  folder that already exists as it is. To hand an existing one over:
  `sudo chown -R homelab: /mnt/Datos/<name>`.
- **Docker needs `sudo`.** Nobody is put in the `docker` group, because
  membership is root without a password. Use `sudo docker ps`,
  `sudo docker logs athenaeum` and so on.
- **The OS updates itself.** `setup.sh` turns on `unattended-upgrades`,
  which installs Ubuntu's security updates daily. It does not update Docker
  or Tailscale and never reboots the machine, so a new kernel takes effect
  at the next reboot.

## Notes

- Removing a service folder does not stop its containers or remove its
  `tailscale serve` mapping. Use `sudo docker compose -p homelab-<name> down`
  and `sudo tailscale serve --https=<port> off`.
- Athenaeum has no sign-in. Binding to loopback and publishing through
  Tailscale is what keeps it private; do not change the port to `0.0.0.0`.
