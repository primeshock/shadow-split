# Shadow Split - project rules (fork of Shadow Split) (read first, keep answers short)

Tunnel (Rust core in `core/`) + web panel. Panel, CLI and installer are ALL in `install.sh`
(~7000 lines): bash installer, embedded Python panel (between `SHADOW_PANEL_PY_EOF`
markers), embedded vanilla-JS frontend (`INDEX_HTML`). No frameworks, no new dependencies.

## Token economy (important)
- NEVER read install.sh whole. `grep -n` for the symbol, then Read with offset/limit.
- Edit with exact-match Edit; for big edits extract the block by python index, don't retype.
- Extract panel/JS for checks into the scratchpad instead of printing them.
- Don't re-read files you just edited; don't narrate; keep replies and summaries brief.
- Verify with scripts/tests; use screenshots sparingly (scale 0.6, only when UI changed).

## Checks (run after every change)
`bash -n install.sh`; extract embedded JS -> `node --check`; extract panel -> `python3 -I -m py_compile`;
`python3 -m unittest discover -s tests` (loads the panel in a sandbox, see tests/test_agent.py);
core: `cd core && cargo test` (includes the in-process simulation core/src/sim_test.rs).
Browser checks use a sandbox panel with SHADOW_*_DIR env overrides and stub systemctl/journalctl.

## Hard rules
- Panel UI: CSP = nonce'd inline script/style only, no inline `style=`, no CDNs, icons = inline SVG.
- Every UI string needs `en` and `fa` (Persian RTL must work). Mobile 375px must not scroll sideways.
- Never log or return secrets (pre_shared_key, sync/Telegram tokens, password hash, sessions).
- No new CLI commands (panel only). Keep existing features and endpoints working.
- Panel's 3 s refresh must not re-render over a focused input or a pressed button.
- The panel's systemd unit can write only /etc/shadow-split, the unit dir and /run/shadow-split (the
  monitor only /var/lib/shadow-split/monitor): put new panel state in /etc/shadow-split.
- Telegram: one poller per server (flock) and per bot token; the Bot API call must never be retried
  after the request left (duplicates); tokens/backups are never logged.
- UI changes: check headless screenshots (dark+light, en+fa, 1920/1280/375) with the browser-automation skill.

## Fork rules
- Shadow Split = Shadow Split + optional `uplink_mode = "split"` (spoofed UDP downlink, SOCKS5-proxied TCP uplink). See PROMPT_split_uplink.md.
- Direct mode (`uplink_mode = "direct"`, the default) must stay byte-identical to upstream: same packets, timing, defaults; upstream tests pass untouched.
- Do NOT change the ShadowPacket format/HMAC or `raw_socket.rs` forging code. Split mode only removes forging on the client; never add forgery anywhere.
- No new crates without asking. Raw-socket path can't be tested on the dev Mac: say what was not tested.
- Remote `upstream` = primeshock/shadow-split (never push to it). Names come from `scripts/apply_fork_names.py`
  (one constants block): after `git merge upstream/master` re-run it, then commit. Never hand-edit names.
- Tests first, one commit per phase, stop at the phase gates.
