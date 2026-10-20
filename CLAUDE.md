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

## Frontend build (real source files, build-time only)
- The panel UI is no longer developed as a blob inside install.sh. Real,
  editable source lives in `frontend/src/`:
  - `index.html` — the static shell (head meta, `<!--BUILD:CSS-->`/
    `<!--BUILD:JS-->` markers, `#bg` decorative blobs, empty `#app` mount).
  - `styles/panel.css` — the hand-written panel CSS (still one file as of the
    extraction; Phase B is expected to split it into focused files as pieces
    get rewritten — see the plan in the repo history/PR, don't re-split
    blindly).
  - `js/panel.js` — the panel's vanilla JS (the `h()` hyperscript helper,
    state, i18n, API wrapper, charts, every page's render function). Still one
    file; same note as above re: splitting into modules as Phase B touches
    each piece.
  - `tailwind.css` — the `@tailwind base/components/utilities;` entry file.
- `cd frontend && npm install && npm run build` runs `build.mjs`: compiles
  Tailwind (content now scans `frontend/src/**/*.{html,js}`, not install.sh),
  assembles `index.html` + `styles/panel.css` + the compiled Tailwind layer +
  `js/panel.js`, and does **one atomic full-block replace** of
  `INDEX_HTML = r'''...'''` in `../install.sh`. It asserts the assembled page
  never contains a literal `'''` (would break the Python raw string) and that
  `__NONCE__`/`__UIV__` both survive — don't remove those assertions.
  **Never hand-edit the `INDEX_HTML` block in install.sh directly** — edit the
  files under `frontend/src/` and rebuild; a hand-edit is silently overwritten
  on the next `npm run build`.
- `prefix: 'tw-'` on Tailwind utilities is intentional: it keeps generated
  classes from colliding with the hand-written panel CSS (e.g. `.grid` is a
  hand-written layout class, not Tailwind's). New markup should use `tw-*`
  utilities; don't rename existing hand-written classes to match.
- Colors in `tailwind.config.js` are mapped onto the panel's existing CSS
  variables (`--bg`, `--card`, `--tx`, `--mut`, `--acc`, ...) so `tw-bg-card`
  etc. stay in sync with the theme/palette switcher instead of Tailwind owning
  its own palette.
- `esbuild` is installed as a devDependency for when Phase B introduces real
  ES modules (`import`/`export`) under `js/`; until then `panel.js` is used
  as-is (no bundler invoked on it), so don't assume `import` statements work
  yet without updating `build.mjs` to bundle through esbuild first.
- `frontend/dev-panel.py` (or `npm run dev` in `frontend/`) runs the real panel
  locally with no root/systemd: same sandbox trick as
  `tests/test_sync_e2e.py` (extracts `shadow_panel.py` from install.sh, points
  `SHADOW_ETC_DIR`/`SHADOW_STATE_DIR`/`SHADOW_RUN_DIR` at a tmp dir, stubs
  `systemctl`/`journalctl`/`ss`/`ip`, seeds one fake "main" tunnel). Prints the
  URL and password. The Rust core never runs, so tunnels always show
  down/pending — fine for UI work, not a substitute for a real tunnel test.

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
