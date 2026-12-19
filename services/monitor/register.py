#!/usr/bin/env python3
"""Introduce Beszel's agent to its hub, so nothing has to be clicked.

An agent is let in by two things the hub hands out on its settings pages:
its public key, and a registration token. This signs in to the hub as the
admin account from .env, asks for both, and writes them to /keys/key and
/keys/token, which the agent reads (KEY_FILE, TOKEN_FILE). With the token
the agent adds itself to the hub's list of systems.

It runs once on every deploy and does nothing when both files are there
already. So it keeps working after the admin's password is changed on the
hub's settings page, which .env does not follow. To have it ask again,
delete the two files and deploy.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

HUB = os.environ["HUB_URL"].rstrip("/")
KEY_FILE = "/keys/key"
TOKEN_FILE = "/keys/token"


def call(path, body=None, auth=None):
    headers = {"Content-Type": "application/json"}
    if auth:
        headers["Authorization"] = auth
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(HUB + path, data=data, headers=headers)
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.load(response)


def sign_in():
    # The hub answers before it has created the account, for a moment.
    last = None
    for _ in range(30):
        try:
            return call(
                "/api/collections/users/auth-with-password",
                {"identity": os.environ["USER_EMAIL"], "password": os.environ["USER_PASSWORD"]},
            )["token"]
        except (urllib.error.URLError, OSError, KeyError) as err:
            last = err
            time.sleep(2)
    sys.exit(
        f"could not sign in to the hub as {os.environ['USER_EMAIL']}: {last}. "
        "If its password was changed on the hub, add the system by hand there."
    )


def write(path, value):
    tmp = path + ".tmp"
    with open(tmp, "w") as handle:
        handle.write(value)
    # Readable by the agent, which runs as the same account.
    os.chmod(tmp, 0o640)
    os.replace(tmp, path)


def main():
    if all(os.path.isfile(p) and os.path.getsize(p) > 0 for p in (KEY_FILE, TOKEN_FILE)):
        print("the agent already has the hub's key and a token")
        return

    auth = sign_in()
    key = call("/api/beszel/getkey", auth=auth)["key"]
    # Permanent: the token otherwise stops working an hour later, and the
    # agent presents it again whenever its own data folder is lost.
    answer = call("/api/beszel/universal-token?enable=1&permanent=1", auth=auth)
    if not answer.get("active") or not answer.get("token"):
        sys.exit(f"the hub did not turn on its registration token: {answer}")

    write(KEY_FILE, key)
    write(TOKEN_FILE, answer["token"])
    print("wrote the hub's key and a registration token for the agent")


if __name__ == "__main__":
    main()
