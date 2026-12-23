#!/usr/bin/env python3
"""Three-pane demo harness for the token rate-limit recording.

Layout (tmux): top-left SPOTLIGHT (policy snippet, driving line highlighted),
top-right GATEWAY ACTIVITY (prettified access_log), bottom AGENT REPL. It drives
the interactive agent through the acts, keeping the spotlight in step. The mock
model reports programmed token usage, so the run is deterministic.

The recording should stay near TARGET_SECONDS (240). That is a best-effort target, not
a hard limit: the harness prints the planned length before it starts and warns if it
would go over, and in --record mode it reports the measured length afterwards.

Modes:
  (default)    preview: play the acts and attach so you can watch live
  --selftest   headless: play the acts, dump each pane, exit (no attach)
  --record     record the attached session to record/demo.cast via asciinema

Run from the demo root or this directory. Prereqs: docker, cargo, tmux, python
httpx (record/.venv), asciinema for --record. The deterministic proof of the
policy outcomes remains ../run-demo.sh.
"""
import os
import shutil
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)  # demo root
os.chdir(ROOT)

SES = "policy-ratelimit-tokens-demo"
PORT = 8096
GATEWAY_LOG = "record/gateway-record.log"
ACCESS = "record/access.ndjson"  # access_log file sink; the activity pane tails this
PY = "record/.venv/bin/python" if os.path.exists("record/.venv/bin/python") else "python3"
ASCIINEMA = "record/.venv/bin/asciinema" if os.path.exists("record/.venv/bin/asciinema") else "asciinema"
SELF = "record/record_demo.py"

# Pacing (seconds). The planned length is computed from these.
TARGET_SECONDS = 240
READ = 10.0     # let the viewer read each spotlight before the agent acts
SETTLE = 0.4    # before and after each REPL command
REPLY = 1.2     # allowance for a command's reply to render
PAUSE = 5.0     # hold after each act
INTRO, OUTRO = 3.0, 4.0

# ANSI (boxed spotlight + our highlight)
RESET = "\033[0m"; GRAY = "\033[90m"; CYAN = "\033[1;96m"
YELLOW = "\033[1;93m"; GREEN = "\033[1;92m"; BOLD = "\033[1m"


def _c(text, color):
    return f"{color}{text}{RESET}"


# --- the acts (one per walkthrough step, added milestone by milestone) -------
# `usage` lists what the mock model reports for each chat call of the act, in order,
# so every call is accounted for (including calls that will be denied).
LIMITER = """  - name: token-limit
    kind: ratelimit/limitador
    hooks: [ratelimit.llm_input, ratelimit.llm_output]
    config:
      unit: tokens
      missing_usage_charge: 40
      limits:
        - max: 90
          seconds: 600
          variables: [subject_id, model]"""

