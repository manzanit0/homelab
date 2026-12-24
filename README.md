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

- **First run:** do the [Tailscale setup](#tailscale-setup) beforehand.
  `tailscale up` then prints a login URL and joins the tailnet as
  `tag:homelab`. For an unattended run, pass an auth key:
  `curl ... | sudo TS_AUTHKEY=tskey-... bash`.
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
| `TS_TAGS` | `tag:homelab` | Tailscale tags the machine logs in with, used at first login. |
| `HOMELAB_REPO` | `https://github.com/manzanit0/homelab.git` | Repository cloned when piped from curl. |
| `HOMELAB_DIR` | `/opt/homelab` | Where that clone lives. |

## Tailscale setup

Each service gets a name of its own on the tailnet,
`https://<name>.<tailnet>.ts.net/`, through
[Tailscale Services](https://tailscale.com/docs/features/tailscale-services).
The tailnet has to be set up for that, and the Terraform configuration in
`tailscale/` does it:

- turns on MagicDNS and HTTPS certificates;
- defines a Tailscale Service for every folder under `services/` that has a
  `serve` file, with the tailnet ports that file lists;
- writes the tailnet policy file: it defines `tag:homelab`, lets a machine
  with that tag host those Services without an approval click, and says who
  reaches what (see [Who reaches what](#who-reaches-what));
- puts `tag:homelab` on the machine and turns off its key expiry. Only a
  tagged machine can host a Service.

GitHub Actions applies it: `.github/workflows/tailscale.yml` runs on every
push to `master` that changes `tailscale/`, a service's `serve` file or the
workflow itself, and from the "Run workflow" button on the repository's
Actions page. Each run prints its plan, the changes against the live
tailnet, and then applies it.

It needs one repository secret, `TAILSCALE_API_KEY`: an API access token
from the [admin console](https://login.tailscale.com/admin/settings/keys),
under Settings, Keys. Those expire within 90 days. When the workflow starts
failing to authenticate, generate a new one and update the secret.

When it runs:

- **A service is added or its `serve` file changes:** the push runs it. Let
  it finish before running `setup.sh`.
- **A new machine joins the tailnet:** the tag has to exist first, so the
  workflow has to have run once before `setup.sh` logs the machine in. Then
  press "Run workflow" to have it find the machine and turn off its key
  expiry.

To run it by hand instead, with
[Terraform](https://developer.hashicorp.com/terraform/install) 1.7 or later:

```sh
export TF_VAR_tailscale_api_key=tskey-api-...
export TF_VAR_group_members='{"files": ["someone@example.com"]}'
cd tailscale
terraform init
terraform plan
terraform apply
```

Leave `TF_VAR_group_members` out and the run empties every group.

### Who reaches what

The tailnet's owner and admins reach every device and every service.
Anybody else who joins the tailnet reaches the `music` service straight
away, and beyond that only the services of the groups they are in:

| Group | Services |
| --- | --- |
| everybody | `music` |
| `files` | `files`, `office` |
| `books` | `athenaeum` |
| `code` | `gitea` |
| `ai` | `granum` |
| `films` | `jellyfin` |

That opens the services' addresses and nothing else: not the machine, not
other people's devices. What is open to everybody is `local.everyone` in
`tailscale/main.tf`, and the groups and their services are `local.access`.

Who is in each group is the repository secret `TAILSCALE_GROUP_MEMBERS`, so
that the addresses stay out of this public repository. It is JSON, each
person by the email address they log in to Tailscale with:

```json
{"files": ["someone@example.com"], "books": [], "code": [], "ai": [], "films": []}
```

To let somebody in: invite them to the tailnet in the admin console, which
is all it takes for the music. For more, add their address to the secret
and press "Run workflow". GitHub does not show
a secret back, so keep a copy of the JSON to edit:

```sh
gh secret set TAILSCALE_GROUP_MEMBERS < group-members.json
gh workflow run tailscale.yml
```

Good to know:

- The policy file is replaced whole. Anything edited in the admin console
  that is not in `tailscale/main.tf` is lost on the next run.
- No Terraform state is kept. Every run starts empty and adopts what the
  tailnet already has, so there is nothing to store or lose. The price is
  that nothing is ever deleted: a Service whose folder is gone stays defined
  until it is deleted in the admin console.
- The repository is public and so are the workflow's logs. They show the
  machine's node ID, nothing secret. The plan hides the policy file, because
  it holds the group members' addresses; to see a policy change before it
  is applied, run `terraform plan` by hand, or read the policy in the admin
  console afterwards.
- A tagged machine belongs to the tag, not to the person who logged it in,
  so it reaches no other device: the policy gives the tag nothing.
- Devices need Tailscale 1.94 or later to reach a Service without extra
  settings.
- While the tailnet is not set up, `setup.sh` still deploys a service and
  warns that it is not published.

## Layout

```
bootstrap.sh                  once, on the machine: admin user and SSH access
setup.sh                      provisions the host, deploys every service
services/<name>/compose.yaml  the service (required)
services/<name>/serve         how to publish it on the tailnet (optional)
services/<name>/.env.example  template for its secrets (optional)
services/<name>/.env          its secrets, on the machine only, git-ignored
services/granum/              an AI agent; setup.sh has steps of its own for it
tailscale/main.tf             the tailnet's settings, applied by GitHub Actions
tools/retag/retag.sh          fixes the tags of the music collection
tools/gitea-import/import.sh   copies your GitHub repositories to Gitea
```

Each service is its own compose project (`homelab-<name>`), so one failing or
being removed never affects another. Its data lives wherever its compose
file mounts under `$HOMELAB_DATA`, by convention `$HOMELAB_DATA/<name>`.
`setup.sh` creates those folders, owned by the `homelab` account described
under [Privileges](#privileges).

`setup.sh` hands every compose file these variables:

| Variable | Holds |
| --- | --- |
| `HOMELAB_DATA` | The data disk, `/mnt/Datos`. |
| `HOMELAB_UID`, `HOMELAB_GID` | The `homelab` account, for `user:`. |
| `HOMELAB_DOCKER_GID` | The `docker` group, for the `group_add:` of a service that has to talk to Docker. Only `monitor` does. |
| `HOMELAB_RENDER_GID` | The `render` group, for the `group_add:` of a service that uses the graphics chip. Only `jellyfin` does. |
| `HOMELAB_TAILNET` | The tailnet's DNS suffix, so a service that has to know its own address can write `<name>.${HOMELAB_TAILNET}`. |

A service with passwords keeps them in `services/<name>/.env`, which
compose reads. On the first deploy `setup.sh` creates it from
`.env.example`, putting a random secret in place of each `<generate>`.
After that it never changes what is there, and only adds a variable the
example has gained. It is readable by root only and never leaves the
machine: `sudo cat /opt/homelab/services/<name>/.env`.

`HOMELAB_DATA` is a disk of its own, mounted through `/etc/fstab`.
`setup.sh` refuses to deploy while it is not mounted, and makes Docker wait
for it at boot and stay down without it. Otherwise every service would
start with an empty folder on the system disk.

Athenaeum is at `services/athenaeum`, running
`ghcr.io/manzanit0/athenaeum:latest`. It listens on `127.0.0.1:9000` and is
published at `https://athenaeum.<tailnet>.ts.net/`. Its books and database
are in `/mnt/Datos/athenaeum/data`.

It runs with accounts (`ATHENAEUM_USERS=1` in its compose file): everyone
signs in, admins manage the books and the users, and readers browse, read
and download. The first person to open it becomes its admin, and adds the
others from its Users page. For an admin who is locked out,
`sudo docker exec athenaeum athenaeum -reset-password <username>` prints a
temporary password. The accounts are in `accounts.json` in its data folder.

A Kindle plugged into the machine over USB shows up on Athenaeum's Kindle
page. `setup.sh` installs a systemd unit, `mnt-kindle-disk.mount`, that
mounts the disk labelled `Kindle` at `/mnt/kindle/disk` when it appears,
writable by the `homelab` account. The container has the folder above it,
`/mnt/kindle`, as its `/kindle`, and looks for the Kindle in `/kindle/disk`.
The bind follows the host's mounts (`rslave`), so a Kindle can be plugged
in, unplugged or ejected and plugged in again without restarting anything.
Unplug it when Athenaeum is done copying; there is nothing to eject. If it
is not found, `systemctl status mnt-kindle-disk.mount` and
`lsblk -o NAME,LABEL` say whether the machine sees it. A Kindle path saved
on Athenaeum's Settings page replaces `/kindle/disk`; clear it if the
machine sees the Kindle and Athenaeum does not.

OpenCloud is at `services/files`, for the family's files. It listens on
`127.0.0.1:9001` and is published at `https://files.<tailnet>.ts.net/`.
It has no database: everything it stores is plain files in
`/mnt/Datos/opencloud`, so a copy of that folder made while OpenCloud is
stopped, keeping extended attributes, is a complete backup. The first
sign-in is the `admin` account whose password is in its `.env`; create an
account per person from there.

Collabora Online is at `services/office`. It opens office documents in the
browser for OpenCloud and stores nothing itself. It listens on
`127.0.0.1:9002` and is published at `https://office.<tailnet>.ts.net/`,
which only OpenCloud's page uses. The two containers talk to each other
over a Docker network that `files` creates and `office` joins, so `files`
is deployed first.

Gitea is at `services/gitea`, a git forge running the rootless
`gitea/gitea:1-rootless` image with SQLite. It listens on `127.0.0.1:9004` and
is published at `https://gitea.<tailnet>.ts.net/`. Its repositories and
database are in `/mnt/Datos/gitea/data`, its `app.ini` in
`/mnt/Datos/gitea/config`; a copy of both made while Gitea is stopped is a
complete backup. Nobody can register and sign-in is required to see anything.
Create the admin right after the first deploy; it prints a random password:

```sh
sudo docker exec gitea gitea admin user create --admin --username admin --email admin@localhost --random-password
```

Everybody else is added from the admin pages. Git runs over HTTPS only, with
an access token (Settings, Applications) as the password: SSH is off,
because `tailscale serve` only forwards HTTP.

`tools/gitea-import/import.sh` copies your GitHub repositories into it. Gitea
does the cloning through its migration API, so run it from any device on the
tailnet, not on the machine. It needs `gh` (logged in), `jq` and `curl`, and
a Gitea access token with the scopes `write:repository` and `read:user`:

```sh
export GITEA_URL=https://gitea.<tailnet>.ts.net GITEA_TOKEN=...
tools/gitea-import/import.sh --dry-run     # list what would be copied
tools/gitea-import/import.sh               # copy it
```

A repository already in Gitea is skipped, so it can be run again. Private
repositories stay private. `--mirror` keeps the copies in sync with GitHub
(read-only in Gitea); `--skip-forks`, `--skip-archived`, `--with-metadata`
(issues, pull requests, releases, wiki) and extra owners such as an
organisation are the other options: see `--help`.

Navidrome is at `services/music`, a music server for the browser and for
Subsonic apps on a phone. It listens on `127.0.0.1:9003` and is published
at `https://music.<tailnet>.ts.net/`. Whoever opens that page first creates
the admin account. Its database is in `/mnt/Datos/navidrome`. The music
itself is read, never written, from the folder `MUSIC_FOLDER` in its `.env`:
`/mnt/Heritage/Musica`, on a USB disk. That disk is mounted through this
line in `/etc/fstab`:

```
UUID=6546-0C99 /mnt/Heritage exfat ro,nofail,nosuid,nodev,noexec,x-systemd.before=docker.service,x-systemd.device-timeout=30s 0 0
```

`nofail` lets the machine boot without the disk, and `x-systemd.before`
makes Docker wait for it, up to the timeout, so the music is there when
Navidrome starts. Booted without the disk, Navidrome stays down and
everything else runs. Unplugged while running, Navidrome stays up but
cannot play anything. Either way, after plugging it back in:
`sudo mount -a && sudo docker restart navidrome`.

Navidrome builds its library from the tags inside the files, and
`tools/retag/retag.sh` fixes those. It is not part of `setup.sh`: run it by
hand, as any user, without sudo.

```sh
tools/retag/retag.sh scan            # ask MusicBrainz about every album folder
tools/retag/retag.sh report          # what each album would become
tools/retag/retag.sh write --dry-run # count the changes
tools/retag/retag.sh write           # write the tags
tools/retag/retag.sh undo FILE       # put back what a write replaced
```

Each takes a folder to limit itself to, such as `Soul` or `Soul/Sade`.
An album that MusicBrainz recognises closely enough gets its names, track
numbers and year from there. Any other album gets them from its folders:
genre, artist, album, with titles and track numbers from the tags when they
have them and from the file names when they do not. Names get one capital
at the start of each word, and the genre is the name of the top folder. The
rules are in `retag.py`.

Where the rules get an album wrong, two files beside the scan results
(`~/music-retag`) say what it is, with tabs between the parts. `pins.tsv`
names a folder and either its MusicBrainz release ID or the artist, album,
year and disc to use; the next `scan` looks at that folder again.
`spellings.tsv` gives the Latin spelling of an artist name that MusicBrainz
only has in another script.

`scan` takes hours, only reads the music and can be stopped and run again:
it carries on where it left off. Its answers, the report and the undo files
are in `~/music-retag`. `write` needs the disk mounted read-write and
writable by the user running it, which the `fstab` line above does not
allow. It saves the tags it replaces in an undo file first, then Navidrome
picks the changes up on its next scan.

Jellyfin is at `services/jellyfin`, a media server for the films, in the
browser and in the Jellyfin apps on a phone or a TV. It listens on
`127.0.0.1:9006` and is published at `https://jellyfin.<tailnet>.ts.net/`, so
a device that plays from it has to be on the tailnet. Its database is in
`/mnt/Datos/jellyfin`, and the films are read, never written, from the folder
`MOVIES_FOLDER` in its `.env`: `/mnt/Heritage/Peliculas`, on the same USB
disk as the music. After plugging that disk back in:
`sudo mount -a && sudo docker restart jellyfin`.

Two things are set up once, in the browser:

- Straight after the first deploy, open the page and create the admin. Add a
  library of type Movies with the folder `/media/movies`.
- To convert video on the graphics chip: Dashboard, Playback, Transcoding,
  choose "Video Acceleration API (VAAPI)" with the device
  `/dev/dri/renderD128`.

Beszel is at `services/monitor`, a dashboard of how the machine and every
container are doing: CPU, memory, disks, network and temperatures, with
history and alerts. It listens on `127.0.0.1:9005` and is published at
`https://monitor.<tailnet>.ts.net/`. No group opens it, so only the
tailnet's admins reach it. Sign in with the account in its `.env`:
`sudo cat /opt/homelab/services/monitor/.env`. Its database is in
`/mnt/Datos/monitor/data`.

It is a hub, the page, and an agent, which reads the machine. A third
container runs once on each deploy to hand the agent the hub's key and a
registration token, in `/mnt/Datos/monitor/keys`, so the machine shows up
on the page by itself, as `homelab`. If the admin's password was changed
on the page and those two files are lost, add the system by hand there.

The agent reads Docker's socket for the per-container figures, as the
`homelab` account with the `docker` group added. That access is worth root
on the machine, which is why nothing else here has it. It also lists the
systemd units named `homelab-*`, so granum's agent, which is not a
container, shows beside them.

Granum is at `services/granum`, an AI assistant that runs on the machine:
qwen3 8B on Docker Model Runner, driven by Docker Agent, with a web search
and OpenStreetMap lookups. It is an OpenAI-compatible API, published at
`https://granum.<tailnet>.ts.net/v1` with the model name `granum` and no
key; point a chat app at that. It has no sign-in of its own, so the `ai`
group is the whole of who can use it.

It is the one service that is more than containers, and `setup.sh` has
steps of its own for it, after the services are deployed:

- installs Docker Model Runner and downloads the model, 5 GB, once;
- installs `sbx`, Docker's sandboxes, and creates a `granum` account with
  its home in `/var/lib/granum`;
- asks, once, for a Docker username and access token, because `sbx` only
  works signed in to Docker. The token is typed at a prompt that does not
  show it and is stored by `sbx` alone. Create one on Docker Hub, under
  Account settings, Personal access tokens. With no terminal to ask at, the
  step is skipped with a warning: run the command with `ssh -t`;
- sets `sbx`'s global network policy to deny-all, once, so the sandbox
  reaches only what its kits allow: the list in
  `services/granum/kit/map-tools` and the docker-agent kit's own. A policy
  already there is left as it is;
- installs the systemd unit `homelab-granum`, which runs the agent in a
  sandbox and starts it again when it stops.

The sandbox is a small virtual machine, so the CPU's hardware
virtualization has to be on in the BIOS setup. The agent's API is on
`127.0.0.1:8085`; the proxy container in front of it, on `127.0.0.1:8084`,
is what Tailscale publishes. When `agent.yaml`, `sbxenv.yaml` or the kit
changes, the next `setup.sh` run makes the sandbox again.

```sh
systemctl status homelab-granum
journalctl -u homelab-granum -f
sudo systemctl restart homelab-granum
```

If one of those steps fails, every service is still deployed and only the
agent is down; `setup.sh` says which step and can be run again. More,
including how to run it on a Mac, in `services/granum/README.md`.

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
   https 443 9100
   ```

   That is `<https|http> <tailnet port> <local port>`. The service is
   published at `https://<name>.<tailnet>.ts.net/`, a name of its own, so
   every service can use port 443. Only the local port has to differ from
   the other services'. The folder name becomes that name, so keep it to
   `a-z`, `0-9` and `-`.

   If it needs passwords, add `services/<name>/.env.example` with a line
   such as `DB_PASSWORD=<generate>`, and use `${DB_PASSWORD}` in the compose
   file.

3. Push. That defines its Tailscale Service, through the workflow under
   [Tailscale setup](#tailscale-setup); wait for it to finish.

4. Run the `setup.sh` command from step 2 again.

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

- Removing a service folder does not stop its containers or stop publishing
  it. Use `sudo docker compose -p homelab-<name> down` and
  `sudo tailscale serve clear svc:<name>`, then delete the Service in the
  Tailscale admin console.
- Athenaeum asks everyone to sign in, but only over the tailnet: binding to
  loopback and publishing through Tailscale is what keeps its sign-in
  screen off the LAN and the internet; do not change the port to `0.0.0.0`.
