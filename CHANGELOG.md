## [0.10.0] - 2026-12-20

- Fieldnotes theme and Field Station, Markdown extensions, optional Blood tools, Oliver 1.3.1

## [0.9.0] - 2026-10-11

- 0.9.0: Windows/MSYS toolchain port, published Help site (generated references, quality gates, Cloudflare Pages), DIP reporting upgrades, audit hardening sweep across rc-* scripts

## [0.8.1] - 2026-09-24

- Small release: rotatui spin wrapper gated on fixed gum, Linux review nits, charm stack + pride/flash themes

## [0.8.0] - 2026-08-28

- Release 0.8.0: Phase 6 completion (Oliver pin 06dd640, adapter direct), theme registry + config nav, DaisyUI trio + palette switching, UX sweep 2, identity primitives, docs trio

## [0.7.0] - 2026-08-15

- Release 0.7.0: Oliver pinned to 6edb520c with download-first install from upstream builds release

## [0.6.0] - 2026-08-13

- 0.6.0 engineering pass — shell safety, hardening, hygiene

## [0.5.3] - 2026-08-13

- Replaced the Apex renderer with [Oliver](https://github.com/drawmeanelephant/oliver): the adapter (`rc-apex-adapter.sh` → `rc-oliver-adapter.sh`) now drives `oliver render --from markdown` (stdin → stdout body HTML, stderr = warnings) and strips a leading YAML frontmatter block before the Markdown reaches Oliver, a pure CommonMark renderer; the environment override is `RK_OLIVER_BIN` (was `RK_APEX_BIN`), and the authoritative contract moved from `apex-contract.md` to `oliver-contract.md`.
- Flipped GFM pipe-table support: alignment colons and escaped pipes are now asserted by the hermetic `oliver-contract` fixtures (`contract-table.md`); task lists and footnotes are not CommonMark and still render literally — keep content CommonMark-safe.
- Made preflight gate on a live Oliver smoke render instead of a version range (Oliver's CLI is provisional and has no stable release yet); `render` routes its failure path through the same check so diagnostics cannot drift, and `scripts/setup-jules.sh` builds Oliver from source with Zig 0.16.
- Hardened CI: added macOS to the test matrix, made skipped real-Oliver passes fail loudly under `RK_STRICT`, and added a test job aggregator to satisfy the required status check.
- Refreshed docs and DIP artifacts for the renderer swap: `oliver-contract.md`, `workflow.md`, onboarding, README, GEMINI, and the checked-in DIP matrix.

## [0.5.2] - 2026-08-12

- Added the `preflight` dispatcher command: one Apex availability check (discovery, executability, 1.1.x version range, runnable smoke) with a single actionable setup message; `render` routes its failure path through the same check so diagnostics cannot drift.
- Added the checked-in hermetic smoke fixture (`bones/scripts/tests/fixtures/apex-smoke/`) with a golden body comparison and nested-output-path coverage, verified on `crypt`, `busy`, and `sterile` layout passes.
- Made releases deterministic: framework-distribution model, explicit root-entry allowlist with fail-fast, required framework spine, generated `release-manifest.txt` inside the archive, and forbidden-artifact guards including credentials (`*.pem`, `*.key`, `*.p12`, `.env`, `.npmrc`, `id_rsa`).
- Repaired the DIP workflow: refreshed the checked-in matrix (42 rows, path-independent), re-stitched stub mirrors from fresh autopsy reports, and added a harness DIP regression (clean dry-run, non-mutating, no absolute paths).
- Fixed a macOS portability bug in `rc-apex-adapter.sh`: BSD `readlink -f` resolved existing directories to `/private/var` but not yet-written targets, causing false output-boundary violations; switched to the shared `rk_canonical_path` helper.
- Rewrote the README (quickstart, layout styles, full command reference, troubleshooting matrix) and added the `workflow` guide (`home/content/docs/workflow.md`) covering the preflight → init → author → render → verify → archive → release cycle.
- Completes the Post-PR177 stabilization roadmap phases 0-4 and 7; phase 5 remains open only for the Ubuntu archive-verification checkbox.

## [0.5.0] - 2026-07-23

- Established native Apex (`apex`) HTML renderer as default engine and removed Pandoc runtime requirement.
- Formalized `source_markdown` export contract in `rc-pack.sh` for decentralized payload packaging.
- Added dispatcher link audit tool (`rc-links.sh` / `./rotkeeper.sh links`) for link checking and local asset verification with angle-bracket compatibility.
- Added persistent Spooky theme (`theme-spooky-dark.html`, `theme-spooky-light.html`), offline spooky opt-in theme, and brutalist log styling base.
- Added coastal radio dogfood corpus and hardened authoring traversal and status reporting.
- Made release distribution archive publication atomic (`rotkeeper-v0.5.0.zip`).
- Refreshed DIP documentation matrix and removed obsolete tombs and retired ritual references.

## [0.4.1] - 2026-07-22

- Hardened strict-mode and quoting behavior across `rc-assets.sh`,
  `rc-book.sh`, `rc-dip.sh`, and `rc-glue.sh`.
- Centralized the canonical `rk_init_script`/`rk_load_env` loading sequence and
  strengthened `validate_layout_alignment` preflight validation.
- Stabilized DIP ownership, evidence-gated obsolete handling, matrix status,
  and idempotent pillar stitching.
- Made the macOS integration-test and release-cleanup paths tolerate BSD
  `realpath` while preserving GNU `realpath -m` behavior.
- Added a dispatcher-backed, version-aware microbump flow and parameterized the
  release test against the dispatcher version.
- Corrected the release reference to document the single canonical archive.

## [0.4.0.4] - 2026-07-01
- Optimize rc-scan.sh to run faster on large filesystems.
- Enhance rc-ingest.sh to support multiple ingest sources.
- Update rc-pack.sh to include all config variations.
- Improve rc-render.sh error handling during template fallback.
- Fix rc-dip.sh to properly stitch empty sidecars.
- Optimize rc-env.sh variable resolution order.

## [0.4.0.5] - 2026-07-01
- Added parallel processing to rc-render.sh.
- Enhance rc-pack.sh compression algorithm for smaller tarballs.
- Improve rc-scan.sh orphaned file reporting format.
- Refactor rc-ingest.sh validation steps.
- Streamline rc-dip.sh parsing logic.
- Remove redundant subshells from rc-env.sh.

## [v0.2.6-pre] - 2025-06-05

### Added
- `rc-reseed.sh` now supports resurrection from scriptbook, docbook, and configbook
- `rc-book.sh` now supports `--all` mode and YAML collapse output

### Changed
- Unified all binder generation into `rc-book.sh` (removes `rc-docbook.sh`, `rc-webbook.sh`)
- `rc-reseed.sh` takes `--all` and restores from markdown binders, not archives
- Improved docbook formatting for clean frontmatter and accurate paths
- Asset scanner now archives old manifest and verifies selective assets

### Removed
- `rc-expand.sh` deprecated and deleted
- Legacy `rotkeeper-scriptbook.md` replaced with full-path `scriptbook-full.md`
- Removed `webbook` generation; HTML render handles public views

### Fixed
- Rendering fallback when no default template is configured
- Bats test suite skips validated edge cases (nested `run`, `trap_err` exits)

## v0.2.6-dev

- WIP: begin rc-help.sh smart indexing
- Added `rc-utils.bats`: Bats test suite for utility helpers (`log`, `run`, `trap_err`, `require_bins`)
- Updated `rc-utils.sh` to:
  - Respect DRY_RUN with proper logging
  - Safely export logs to both stdout and $LOG_FILE
  - Make `trap_err` shell-safe for test invocation
- Modified `README.md` to reflect testing support and current dev version
- Added new audit tasks and 4.5-import stubs to `todo.md`

## [0.3.0.2] - 2026-06-14
- test

## [0.3.0.3] - 2026-06-14
- Implemented automated sticky bump ritual to keep roadmaps from rotting

## [0.3.0.4] - 2026-06-15
- Integrate decentralized ingestion pipeline, CLI UX improvements, and Opus doc synchronization.

## [0.3.0.5] - 2026-06-15
- Presentation layer refactor: token-based CSS and Golden Path template

## [0.3.0.6] - 2026-06-15
- UX: added init warning to render and YAML syntax example to templates CLI

## [0.3.0.7] - 2026-06-15
- feat: added autoindex glue ritual to connect unindexed tombs

## [0.3.0.8] - 2026-06-15
- docs: documented architecture pillars and new rc rituals

## [0.3.0.9] - 2026-06-15
- fix: updated rc-glue.sh to support non-destructive overwriting using rotkeeper_glued frontmatter

## [0.3.0.10] - 2026-06-15
- fix: exclude bones/archive from release zip files to reduce bloat

## [0.3.0.11] - 2026-06-15
- fix: resolve reseed regex parsing bug and index post-increment strict mode crash

## [0.3.0.12] - 2026-06-15
- fix: cleaned up vendor bloat and excluded local inbox, messages, and reports from distribution payload

## [0.3.0.13] - 2026-06-15
- Add nice clean light and dark themes, set light as default

## [0.3.0.14] - 2026-06-15
- Strip frontmatter overrides and fix rc-render.sh to use rotkeeper.yaml

## [0.3.0.15] - 2026-06-15
- Cleaned up deprecated AI script bloat and fixed Pandoc markdown link rendering

## [0.3.0.16] - 2026-06-15
- Purged ghost scripts and perfectly synchronized documentation with active rituals

## [0.3.0.17] - 2026-06-15
- fix: correct home/content path resolution in rc-init.sh

## [0.3.0.18] - 2026-06-15
- Audit Refactoring Phase 1: standardized scaffolding, tightened day-1 UX, and simplified path logic

## [0.3.0.19] - 2026-06-15
- Refactor remaining scripts to use rk_init_script

## [0.3.0.20] - 2026-06-15
- Add test harness, agent-handoff, snapshot commands

## [0.3.1] - 2026-06-16
- Minor release: Framework stabilization and documentation scrub

## [0.3.1.1] - 2026-06-18
- Merge PRs #2 and #3: ASCII art headers and CI test suite updates

## [0.3.1.2] - 2026-06-19
- Restructure todo.md for Jules queue and move test.sh to bones/scripts/
- Purge obsolete references to `rc-unpack.sh` stub

## [0.3.1.3] - 2026-06-19
- Add --version flag to all rc-*.sh scripts

## [0.3.1.4] - 2026-06-22
- Fix template parsing bug in rc-render.sh using yq

## [0.4.0] - 2026-06-26
- Minor release: Integrates Inbox Autopilot, Frankenstein document engine, path-mirrored Necronotes architecture, and comprehensive sidecar documentation

## [0.4.0.1] - 2026-06-29
- Enforce 3-tier verbosity, prune redundant render backups, and optimize JSON AST packaging

## [0.4.0.2] - 2026-06-30
- Optimize rc-env.sh subshell parsing and harden sidecar path traversal boundaries

## [0.4.0.3] - 2026-06-30
- Ensure rc-render.sh outputs proper HTML with valid tags.
- Update rc-pack.sh to handle content flag natively.
- Optimize rc-scan.sh to quickly analyze missing references.
- Enhance rc-ingest.sh to validate payload checksums safely.
- Refactor rc-dip.sh to extract ritual history reliably.
- Optimize rc-env.sh to prevent unnecessary fork subshells.
- Release entry recorded for the 0.4.0.3 work above.

## [0.5.1] - 2026-07-26
- Release Rotkeeper v0.5.1