ACTS = [
    dict(title="1 · Accounting",
         caption="agent-blue calls a shared model. the budget is counted in tokens: each\n"
                 "admitted call spends what the model reports (20, 30, then 40 in this run),\n"
                 "not one per call. the counter is derived from the reported usage.",
         snippet=LIMITER, highlight=["unit: tokens", "max: 90", "ratelimit.llm_output"],
         # What the mock model reports for each call (the request carries it as a
         # demo-only header); the agent never chooses it.
         usage=["20", "30", "40"],
         inputs=["ticket: can't log in", "ticket: wrong invoice tax", "ticket: dark mode please"]),
    dict(title="2 · Admission gate",
         caption="the budget is spent (90 of 90). the next call is denied at admission, with\n"
                 "a plain 429 and the rate-limit headers. the model never runs for it.",
         snippet=LIMITER, highlight=["ratelimit.llm_input", "max: 90"],
         usage=["10"],
         inputs=["ticket: app crash on upload"]),
    dict(title="3 · Per-agent, per-model budgets",
         caption="the counter is keyed on the verified agent and the model. agent-blue is\n"
                 "throttled on small, yet agent-green still has its own budget there, and\n"
                 "agent-blue still has a separate budget on the large model.",
         snippet="""      bindings:
        subject_id: subject.id
        model: llm.model.id
      limits:
        - max: 90
          seconds: 600
          variables: [subject_id, model]""",
         highlight=["subject_id: subject.id", "model: llm.model.id", "variables: [subject_id, model]"],
         usage=["20", "30", "30", "30"],
         inputs=["/as agent-green", "ticket: export as CSV", "ticket: reset 2FA",
                 "/as agent-blue", "/model large", "ticket: upload fails", "ticket: summarize thread"]),
    dict(title="4 · Shared model limit",
         caption="the same limiter also carries a limit on the model alone, shared by every\n"
                 "agent. agent-blue and agent-green together fill it, so agent-green is denied\n"
                 "even though its own budget has room. another model is unaffected.",
         snippet="""      limits:
        - max: 90
          variables: [subject_id, model]
        # shared by all agents, small only
        - max: 150
          seconds: 600
          conditions: ["model == 'small'"]""",
         highlight=["max: 150", "# shared by all agents", "conditions:"],
         usage=["10", "10", "30"],
         inputs=["/as agent-green", "/model small", "ticket: billing question",
                 "ticket: refund request", "/model large", "ticket: archive request"]),
    dict(title="5 · Missing usage",
         caption="a completion that reports no usage, or zero, is still charged: the policy's\n"
                 "missing_usage_charge (40). omitting the report cannot make a call free. here\n"
                 "40 + 40 + 10 spends the whole 90 budget, so the next call is denied.",
         snippet="""      unit: tokens
      # charged when the model reports no usage (or zero)
      missing_usage_charge: 40
      limits:
        - max: 90""",
         highlight=["missing_usage_charge: 40", "# charged when"],
         usage=["none", "0", "10", "10"],
         inputs=["/as agent-green", "/model medium", "ticket: translate this", "ticket: tag this",
                 "ticket: classify this", "ticket: one more"]),
    dict(title="6 · Uncharged outcomes",
         caption="the budget is charged only for what the model reports. an upstream failure\n"
                 "and a request denied before the model runs spend nothing: three 30-token calls\n"
                 "still fit, and the fourth is denied at exactly 90.",
         snippet="""    hooks: [ratelimit.llm_input, ratelimit.llm_output]
    # llm_input: check the budget before the model runs
    # llm_output: charge what the model reported
    # no report (failed call, denied call) -> no charge""",
         highlight=["# llm_input:", "# llm_output:", "# no report"],
         usage=["fail", "50", "30", "30", "30", "10"],
         inputs=["/as agent-blue", "/model medium", "ticket: crash dump",
                 "/as none", "ticket: anonymous question", "/as agent-blue",
                 "ticket: first", "ticket: second", "ticket: third", "ticket: fourth"]),
    dict(title="7 · Best-effort budget",
         caption="the limiter checks what is already spent, before the model answers, so the\n"
                 "budget is best-effort, not a hard ceiling. here a call admitted at 80 of 90\n"
                 "finishes at 160, and only then is the next call denied.",
         snippet="""    hooks: [ratelimit.llm_input, ratelimit.llm_output]
    # llm_input:  admit while spent < max
    # llm_output: charge what the model reported, even past max
    config:
      limits:
        - max: 90""",
         highlight=["# llm_input:", "# llm_output:"],
         usage=["80", "80", "10"],
         inputs=["/as agent-green", "/model xlarge", "ticket: summarize the report",
                 "ticket: summarize the appendix", "ticket: one more"]),
    dict(title="8 · Trust basis",
         caption="the limit depends on a verified identity. a call with no token, or a token\n"
                 "with no subject, is stopped at the identity gate: a 401, never counted\n"
                 "against any budget and never sent to the model.",
         snippet="""plugins:
  - name: jwt-agent
    kind: identity/jwt
    on_error: fail
  - name: token-limit
    kind: ratelimit/limitador
    capabilities: [read_subject]""",
         highlight=["on_error: fail", "capabilities: [read_subject]"],
         usage=["50", "50"],
         inputs=["/as none", "/model small", "ticket: hello", "/as nosub", "ticket: hello again"]),
]


