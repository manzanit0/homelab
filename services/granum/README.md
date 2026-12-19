# granum

A general-purpose assistant that runs entirely on this machine: qwen3 8B on
Docker Model Runner, driven by Docker Agent. It checks factual answers with a web search before replying,
and can look things up in OpenStreetMap when a question needs it.

## On the homelab machine

`setup.sh` deploys it with every other service; see "Granum" in the
README at the top of the repository. In short:

- the two containers in `compose.yaml`, SearXNG and the API proxy, are
  deployed like any service;
- the model runs in Docker Model Runner, which `setup.sh` installs;
- the agent runs in a Docker sandbox, kept up by the systemd unit
  `homelab-granum`, as the `granum` account;
- the API is published at `https://granum.<tailnet>.ts.net/v1`, for the
  `ai` group in `tailscale/main.tf`.

The first run asks for a Docker username and access token at a prompt
that hides the token; `sbx` needs the sign-in and keeps it.

The sandbox's network is deny-all but for what the kits allow. When the
agent needs a new host, add it to `kit/map-tools/map-tools.yaml`. What was
blocked shows with `cd / && sudo -H -u granum sbx policy log`.

What to check after a deploy:

- `systemctl status homelab-granum` shows the agent running, and
  `journalctl -u homelab-granum` shows why if it is not;
- `curl http://127.0.0.1:8084/v1/models` on the machine lists `granum`;
- a question that needs a search gets an answer, which shows the sandbox
  reaches SearXNG and the model on the host at `host.docker.internal`.

## Run it on a Mac

Needs Docker Desktop with Model Runner enabled, and the `docker agent`
plugin. The sandbox target also needs `sbx`.

```sh
make tui           # chat in the docker agent terminal UI
make api           # OpenAI-compatible API on 127.0.0.1:8084
make sandbox-tui   # the terminal UI, with granum inside a Docker sandbox
make sandbox-api   # the same API, served from inside the sandbox
make ask Q="Who won the most recent Tour de France?"
make sandbox-stop  # stop the sandbox
make sandbox-rm    # remove the sandbox
make down          # stop SearXNG and the API proxy
```

Each run target first pulls the model (5 GB, once) and starts the two
containers in `compose.yaml`: SearXNG and the API proxy.

In the sandbox targets the agent and its tools run inside a Docker sandbox
that mounts only this folder. The model and SearXNG stay on the host, and
the sandbox reaches them at `host.docker.internal`. The targets pass
`--force`, so the environment plan in `sbxenv.yaml` is applied without
asking; `sbx env plan .` shows it. `make api` and `make sandbox-api` use the same
address, so run one or the other; a UI set up for one works with both.

`make sandbox-api` stops the sandbox when it ends. A change to the ports in
`sbxenv.yaml` only applies to a new sandbox: run `make sandbox-rm` first.

## What is in here

| File | What it is |
| --- | --- |
| `agent.yaml` | The agent: model, prompt and tools. |
| `compose.yaml`, `searxng/` | SearXNG, the search backend, on `127.0.0.1:8888`, and the API proxy, on `127.0.0.1:8084`. |
| `compose.local.yaml` | Changes to `compose.yaml` for a Mac; the Makefile adds it. |
| `serve` | Publishes the proxy on the tailnet. |
| `proxy.py` | The API proxy: hides the agent's tool calls from chat UIs. Runs in a container. |
| `sbxenv.yaml`, `kit/map-tools/` | The sandbox environment and its v3 mixin kit. |
| `.env`, `.env.example` | SearXNG's secret. `setup.sh` creates the `.env` on the machine; on a Mac, `echo "SEARXNG_SECRET=$(openssl rand -hex 32)" > .env`. |
| `Makefile` | The targets above, for a Mac. |

Tools the agent has:

- `web_search`: asks SearXNG and answers from the result snippets. It cannot
  open pages: a single long page overflows the model's 32k context.
- `geocode`, `reverse_geocode`, `overpass`: OpenStreetMap, through the public
  Nominatim and Overpass servers. The public Overpass server is often
  overloaded and answers 502.

## Connect a chat UI

`make api`, or `make sandbox-api`, serves granum as an OpenAI-compatible
endpoint. Any client that
can talk to a custom OpenAI server can use it:

| Setting | Value |
| --- | --- |
| Base URL | `http://127.0.0.1:8084/v1` on a Mac, `https://granum.<tailnet>.ts.net/v1` for the homelab |
| API key | none |
| Model | `granum` |

Check it from a terminal:

```sh
curl http://127.0.0.1:8084/v1/models
curl http://127.0.0.1:8084/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"granum","messages":[{"role":"user","content":"Hello"}]}'
```

The agent runs its tools itself, on the server, and returns the finished
answer. The UI needs no tools of its own.

### Osaurus

1. Leave `make api` or `make sandbox-api` running.
2. In Osaurus, open **Settings** (⌘,) and pick **Providers** in the sidebar.
3. Click **Add Provider** and choose **Custom**.
4. Fill in:

   | Field | Value |
   | --- | --- |
   | Name | `granum` |
   | Host | `127.0.0.1` |
   | Protocol | HTTP |
   | Port | `8084` |
   | Base Path | `/v1` |
   | Auth Type | No Auth |
   | Request Timeout | 300 s, or disabled |

5. **Save**. The provider card should turn green: Osaurus lists the models
   at `/v1/models` and finds `granum`.
6. In a chat, open the model picker and choose `granum` under that provider.

Raise the timeout because an answer that needs a search takes a while on a
local 8B model, and Osaurus gives up after 60 s by default.

### Things to know

- **No authentication.** The server is reachable on the host's loopback
  only; the sandbox publishes its port there and nowhere else. On the
  homelab, the tailnet policy decides who reaches it: the `ai` group.
- **Use port 8084, not 8085.** The agent itself listens on 8085 and reports
  every tool call it makes. Osaurus and Goose read that as a request to run
  the tool and fail with "web_search is not available in this conversation";
  turning Tools off in Osaurus does not help. The proxy container, on 8084,
  removes those reports and passes the rest through. Docker Agent has no
  setting for this. Open WebUI ignores the reports and works either way.
- **A 502 from port 8084** means the proxy is up but the agent is not: start
  `make api` or `make sandbox-api`.
- **History.** The client sends the whole conversation on every request,
  and the context is 32k tokens, so long chats eventually overflow. Start a
  new chat when that happens.
- **Empty replies.** qwen3 reasons before it answers and now and then stops
  after the reasoning. Send the message again.
