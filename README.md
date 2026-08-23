# claude-tether

Run Claude Code autonomously and keep it on a leash you hold from Telegram.

`claude-tether` is a thin supervisor that launches headless Claude Code sessions,
gates every tool call through a fail-closed safety validator, and gives you a
Telegram control plane to start, watch, pause, and stop the work — and to answer
the questions the agent raises when it hits a decision only you should make.

It exists for one job: let an agent work while you are away, without letting it
do anything you would not have let it do while watching.

## Why

Headless agents are useful precisely when nobody is watching — overnight, across
a long refactor, on a queue of chores. That is also when a mistake compounds
unseen. `claude-tether` is built around that asymmetry:

- **A fail-closed validator** sits in front of every tool call (a Claude Code
  `PreToolUse` hook). Unparseable event, missing field, command it cannot prove
  safe → the call is blocked, not allowed. Permissive-by-default is the one thing
  an unattended agent must never be.
- **A hard floor that nothing unlocks.** Force-pushes, history rewrites,
  destroying a working tree outside the agent's own, touching paths outside the
  allowed roots, reading secrets — denied unconditionally, regardless of any
  authorization. The floor is the part you do not have to think about.
- **Owner-authorized actions above the floor.** Anything the floor does not
  forbid can be unlocked by *you*, explicitly, for a specific scoped action — and
  only you, never the agent authorizing itself.
- **A durable control plane.** Requests, answers, and journal entries are files
  written atomically and appended under a lock, so a crash mid-session leaves a
  readable trail instead of a corrupt one.

## Architecture

Four moving parts, each replaceable:

```
  Telegram  ──►  bridge  ──►  RUN_REQUEST (atomic file)  ──►  supervisor
  (you)          (Go daemon)                                   (bash)
                    ▲                                             │
                    │  status / questions / summaries             │ launches
                    └─────────────────────────────────────────────┤
                                                                   ▼
                                              headless Claude Code session
                                                   │  every tool call
                                                   ▼
                                              validator  (PreToolUse hook)
                                                   fail-closed deny-list
```

- **bridge/** — a small Go daemon that long-polls the Telegram Bot API, accepts
  commands from exactly one whitelisted user, and answers everyone else with
  silence. It launches no processes itself; it writes a request file and lets the
  supervisor pick it up. Incoming text is treated as data, never interpolated
  into a shell.
- **supervisor/** — a bash script that owns a session: pre-flight checks, then
  one or more Claude Code work units, then a summary. It installs the validator
  as the session's `PreToolUse` hook and kills only its own process group.
- **validator/** — the `PreToolUse` hook. A static deny-list, honest about its
  own limits: it stops careless and mistaken actions, not a determined bypass.
  Its strongest guarantee is the working-directory check — the agent cannot act
  outside the roots you allow.
- **examples/** — a runnable minimal configuration.

## The safety model, precisely

Two layers, checked in this order:

1. **Floor (unconditional).** Never allowed, no matter what:
   - `git push --force*`, `rebase`/`filter-branch` on published history
   - `reset --hard` / `checkout --force` / `clean -f` outside the agent's own worktree
   - merges into your main branch
   - any write outside the configured allowed roots
   - reading the secrets directory
   - `sudo` / system package installation

2. **Authorized (above the floor).** An action the floor does not forbid, but
   that you have not left open by default, runs only when *you* grant it — a
   scoped authorization the supervisor materializes from your explicit approval.
   The agent cannot write an authorization for itself; the validator refuses any
   write to the authorization store from a work unit.

If the validator cannot decide, it denies. A false refusal is a nuisance you fix;
a false allow, unattended, is the thing this project exists to prevent.

## Quickstart

Requires: a Claude Code install, a Telegram bot token, `jq`, and Go 1.21+.

```sh
cp examples/tether.conf.example tether.conf
# edit tether.conf: bot token path, your Telegram user id, allowed roots, worktree

# 1. build the bridge
( cd bridge && go build -o ../tether-bridge . )

# 2. start the bridge (long-polls Telegram)
./tether-bridge &

# 3. from Telegram, as the whitelisted user:
#    /run     — start a session
#    /status  — where the current session is
#    /stop    — stop now (also a local flag file always works)
```

The supervisor can also be driven directly, without Telegram:

```sh
./supervisor/session.sh --run
```

## Status

Early. The validator and the safety model are the mature core. The bridge and
supervisor here are a minimal, working reference implementation — enough to run a
real session end to end — and are being filled out from a larger private harness.
Interfaces may still move.

## License

MIT. See [LICENSE](LICENSE).