def render_spotlight(act):
    """Print a titled, colorized, boxed policy snippet + caption (run in the top pane)."""
    cols = shutil.get_terminal_size((80, 24)).columns
    width = max(46, min(cols - 6, 92))
    bar = "─" * width
    print()
    print("  " + _c("┌" + bar + "┐", GRAY))
    print("  " + _c("│", GRAY) + " " + _c("POLICY  ", CYAN) + _c(f"Act {act['title']}", YELLOW))
    print("  " + _c("├" + bar + "┤", GRAY))
    for line in act["snippet"].splitlines():
        if any(h in line for h in act["highlight"]):
            body = _c(line + "  ◀", YELLOW + BOLD)
        else:
            body = _c(line, GREEN)
        print("  " + _c("│", GRAY) + "  " + body)
    print("  " + _c("└" + bar + "┘", GRAY))
    for para in act["caption"].split("\n"):
        words, ln = para.split(), ""
        for w in words:
            if len(ln) + len(w) + 1 > width - 2:
                print("  " + _c("» " + ln, GRAY)); ln = w
            else:
                ln = f"{ln} {w}".strip()
        if ln:
            print("  " + _c("» " + ln, GRAY))
    sys.stdout.flush()


def planned_seconds():
    """Length the acts take at recording pace (excludes stack start-up)."""
    total = INTRO + OUTRO
    for act in ACTS:
        # ~1.5s per act of spotlight redraw and prompt waits the constants do not cover.
        total += READ + PAUSE + 1.5 + len(act["inputs"]) * (2 * SETTLE + REPLY)
    return total


# --- tmux helpers ------------------------------------------------------------
def tmux(*args, check=True):
    return subprocess.run(["tmux", *args], check=check, capture_output=True, text=True)


def capture(pane):
    return tmux("capture-pane", "-p", "-t", pane, check=False).stdout


def send(pane, text):
    tmux("send-keys", "-t", pane, "-l", text)
    tmux("send-keys", "-t", pane, "Enter")


def wait_prompt(pane, identity, timeout=20):
    stable = 0
    for _ in range(int(timeout / 0.25)):
        lines = [ln for ln in capture(pane).splitlines() if ln.strip()]
        last = lines[-1].rstrip() if lines else ""
        if last.endswith("❯") and last.startswith(identity):
            stable += 1
            if stable >= 2:
                return True
        else:
            stable = 0
        time.sleep(0.25)
    return False


# --- stack ------------------------------------------------------------------
_gw = None


