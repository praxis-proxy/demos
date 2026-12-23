#!/usr/bin/env python3
"""Interactive agent REPL for the token rate-limit demo (the recording's bottom pane).

An agent that calls a shared model through the Praxis gateway. The gateway caps the
TOKENS each agent may consume per model; this REPL drives the calls and shows the
gateway admit (200) or deny (429 / 401).

Commands:
  <text>            send a chat completion as the current agent, on the current model
  /model <name>     choose the model to call (default: small)
  /as <who>         act as: agent-blue | agent-green | nosub | none  (none = no token)
  /help             show commands
  /quit             exit

The agent never chooses how many tokens a call spends. For the demo, each request
carries an X-Mock-Total-Tokens header that programs what the mock model reports, taken
in order from DEMO_TOKEN_PLAN, so the budget runs out exactly where the script wants
it to. The header is test input to the model fixture only; the gateway never reads it.

The gateway does not expose its counters. The "Spent so far" line is DERIVED: the
sum of the usage every admitted response reported, per agent and model, against the
budget. That is what the limiter charges.

Env:
  GATEWAY_URL   default http://127.0.0.1:8096
  TOKENS_DIR    default jwt/tokens
  MAX_TOKENS    per-agent, per-model budget in token-policy.yaml (default 90)
  MISSING_CHARGE   missing_usage_charge in token-policy.yaml (default 40)
  DEMO_TOKEN_PLAN  comma-separated usage the model reports, one entry per chat
                   call, in order: a number, `0`, `none` (no usage) or `fail` (the
                   model answers 500); default 30
"""
import os
import sys

import httpx

GATEWAY = os.environ.get("GATEWAY_URL", "http://127.0.0.1:8096").rstrip("/")
TOKENS_DIR = os.environ.get("TOKENS_DIR", "jwt/tokens")
MAX_TOKENS = int(os.environ.get("MAX_TOKENS", "90"))
MISSING_CHARGE = int(os.environ.get("MISSING_CHARGE", "40"))

B = "\033[1;34m"; G = "\033[1;32m"; R = "\033[1;31m"; Y = "\033[1;33m"; D = "\033[2m"; NC = "\033[0m"

IDENTITIES = {
    "agent-blue": "agent-blue.jwt",
    "agent-green": "agent-green.jwt",
    "nosub": "nosub.jwt",
    "none": None,
}


def load_token(name):
    fn = IDENTITIES.get(name)
    if fn is None:
        return None
    with open(os.path.join(TOKENS_DIR, fn)) as fh:
        return fh.read().strip()


class Repl:
    def __init__(self):
        self.identity = "agent-blue"
        self.token = load_token(self.identity)
        self.model = "small"
        self.plan = [t.strip() for t in os.environ.get("DEMO_TOKEN_PLAN", "").split(",") if t.strip()]
        self.ledger = {}  # (identity, model) -> tokens reported by admitted responses
        self.http = httpx.Client(base_url=GATEWAY, timeout=60)

    def chat(self, text):
        # The next programmed usage; the agent has no say in it.
        tokens = self.plan.pop(0) if self.plan else "30"
        headers = {"Content-Type": "application/json",
                   "X-Mock-Total-Tokens": "none" if tokens == "fail" else tokens}
        if tokens == "fail":
            headers["X-Mock-Status"] = "500"
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        body = {"model": self.model, "messages": [{"role": "user", "content": text}]}
        try:
            r = self.http.post("/v1/chat/completions", headers=headers, json=body)
        except Exception as e:
            print(f"  {R}error{NC} {e}", flush=True)
            return
        if r.status_code == 200:
            used = (r.json().get("usage") or {}).get("total_tokens")
            key = (self.identity, self.model)
            if not used:  # no usage, or zero: the limiter charges the fallback
                self.ledger[key] = self.ledger.get(key, 0) + MISSING_CHARGE
                said = "no usage" if used is None else "zero tokens"
                print(f"  {G}200{NC} model reported {said} — charged {MISSING_CHARGE} "
                      f"(missing_usage_charge)", flush=True)
            else:
                self.ledger[key] = self.ledger.get(key, 0) + used
                print(f"  {G}200{NC} model reported {used} tokens", flush=True)
            print(f"  {self.spent(key)}", flush=True)
        elif r.status_code == 429:
            lead = (r.headers.get("x-ratelimit-limit") or "").split(",")[0].strip()
            which = "your token budget" if lead == str(MAX_TOKENS) else f"the model's shared budget ({lead})"
            print(f"  {R}429{NC} {which} is spent — denied before the model ran", flush=True)
            print(f"  {self.spent((self.identity, self.model))}", flush=True)
            print(f"  {D}Retry-After: {r.headers.get('retry-after')}s   "
                  f"X-RateLimit-Limit: {r.headers.get('x-ratelimit-limit')}{NC}", flush=True)
            print(f"  {D}X-RateLimit-Remaining: {r.headers.get('x-ratelimit-remaining')}   "
                  f"X-RateLimit-Reset: {r.headers.get('x-ratelimit-reset')}{NC}", flush=True)
        elif r.status_code == 401:
            print(f"  {Y}401{NC} unauthorized — no verified agent identity", flush=True)
        elif r.status_code >= 500:
            print(f"  {R}{r.status_code}{NC} the model failed — nothing was charged", flush=True)
            print(f"  {self.spent((self.identity, self.model))}", flush=True)
        else:
            print(f"  {R}{r.status_code}{NC}", flush=True)

    def spent(self, key):
        """The user-facing counter, derived from the usage admitted responses reported."""
        used = self.ledger.get(key, 0)
        pct = round(100 * used / MAX_TOKENS)
        return f"{D}Spent so far: {NC}{Y}{used} tokens ({pct}% of budget){NC}"

    def set_identity(self, who):
        if who not in IDENTITIES:
            print(f"  {R}unknown identity{NC} '{who}' (agent-blue|agent-green|nosub|none)", flush=True)
            return
        self.identity = who
        self.token = load_token(who)
        print(f"  {D}now acting as {'no token' if who == 'none' else who}{NC}", flush=True)

    def set_model(self, name):
        self.model = name
        print(f"  {D}calling model: {name}{NC}", flush=True)

    def prompt(self):
        return f"{B}{self.identity}{NC} {D}[{self.model}]{NC} ❯ "


def main():
    repl = Repl()
    echo = not sys.stdin.isatty()  # when driven via a pipe (tests), echo input so it shows
    print(f"{B}agent{NC} calling a shared model through Praxis {D}(token budget per agent, per model; Spent so far is derived from reported usage){NC}")
    print(f"{D}commands: <text> | /model <n> | /as <who> | /help | /quit{NC}\n")
    while True:
        sys.stdout.write(repl.prompt())
        sys.stdout.flush()
        line = sys.stdin.readline()
        if not line:
            break
        line = line.rstrip("\n")
        if echo:
            print(line, flush=True)
        s = line.strip()
        if not s:
            continue
        if s in ("/quit", "/exit"):
            break
        elif s == "/help":
            print(f"  {D}<text> chat | /model <n> | /as <who> | /quit{NC}", flush=True)
        elif s.startswith("/as "):
            repl.set_identity(s[4:].strip())
        elif s.startswith("/model "):
            repl.set_model(s[7:].strip())
        elif s.startswith("/"):
            print(f"  {R}unknown command{NC} {s}", flush=True)
        else:
            repl.chat(s)
    print(f"\n{D}bye{NC}", flush=True)


if __name__ == "__main__":
    main()
