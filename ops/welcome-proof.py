#!/usr/bin/env python3
"""Run the local-only SMTP/restart proof. Never uses production data or credentials."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from email import policy
from email.parser import BytesParser
import json
import os
from pathlib import Path
import re
import secrets
import ssl
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--image", default="keila:welcome-followup-proof")
parser.add_argument("--keep", action="store_true", help="Leave the isolated containers running for inspection")
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
state_dir = Path(tempfile.mkdtemp(prefix="keila-welcome-proof-"))
os.chmod(state_dir, 0o700)
project = "keila-welcome-proof-" + secrets.token_hex(3)
app_url = "https://127.0.0.1:18452"
mail_url = "http://127.0.0.1:18453"
delay = 45

def command(argv, name):
    result = subprocess.run(argv, text=True, capture_output=True)
    (state_dir / (name + ".log")).write_text(result.stdout + result.stderr)
    if result.returncode:
        raise RuntimeError(f"{name} failed; see {state_dir / (name + '.log')}")
    return result.stdout

def compose(*argv):
    return command(["docker", "compose", "-p", project, "-f", str(state_dir / "compose.json"), *argv], "compose-" + argv[0])

def rpc(payload):
    encoded = base64.b64encode(json.dumps(payload).encode()).decode()
    code = ('Code.eval_file("/proof-fixture.exs"); '
            f'payload = "{encoded}" |> Base.decode64!() |> Jason.decode!(); '
            'IO.puts("KEILA_PROOF_JSON " <> Jason.encode!(Keila.WelcomeProofFixture.call(payload)))')
    output = compose("exec", "-T", "app", "/opt/app/bin/keila", "rpc", code)
    return json.loads(next(line.removeprefix("KEILA_PROOF_JSON ") for line in output.splitlines()
                           if line.startswith("KEILA_PROOF_JSON ")))

command(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
         "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
         "-keyout", str(state_dir / "server.key"), "-out", str(state_dir / "server.crt")], "certificate")
os.chmod(state_dir / "server.key", 0o600)
tls = ssl.create_default_context(cafile=str(state_dir / "server.crt"))

def request(url, fields=None, raw=False):
    if not url.startswith((app_url + "/", mail_url + "/")):
        raise RuntimeError("Refusing to follow a test URL outside the isolated loopback services")
    data = None if fields is None else urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(url, data=data)
    # No redirect handler: a test must not follow an external success/Access URL.
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *unused):
            return None
    opener = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=tls))
    with opener.open(req, timeout=15) as response:
        content = response.read()
        if raw:
            return content
        return json.loads(content) if response.headers.get("Content-Type", "").startswith("application/json") else content.decode()

def wait_for(fn, label, timeout=90):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = fn()
            if value:
                return value
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(1)
    raise AssertionError("Timed out: " + label)

def messages(address):
    return [item for item in request(mail_url + "/api/v1/messages")["messages"]
            if any(to["Address"] == address for to in item.get("To", []))]

def email_detail(item):
    return request(mail_url + "/api/v1/message/" + item["ID"])

def link_in(item, path):
    body = email_detail(item)["Text"]
    return next(url.rstrip(").,>") for url in re.findall(r"https://[^\s<]+", body) if path in url)

def signup(form_id, address):
    request(app_url + "/forms/" + form_id, {"contact[email]": address, "contact[first_name]": "Reader"})
    wait_for(lambda: messages(address), "confirmation mail")
    assert len(messages(address)) == 1, "Welcome sent before confirmation"
    link = link_in(messages(address)[0], "/double-opt-in/")
    # Race two actual HTTP confirmations on different database connections.
    def confirm():
        try:
            request(link, {})
            return 200
        except urllib.error.HTTPError as error:
            return error.code
    with ThreadPoolExecutor(max_workers=2) as pool:
        statuses = list(pool.map(lambda _: confirm(), range(2)))
    assert 200 in statuses and set(statuses) <= {200, 404}, statuses
    wait_for(lambda: any(m["Subject"] == "Proof Welcome 1" for m in messages(address)), "welcome mail")
    assert [m["Subject"] for m in messages(address)].count("Proof Welcome 1") == 1
    wait_for(lambda: any(r["steps"] and r["steps"][0]["status"] == "sent"
                         for r in status(form_id, address)["runs"]), "recorded welcome handoff")
    return link

def status(form_id, address):
    return rpc({"action": "state", "form_id": form_id, "email": address})

def check_headers(item):
    raw = request(mail_url + "/api/v1/message/" + item["ID"] + "/raw", raw=True)
    parsed = BytesParser(policy=policy.default).parsebytes(raw)
    link = str(parsed["List-Unsubscribe"]).strip("<>")
    assert link.startswith(app_url + "/unsubscribe/")
    assert str(parsed["List-Unsubscribe-Post"]) == "List-Unsubscribe=One-Click"
    detail = email_detail(item)
    assert link in detail["HTML"] and link in detail["Text"], "Footer link missing"
    assert parsed["Message-ID"], "Missing stable outgoing identity"
    return link

db_image = "postgres:17.11-alpine@sha256:b0f9560a2de083e2cc7382e75f808c7381a32852a7ec49117deedb300e552b24"
mail_image = "axllent/mailpit@sha256:23a2ef85bc50853ab3093645d1d64679afd8887e89da5e48a88940c172591a4e"
nginx_image = "nginx:alpine@sha256:fb4658584bd9a916ffb6f6e365f97c25cfdb2923801f551ea08356e695f14ff7"
env = {"DB_URL": "postgres://keila:disposable-proof-only@db/keila",
       "SECRET_KEY_BASE": secrets.token_hex(64), "KEILA_USER": "proof-admin@example.invalid",
       "KEILA_PASSWORD": secrets.token_urlsafe(32), "URL_HOST": "127.0.0.1",
       "URL_SCHEMA": "https", "URL_PORT": "18452", "PORT": "4000",
       "DISABLE_REGISTRATION": "true", "DISABLE_UPDATE_CHECKS": "true", "DISABLE_TZDATA_UPDATES": "true",
       "MAILER_SMTP_HOST": "mail", "MAILER_SMTP_PORT": "1025", "MAILER_SMTP_FROM_EMAIL": "proof@example.invalid",
       "MAILER_SMTP_AUTH_METHOD": "none", "MAILER_SMTP_TLS_MODE": "none"}
config = {"services": {
    "db": {"image": db_image, "environment": {"POSTGRES_USER": "keila", "POSTGRES_DB": "keila",
          "POSTGRES_PASSWORD": "disposable-proof-only"}, "volumes": ["database:/var/lib/postgresql/data"],
          "healthcheck": {"test": ["CMD-SHELL", "pg_isready -U keila -d keila"], "interval": "2s", "timeout": "3s", "retries": 30},
          "networks": ["isolated"]},
    "mail": {"image": mail_image, "networks": ["isolated"]},
    "app": {"image": args.image, "pull_policy": "never", "platform": "linux/arm64", "environment": env,
          "volumes": [str(root / "ops/welcome-proof.exs") + ":/proof-fixture.exs:ro"],
          "depends_on": {"db": {"condition": "service_healthy"}}, "networks": ["isolated"]},
    "gateway": {"image": nginx_image, "ports": ["127.0.0.1:18452:8443", "127.0.0.1:18453:8081"],
          "volumes": [str(state_dir / "nginx.conf") + ":/etc/nginx/conf.d/default.conf:ro",
                      str(state_dir / "server.crt") + ":/proof.crt:ro", str(state_dir / "server.key") + ":/proof.key:ro"],
          "depends_on": ["app", "mail"], "networks": ["isolated", "ingress"]}},
    "networks": {"isolated": {"internal": True}, "ingress": {}}, "volumes": {"database": {}}}
(state_dir / "compose.json").write_text(json.dumps(config))
os.chmod(state_dir / "compose.json", 0o600)
(state_dir / "nginx.conf").write_text("""server {
  listen 8443 ssl; ssl_certificate /proof.crt; ssl_certificate_key /proof.key;
  location / { proxy_pass http://app:4000; proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-Proto https; }
}
server { listen 8081; location / { proxy_pass http://mail:8025; } }
""")

results = {"image": args.image, "project": project, "state_dir": str(state_dir), "checks": []}
try:
    compose("up", "-d")
    wait_for(lambda: request(app_url + "/auth/login"), "application startup")
    wait_for(lambda: request(mail_url + "/api/v1/messages"), "mail sink startup")
    network = json.loads(command(["docker", "network", "inspect", project + "_isolated"], "network-inspect"))[0]
    assert network["Internal"] is True
    fixture = rpc({"action": "seed", "suffix": secrets.token_hex(4), "delay": delay})
    form_id = fixture["form_id"]
    reader = "happy-" + secrets.token_hex(4) + "@example.invalid"
    assert status(form_id, reader)["runs"] == []
    signup(form_id, reader)
    first = next(m for m in messages(reader) if m["Subject"] == "Proof Welcome 1")
    check_headers(first)
    before = status(form_id, reader)
    assert len(before["runs"]) == 1
    steps = before["runs"][0]["steps"]
    assert steps[0]["status"] == "sent" and steps[1]["status"] == "waiting"
    due = datetime.fromisoformat(steps[1]["due_at"].replace("Z", "+00:00"))
    sent = datetime.fromisoformat(steps[0]["sent_at"].replace("Z", "+00:00"))
    assert (due - sent).total_seconds() == delay
    compose("restart", "app")
    wait_for(lambda: request(app_url + "/auth/login"), "restart recovery")
    after = status(form_id, reader)
    assert after["runs"][0]["steps"][1]["due_at"] == steps[1]["due_at"]
    print("PASS confirmed signup, raced confirmation deduplication, exact delay and app restart", flush=True)
    results["checks"].append("confirmation/delay/restart")
    wait_for(lambda: any(m["Subject"] == "Proof Welcome 2" for m in messages(reader)), "delayed follow-up", timeout=90)
    followup = next(m for m in messages(reader) if m["Subject"] == "Proof Welcome 2")
    footer = check_headers(followup)
    wait_for(lambda: status(form_id, reader)["runs"][0]["status"] == "completed", "recorded final handoff")
    final = status(form_id, reader)
    assert final["runs"][0]["status"] == "completed" and len(final["runs"][0]["steps"]) == 2
    assert final["campaigns"] == 0
    request(footer, {"List-Unsubscribe": "One-Click"})
    assert status(form_id, reader)["contact_status"] == "unsubscribed"
    print("PASS actual SMTP follow-up, footer, HTTPS one-click headers and final-step termination", flush=True)
    results["checks"].append("SMTP/headers/footer/final-step")

    reader = "cancel-" + secrets.token_hex(4) + "@example.invalid"
    signup(form_id, reader)
    first = next(m for m in messages(reader) if m["Subject"] == "Proof Welcome 1")
    link = check_headers(first)
    request(link, {"List-Unsubscribe": "One-Click"})
    assert status(form_id, reader)["runs"][0]["status"] == "cancelled"
    compose("restart", "app")
    wait_for(lambda: request(app_url + "/auth/login"), "restart after unsubscribe")
    time.sleep(delay + 3)
    assert not any(m["Subject"] == "Proof Welcome 2" for m in messages(reader))
    assert status(form_id, reader)["campaigns"] == 0
    print("PASS one-click cancellation persists across restart and sends no queued follow-up", flush=True)
    results["checks"].append("unsubscribe/restart/no-send")

    reader = "crash-" + secrets.token_hex(4) + "@example.invalid"
    signup(form_id, reader)
    killed = rpc({"action": "kill_after_acceptance", "form_id": form_id, "email": reader})
    wait_for(lambda: any(m["Subject"] == "Proof Welcome 2" for m in messages(reader)), "SMTP before worker crash")
    interrupted = status(form_id, reader)
    assert interrupted["runs"][0]["steps"][1]["status"] == "sending"
    assert interrupted["runs"][0]["steps"][1]["sent_at"] is None
    compose("restart", "app")
    wait_for(lambda: request(app_url + "/auth/login"), "restart after worker crash")
    rpc({"action": "replay", "message_id": killed["message_id"]})
    wait_for(lambda: status(form_id, reader)["runs"][0]["status"] == "uncertain", "replay to block uncertain handoff")
    time.sleep(3)
    assert [m["Subject"] for m in messages(reader)].count("Proof Welcome 2") == 1
    assert len(status(form_id, reader)["runs"][0]["steps"]) == 2
    print("PASS real SMTP acceptance, killed worker, app restart and job replay: no duplicate handoff", flush=True)
    results["checks"].append("SMTP/crash/restart/replay/no-duplicate")
    results["success"] = True
finally:
    (state_dir / "results.json").write_text(json.dumps(results, indent=2))
    print("Proof evidence:", state_dir / "results.json", flush=True)
    if not args.keep:
        compose("down", "-v")
    else:
        print("Isolated services retained; cleanup with docker compose -p", project, "-f", state_dir / "compose.json", "down -v", flush=True)