def setup_stack():
    global _gw
    # Clear any stale gateway so our access_log-enabled one actually binds.
    subprocess.run(["bash", "-c", f"fuser -k {PORT}/tcp 2>/dev/null; sleep 1"], check=False)
    subprocess.run(["./jwt/generate.sh"], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["docker", "compose", "up", "-d", "--wait"], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    binp = subprocess.run(["./build-praxis.sh"], check=True, capture_output=True, text=True).stdout.strip()
    open(ACCESS, "w").close()  # fresh access-log sink for this run
    env = {**os.environ, "RUST_LOG": os.environ.get("RUST_LOG", "info")}
    _gw = subprocess.Popen([binp, "-c", "record/praxis-record.yaml"],
                           stdout=open(GATEWAY_LOG, "w"), stderr=subprocess.STDOUT, env=env)
    for _ in range(30):
        if subprocess.run(["bash", "-c", f"exec 3<>/dev/tcp/127.0.0.1/{PORT}"],
                          check=False, capture_output=True).returncode == 0:
            return
        time.sleep(1)
    raise SystemExit("gateway did not start (see %s)" % GATEWAY_LOG)


def teardown():
    tmux("kill-session", "-t", SES, check=False)
    if _gw:
        _gw.terminate()
    subprocess.run(["docker", "compose", "down"], check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# --- panes ------------------------------------------------------------------
def build_panes():
    tmux("kill-session", "-t", SES, check=False)
    # The spotlight pane is a bare shell with no prompt, so only the boxed snippet shows.
    spot = tmux("new-session", "-d", "-s", SES, "-x", "188", "-y", "50",
                "-P", "-F", "#{pane_id}",
                "PS1='' PROMPT_COMMAND='' bash --norc --noprofile").stdout.strip()
    tmux("set-option", "-t", SES, "status", "off")
    plan = ",".join(u for act in ACTS for u in act["usage"])
    repl_cmd = (f"GATEWAY_URL=http://127.0.0.1:{PORT} TOKENS_DIR=jwt/tokens "
                f"DEMO_TOKEN_PLAN={plan} {PY} record/agent-repl.py")
    repl = tmux("split-window", "-v", "-t", spot, "-l", "58%",
                "-P", "-F", "#{pane_id}", repl_cmd).stdout.strip()
    act = tmux("split-window", "-h", "-t", spot, "-P", "-F", "#{pane_id}",
               f"{PY} -u record/_activity.py {ACCESS}").stdout.strip()
    return spot, act, repl


def drive(spot, repl, pace=1.0, end_session=False):
    identity = "agent-blue"
    wait_prompt(repl, identity, timeout=25)
    time.sleep(INTRO * pace)
    for i, act in enumerate(ACTS):
        send(spot, "clear; %s %s spotlight %d" % (PY, SELF, i))
        time.sleep(READ * pace)
        for line in act["inputs"]:
            send(repl, line)
            if line.startswith("/as "):
                identity = line.split(None, 1)[1].strip()
            time.sleep(SETTLE * pace)
            wait_prompt(repl, identity)
            time.sleep((SETTLE + REPLY) * pace)
        time.sleep(PAUSE * pace)
    time.sleep(OUTRO * pace)
    if end_session:
        tmux("kill-session", "-t", SES, check=False)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--preview"
    plan = planned_seconds()
    print(f"planned recording length: {plan:.0f}s (target {TARGET_SECONDS}s)")
    if plan > TARGET_SECONDS:
        print(f"warning: planned length is over the {TARGET_SECONDS}s target (best-effort)")
    setup_stack()
    started = None
    try:
        spot, act, repl = build_panes()
        if mode == "--selftest":
            drive(spot, repl, pace=0.08)
            for name, p in [("SPOTLIGHT", spot), ("ACTIVITY", act), ("REPL", repl)]:
                print(f"\n===== {name} =====")
                print(capture(p))
        elif mode == "--record":
            t = threading.Thread(target=drive, args=(spot, repl),
                                 kwargs={"end_session": True}, daemon=True)
            t.start()
            started = time.time()
            subprocess.run([ASCIINEMA, "rec", "-q", "--overwrite",
                            "--title", "Rate-limit an agent's token consumption",
                            "-c", f"tmux attach -t {SES}", "record/demo.cast"], check=False)
            t.join(timeout=10)
        else:  # preview
            t = threading.Thread(target=drive, args=(spot, repl), daemon=True)
            t.start()
            subprocess.run(["tmux", "attach", "-t", SES], check=False)
            t.join(timeout=5)
    finally:
        teardown()
    if started is not None:
        took = time.time() - started
        print(f"recorded {took:.0f}s (target {TARGET_SECONDS}s)")
        if took > TARGET_SECONDS:
            print(f"warning: the recording is over the {TARGET_SECONDS}s target (best-effort)")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "spotlight":
        render_spotlight(ACTS[int(sys.argv[2])])
        sys.exit(0)
    main()
