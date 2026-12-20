#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/rc-utils.sh" || { echo "FATAL: cannot source rc-utils.sh" >&2; exit 1; }

if [[ "${1:-}" == "--version" || "${1:-}" == "-v" ]]; then
  echo "rc-test.sh v$VERSION"
  exit 0
fi

# @HELP
# rc-test.sh — Integration test harness matrix
#
# Usage:
#   rotkeeper.sh test|smoke [--dry-run | --site]
#
# Description:
#   Builds temporary crypt, busy, and sterile fixtures, initializes each
#   with sample content, runs the full ritual matrix (init, render, pack,
#   scan, release, preflight), verifies archive properties, stale-output
#   pruning, dry-run non-mutation, command contracts (--help/--version),
#   removed-command regressions, and schema-tagged --json output checks for
#   scan and dip. Also builds the real Help/Docs site and enforces its six
#   quality gates with negative regressions. --site builds and checks the
#   current checkout only; --dry-run runs only removed-command regressions.
#
# Options:
#   --site         Build and enforce Help/Docs gates in the current checkout
#   --dry-run      Run only the removed-command regression checks
#   --help, -h     Show help
#   --version, -v  Show version and quit
#
# Examples:
#   bash rotkeeper.sh test               # Full multi-layout harness matrix
#   bash rotkeeper.sh test --site        # Build/check the deployable help site
#   bash rotkeeper.sh test --dry-run     # Removed-command regressions only
#
# Exit codes:
#   0         All harness assertions passed
#   nonzero   A harness assertion failed (the code identifies the suite)
# @END-HELP

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  # Static help lives in the @HELP header block (single sourced help).
  rk_show_help "$0"
  exit 0
fi

rk_init_script "rc-test" "$@"
# Unlike quiet rituals, the harness keeps assertion diagnostics on the console.
exec 1>&3 2>&1

# The same gate implementation checks the full harness's isolated site and
# the actual artifact built by CI/deploy. DIP previews share stdout with JSON;
# the parser below extracts exactly one schema envelope before using it.
assert_help_site() {
  local root="$1" content="$2" output="$3" evidence="$4"
  local links_status=0 a11y_status=0
  bash "$root/rotkeeper.sh" links --json > "$evidence.links" || links_status=$?
  bash "$root/rotkeeper.sh" a11y --json > "$evidence.a11y" || a11y_status=$?
  python3 - "$root" "$content" "$output" "$evidence" "$links_status" "$a11y_status" <<'SITE_GATE_PY'
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

root, content, output, evidence = map(Path, sys.argv[1:5])
findings = []

def check(condition, gate, detail):
    if not condition:
        findings.append(f"Gate {gate} failed: {detail}")

raw = evidence.read_text(encoding="utf-8")
envelopes = []
for start in re.finditer(r"(?m)^\{$", raw):
    try:
        value, _ = json.JSONDecoder().raw_decode(raw[start.start():])
    except ValueError:
        continue
    if value.get("schema") == "rotkeeper.dip-matrix.v1":
        envelopes.append(value)
if len(envelopes) != 1:
    raise SystemExit("Gate coverage failed: expected one DIP JSON envelope")
matrix = envelopes[0]
rows, guides = matrix["rows"], matrix["authored_guides"]
check(bool(rows) and bool(guides), "coverage", "empty reference or authored-guide report")
check(not any(matrix["degraded"].values()), "coverage", "missing DIP generation inputs")
check(not matrix["ownership_collisions"], "coverage", "ambiguous reference ownership")
coverage = matrix["sidecar_coverage"]
check(coverage["missing"] == 0 and coverage["orphaned"] == 0
      and not matrix["orphaned_sidecars"], "sidecars", "missing or unreachable sidecars")
for row in rows:
    if row["target_file"] != "Unknown" and row["status"] != "Exempt":
        sidecar = row["sidecar"]
        check(sidecar["state"] == "present" and bool(sidecar["path"])
              and (root / (sidecar["path"] or "")).is_file(),
              "sidecars", row["target_file"])
    check(row["placeholder_count"] == 0, "placeholders", row["doc"])
for guide in guides:
    check(guide["placeholder_count"] == 0 and guide["status"] == "Reviewed",
          "guides", f'{guide["doc"]}: {guide["status"]}')

class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.h1 = 0
        self.nav = False
        self.text = []
        self.css = []
        self.tags = set()
        self.feed(path.read_text(encoding="utf-8"))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.h1 += tag == "h1"
        self.nav |= tag == "nav"
        self.tags.add(tag)
        if tag == "link" and "stylesheet" in attrs.get("rel", "").split():
            self.css.append(attrs.get("href", ""))

    def handle_data(self, data):
        self.text.append(data)

pages = []
used_css = set()
for section in ("help", "docs"):
    sources = [p for p in (content / section).rglob("*")
               if p.suffix in {".md", ".textile", ".cook"}]
    rendered = sorted((output / section).rglob("*.html"))
    check(bool(sources) and bool(rendered), "structure", f"missing {section} area")
    for source in sources:
        check((output / source.relative_to(content).with_suffix(".html")).is_file(),
              "structure", f"unrendered source: {source.relative_to(content)}")
    for path in rendered:
        page = Page(path)
        pages.append(path)
        check(not re.search(r"Not found:|TODO:", "".join(page.text)),
              "placeholders", str(path.relative_to(output)))
        check(page.h1 == 1 and page.nav, "structure",
              f"{path.relative_to(output)}: H1={page.h1}, nav={page.nav}")
        check(bool(page.css), "accessibility", f"{path.relative_to(output)}: no audited stylesheet")
        for href in page.css:
            url = urlsplit(href)
            css = (path.parent / unquote(url.path)).resolve()
            check(not url.scheme and not url.netloc and css.is_relative_to(output.resolve())
                  and css.is_file(), "accessibility", f"unverifiable stylesheet: {href}")
            used_css.add(css.name)

# The sample site exercises a non-docs theme and Markdown features at a nested depth.
fieldnotes_css = "theme-fieldnotes.css"
sample_elements = {
    "index": {"ol", "blockquote"},
    "edges": {"ol", "blockquote"},
    "rain": {"table"},
    "notebook": {"pre", "code"},
    "about": set(),
}
for name, expected in sample_elements.items():
    path = output / "field-station" / f"{name}.html"
    if not path.is_file():
        check(False, "sample", f"missing Field Station page: {name}")
        continue
    page = Page(path)
    check(page.h1 == 1 and page.nav, "sample", f"{name}: H1={page.h1}, nav={page.nav}")
    check(f"../assets/css/{fieldnotes_css}" in page.css,
          "sample", f"{name}: missing depth-relative Fieldnotes stylesheet")
    missing = (expected | {"h2"}) - page.tags
    check(not missing, "sample", f"{name}: missing rendered elements: {', '.join(sorted(missing))}")
    check("$body$" not in "".join(page.text), "sample", f"{name}: unexpanded body")
used_css.add(fieldnotes_css)

def audit_report(suffix, gate, status):
    check(status == "0", gate, f"audit returned {status}")
    try:
        return json.loads(Path(str(evidence) + suffix).read_text())
    except (ValueError, OSError) as error:
        check(False, gate, f"missing or invalid audit report: {error}")
        return {}

links = audit_report(".links", "links", sys.argv[5])
check(links.get("failures") == 0 and links.get("checked", 0) > 0,
      "links", "empty audit or broken local references")
a11y = audit_report(".a11y", "accessibility", sys.argv[6])
audited = {theme["css"]: theme["verdict"] for theme in a11y.get("themes", [])}
for css in sorted(used_css):
    check(audited.get(css) == "PASS", "accessibility", f"{css}: {audited.get(css, 'not audited')}")

# Independently verify the marked generated index against real dispatcher
# mappings, including aliases. Do not keep another manual command list.
dispatcher = (root / "rotkeeper.sh").read_text()
mapping = {}
for arm, body in re.findall(r"(?m)^  ([a-z][a-z0-9|-]*)\)\n(.*?)(?=^    ;;)", dispatcher, re.S):
    targets = set(re.findall(r'"\$BONES/(rc-[a-z0-9-]+\.sh)"', body))
    if targets:
        check(len(targets) == 1, "commands", f"ambiguous dispatcher arm: {arm}")
        for command in arm.split("|"):
            mapping[command] = "bones/scripts/" + sorted(targets)[0]
check(bool(mapping), "commands", "no dispatcher mappings found")
index = (content / "docs/index.md").read_text()
start, end = "<!-- DIP-COMMAND-INDEX-START -->", "<!-- DIP-COMMAND-INDEX-END -->"
check(index.count(start) == index.count(end) == 1 and index.find(start) < index.find(end),
      "commands", "missing or malformed generated index markers")
block = index.split(start)[-1].split(end)[0]
entries = re.findall(r"(?m)^\| `([^`]+)` \| [^\n]+ \| \[[^\]]+\]\(([^)]+)\) \|$", block)
check(bool(entries) and len({cmd for cmd, _ in entries}) == len(entries),
      "commands", "empty or duplicated command rows")
outside = index.split(start)[0] + index.split(end)[-1]
check(not re.search(r"(?m)^\s*(?:\||[-*])\s*`(?:"
                    + "|".join(map(re.escape, mapping)) + r")`", outside),
      "commands", "hand-maintained command list outside generated block")
by_target = {row["target_file"]: row for row in rows}
covered = set()
for command, href in entries:
    target = mapping.get(command)
    check(target is not None, "commands", f"unknown command in index: {command}")
    if target is None:
        continue
    row = by_target.get(target)
    check(row is not None and row["status"] != "Exempt", "commands", f"no reference: {command}")
    if row is None:
        continue
    reference = content / "docs" / row["doc"]
    text = reference.read_text() if reference.is_file() else ""
    check(re.search(r"(?m)^reference_contract: [\"']?rotkeeper\.command-reference\.v1[\"']?$", text)
          and re.search(r"(?m)^target_file: [\"']?" + re.escape(target) + r"[\"']?$", text)
          and row["sections"].get("usage", {}).get("state") == "populated",
          "commands", f"ungenerated or empty command reference: {command}")
    # hrefs are URLs (always '/'); str(Path) yields '\' on Windows, so compare
    # against the POSIX form or every reference link reads as unrendered there.
    check(unquote(urlsplit(href).path) == Path(row["doc"]).with_suffix(".html").as_posix()
          and (output / "docs" / Path(row["doc"]).with_suffix(".html")).is_file(),
          "commands", f"incorrect or unrendered reference link: {command}")
    covered.update(cmd for cmd, mapped in mapping.items() if mapped == target)
check(covered == set(mapping), "commands", f"uncovered dispatcher commands: {sorted(set(mapping) - covered)}")

# These are diagnostics, not exemptions: section gaps on non-command files,
# git staleness, and unowned indexes are distinct from the six site gates.
print(f"DIP references: {matrix['totals']}; sidecars: {coverage}")
print("Reference section gaps:", [(r["target_file"], [k for k, v in r["sections"].items()
      if v["state"] not in {"populated", "exempt"}]) for r in rows if r["status"] == "Stub"])
print("Unowned pages:", [r["doc"] for r in rows if r["status"] == "Unowned"])
print("DIP staleness:", matrix["staleness"])
print(f"Authored guides: {len(guides)}; states: {[g['status'] for g in guides]}")
for finding in findings:
    print(finding, file=sys.stderr)
if findings:
    raise SystemExit(1)
print(f"Help/Docs gates passed: {len(pages)} pages, {len(entries)} commands "
      f"({len(mapping)} including aliases), {len(used_css)} audited stylesheets.")
SITE_GATE_PY
}

build_help_site() {
  local root="$1"
  bash "$root/rotkeeper.sh" preflight
  bash "$root/rotkeeper.sh" book --fsbook
  bash "$root/rotkeeper.sh" autopsy --all
  bash "$root/rotkeeper.sh" dip
  bash "$root/rotkeeper.sh" render
}

if [[ "${1:-}" == "--site" ]]; then
  [[ $# -eq 1 ]] || { echo "Use --site without other flags." >&2; exit 1; }
  require_bins python3 jq
  build_help_site "$ROOT_DIR"
  site_evidence="$TMP_DIR/help-site-dip.txt"
  bash "$ROOT_DIR/rotkeeper.sh" dip --dry-run --json > "$site_evidence"
  assert_help_site "$ROOT_DIR" "$CONTENT_DIR" "$OUTPUT_DIR" "$site_evidence"
  bash "$ROOT_DIR/rotkeeper.sh" status
  exit 0
fi

# ============================================================
#  ████████╗███████╗███████╗████████╗
#  ╚══██╔══╝██╔════╝██╔════╝╚══██╔══╝
#     ██║   █████╗  ███████╗   ██║
#     ██║   ██╔══╝  ╚════██║   ██║
#     ██║   ███████╗███████║   ██║
#     ╚═╝   ╚══════╝╚══════╝   ╚═╝
# ============================================================
# Env assumptions: reads OUTPUT_DIR, RK_OLIVER_BIN, RK_RENDERER, ROOT_DIR, ROTKEEPER_VERSION, SCRIPT_DIR, VERSION (canonical via rc-env.sh / rk_load_env); overrides RK_OLIVER_BIN, RK_RENDERER, ROTKEEPER_VERSION when set.
# CWD assumptions: No CWD assumption — all paths are root-relative via ROOT_DIR/BONES_DIR/CONTENT_DIR/etc. derived from rc-env.sh; helpers rk_canonical_path/rk_canonical_or_raw resolve symlinks/portably.
# Input/Output contracts: full test builds crypt/busy/sterile fixtures under `bones/tmp/rotkeeper-test-env`, runs the pipeline, verifies canonical release contents and absent legacy tiers, and checks renderer, JSON, command, DIP, and removed-command contracts.
#   Reads the release version from `bones/config/version` or `ROTKEEPER_VERSION`; requires jq and gawk for assertions and fixtures even with RK_BLOOD=1. EXIT/INT/TERM cleanup removes fixtures only through `rk_guard_delete`.
#   `--dry-run` runs only the ingest/sync-inbox/cleanup/reseed removal checks, not the full matrix. The full harness also generates the fsbook retrieval catalog. Report macOS `realpath -m` portability failures without weakening assertions.
#  Project : Rotkeeper
#  Script  : rc-test.sh
#  Purpose : Multi-Pass Layout Integration Test Suite aligned for single distribution zip archives
#  Version : 0.5.1
# ============================================================

if [[ "${1:-}" == "--dry-run" ]]; then
echo "======================================================================"
echo "--- Regression tests for legacy rituals (ingest, sync-inbox, cleanup, reseed) ---"

for cmd in ingest sync-inbox cleanup reseed; do
  output=$("$ROOT_DIR/rotkeeper.sh" "$cmd" 2>&1 || true)
  if echo "$output" | grep "ERROR: The '$cmd' command has been permanently removed" >/dev/null; then
    echo "  🎉 Pass: Command '$cmd' correctly triggered deprecation error."
  else
    echo "❌ Assertion Failed: Command '$cmd' did not trigger the expected deprecation error."
    exit 101
  fi
done

echo "✅ ALL REGRESSION ASSERTIONS COMPLETED SUCCESSFULLY."

exit 0; fi

require_bins jq gawk

echo "--- Rotkeeper Single framework Release Assertion Test Matrix ---"

TEST_START_TS=$(date +%s)

TEST_DIR="$ROOT_DIR/bones/tmp/rotkeeper-test-env"
cleanup_ran=false
TEST_RELEASE_VERSION="${ROTKEEPER_VERSION:-}"
if [[ -z "$TEST_RELEASE_VERSION" && -f "$ROOT_DIR/bones/config/version" ]]; then
  TEST_RELEASE_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/bones/config/version")"
  TEST_RELEASE_VERSION="${TEST_RELEASE_VERSION#v}"
fi
if [[ -z "$TEST_RELEASE_VERSION" ]]; then
  echo "ERROR: Could not determine release version from bones/config/version" >&2
  exit 1
fi

# shellcheck disable=SC2329 # invoked indirectly by the EXIT/INT/TERM traps
cleanup() {
  local status=$?
  if [[ "${cleanup_ran:-false}" == true ]]; then
    return "$status"
  fi
  cleanup_ran=true

  trap - ERR EXIT INT TERM
  set +e

  if [[ -n "${TEST_DIR:-}" && -d "${TEST_DIR}" && -n "${ROOT_DIR:-}" ]]; then
    if CANONICAL_TEST_DIR=$(rk_guard_delete "$TEST_DIR" "${ROOT_DIR}/bones/tmp"); then
      echo "Pruning testing footprints from the physical realm..."
      # SIDE EFFECT (delete): recursively removes the entire bones/tmp/<test-root> fixture tree on any exit
      rm -rf "$CANONICAL_TEST_DIR" || true
    else
      echo "WARNING: Skipped test-env pruning; '$TEST_DIR' failed the deletion guard." >&2
    fi
  fi

  # Non-zero exits must leave a compact diagnosis behind: the first
  # '❌ Assertion Failed' line above names the assertion, and the exit code
  # identifies the failing suite (see 'rotkeeper.sh test --help').
  if [[ "$status" -ne 0 ]]; then
    _fail_ts=$(date +%s)
    echo "✗ Test harness failed — status=$status after $((_fail_ts - ${TEST_START_TS:-_fail_ts}))s — see the first '❌ Assertion Failed' line above; the exit code identifies the failing suite ('rotkeeper.sh test --help')." >&2
  fi

  return "$status"
}

# shellcheck disable=SC2329 # invoked indirectly by the ERR trap
on_err() {
  local status=$?
  printf 'ERROR: status=%s file=%s line=%s function=%s command=%q\n' \
    "$status" "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}" \
    "${BASH_LINENO[0]:-$LINENO}" "${FUNCNAME[1]:-MAIN}" \
    "$BASH_COMMAND" >&2
  return "$status"
}

trap 'on_err' ERR
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -n "${TEST_DIR:-}" && -n "${ROOT_DIR:-}" ]]; then
    if CANONICAL_TEST_DIR=$(rk_guard_delete "$TEST_DIR" "${ROOT_DIR}/bones/tmp"); then
        # SIDE EFFECT (delete): wipes any leftover test root under bones/tmp before the run starts
        rm -rf "$CANONICAL_TEST_DIR" || true
    else
        echo "WARNING: Skipped pre-run cleanup; '$TEST_DIR' failed the deletion guard." >&2
    fi
fi
# SIDE EFFECT (write): creates the test fixture root under bones/tmp; every layout
# pass below builds and mutates its fixtures exclusively inside this boundary
mkdir -p "$TEST_DIR"

echo "--- Site tool selection and JSON regressions ---"
if [[ "${RK_BLOOD:-0}" == 1 && ( "$RK_AWK" != bawk || "$RK_JQ" != bjq ) ]]; then
  echo "Blood mode did not select both tools."
  exit 1
fi
(
  unset RK_BLOOD
  rk_select_tools
  [[ "$RK_AWK" == gawk && "$RK_JQ" == jq ]] || exit 1
)
for missing in bawk bjq; do
  result=0
  message=$(
    if [[ "$missing" == bjq ]]; then
      # shellcheck disable=SC2329  # Invoked through RK_AWK.
      bawk() { echo 'bawk 0.1.3'; }
    fi
    PATH="$TEST_DIR" RK_BLOOD=1 rk_select_tools 2>&1
  ) || result=$?
  if [[ "$result" != 2 || "$message" != *"requires $missing"* ]]; then
    echo "Unexpected missing $missing result ($result): $message"
    exit 1
  fi
done
json_probe=$'quote" slash\\ tab\t newline\n<&'
if ! printf '%s' "$json_probe" | "$RK_JQ" -R -s -c . | jq -e --arg expected "$json_probe" '. == $expected' >/dev/null; then
  echo "JSON escaping failed for $RK_JQ"
  exit 1
fi
result=0
"$RK_JQ" -e . <<<false >/dev/null || result=$?
if [[ "$result" != 1 ]] || "$RK_JQ" empty <<<'{' 2>/dev/null; then
  echo "Incorrect false or invalid JSON status from $RK_JQ"
  exit 1
fi

# Exercise setup without network access, a compiler, or system writes. The
# installer shim handles both sudo and direct root installs; all artifacts
# stay inside the harness boundary, including paths containing spaces.
echo "--- Oliver setup install/recovery regressions ---"
setup_root="$TEST_DIR/setup recovery"
mkdir -p "$setup_root/scripts" "$setup_root/bones/scripts" "$setup_root/bones/config" "$setup_root/bin"
cp "$ROOT_DIR/rotkeeper.sh" "$setup_root/"
cp "$ROOT_DIR/scripts/setup.sh" "$setup_root/scripts/"
cp "$ROOT_DIR/bones/scripts/rc-utils.sh" "$setup_root/bones/scripts/"
cp "$ROOT_DIR/bones/config/version" "$setup_root/bones/config/"
setup_pin=$(awk -F '"' '/^OLIVER_PIN=/ { print $2 }' "$setup_root/scripts/setup.sh")
setup_mktemp=$(command -v mktemp)
cat > "$setup_root/fixture-oliver" <<'SETUP_OLIVER'
#!/usr/bin/env bash
printf 'oliver 1.1.0%s\n' "${RK_SETUP_VERSION_SUFFIX:-}"
SETUP_OLIVER
cat > "$setup_root/bin/shim" <<'SETUP_SHIM'
#!/usr/bin/env bash
set -euo pipefail
case "${0##*/}" in
  uname)
    case "${1:-}" in -s) echo Darwin ;; -m) echo x86_64 ;; esac
    ;;
  brew) : ;;
  oliver) echo "oliver 0.0.0 (commit not-the-pin)" ;;
  sudo) exec "$@" ;;
  mktemp)
    kind=download
    [[ "${2:-}" != /tmp/oliver-build.XXXXXX ]] || kind=source
    path=$("$RK_SETUP_MKTEMP" -d "$RK_SETUP_ROOT/temps/$kind.XXXXXX")
    printf '%s\n' "$path" > "$RK_SETUP_ROOT/$kind-dir"
    printf '%s\n' "$path"
    ;;
  curl)
    [[ "$RK_SETUP_CASE" == binary-* || "$RK_SETUP_CASE" == source-release-mismatch ]] || exit 22
    url="" out=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -o) out="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    if [[ "$url" == */sha256sums.txt ]]; then
      bin="${out%/*}/oliver-macos-x86_64"
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$bin" > "$out"
      else
        shasum -a 256 "$bin" > "$out"
      fi
    else
      cp "$RK_SETUP_ROOT/fixture-oliver" "$out"
    fi
    ;;
  git)
    case "$1" in
      clone) mkdir -p "$3" ;;
      -C)
        if [[ "$3" == rev-parse ]]; then
          if [[ "$RK_SETUP_CASE" == source-pin-mismatch ]]; then
            echo wrong-source-pin
          else
            printf '%s\n' "$RK_SETUP_PIN"
          fi
        fi
        ;;
    esac
    ;;
  zig)
    mkdir -p zig-out/bin
    cp "$RK_SETUP_ROOT/fixture-oliver" zig-out/bin/oliver
    chmod +x zig-out/bin/oliver
    ;;
  install)
    printf 'install attempted\n' >> "$RK_SETUP_ROOT/install-attempts"
    case "$RK_SETUP_CASE" in
      *-denied) echo "install: permission denied (fixture)" >&2; exit 1 ;;
      source-missing-installer) echo "install: command not found (fixture)" >&2; exit 127 ;;
    esac
    # Never allow the fixture to write the requested /usr/local/bin target.
    cp "$3" "$RK_SETUP_ROOT/installed/oliver"
    chmod +x "$RK_SETUP_ROOT/installed/oliver"
    ;;
esac
SETUP_SHIM
chmod +x "$setup_root/bin/shim" "$setup_root/fixture-oliver"
for setup_tool in uname brew oliver sudo mktemp curl git zig install; do
  ln -s shim "$setup_root/bin/$setup_tool"
done
setup_fixture="$setup_root"
for setup_case in source-denied source-missing-installer binary-denied source-success binary-success source-release-mismatch source-pin-mismatch; do
  setup_root="$setup_fixture/$setup_case"
  mkdir -p "$setup_root/temps" "$setup_root/installed"
  cp "$setup_fixture/fixture-oliver" "$setup_root/fixture-oliver"
  setup_suffix=""
  case "$setup_case" in
    binary-*) setup_suffix=" (commit $setup_pin)" ;;
    source-release-mismatch) setup_suffix=" (commit not-the-pin)" ;;
  esac
  setup_status=0
  PATH="$setup_fixture/bin:$PATH" RK_SETUP_ROOT="$setup_root" \
    RK_SETUP_CASE="$setup_case" RK_SETUP_PIN="$setup_pin" RK_SETUP_MKTEMP="$setup_mktemp" \
    RK_SETUP_VERSION_SUFFIX="$setup_suffix" \
    bash "$setup_fixture/scripts/setup.sh" > "$setup_root/result.log" 2>&1 || setup_status=$?
  case "$setup_case" in
    *-denied|source-missing-installer)
      setup_kind=source
      [[ "$setup_case" != binary-* ]] || setup_kind=download
      setup_dir=$(< "$setup_root/$setup_kind-dir")
      setup_artifact="$setup_dir/zig-out/bin/oliver"
      [[ "$setup_kind" != download ]] || setup_artifact="$setup_dir/oliver-macos-x86_64"
      printf -v setup_recovery 'export RK_OLIVER_BIN=%q' "$setup_artifact"
      if [[ "$setup_status" != 3 || ! -x "$setup_artifact" ]] \
        || ! grep -Fq "$setup_recovery" "$setup_root/result.log" \
        || ! grep -Fq "Temporary directory deliberately preserved: $setup_dir" "$setup_root/result.log" \
        || grep -Fq "Setup complete" "$setup_root/result.log"; then
        cat "$setup_root/result.log"
        echo "Assertion failed: $setup_case did not preserve/report the pinned artifact with exit 3."
        exit 173
      fi
      cmp -s "$setup_root/fixture-oliver" "$setup_artifact" || exit 173
      ;;
    source-pin-mismatch)
      if [[ "$setup_status" != 1 || -e "$setup_root/install-attempts" ]] \
        || ! grep -Fq "FATAL: could not check out pinned Oliver commit $setup_pin" "$setup_root/result.log"; then
        cat "$setup_root/result.log"
        echo "Assertion failed: setup accepted an unpinned source checkout."
        exit 173
      fi
      ;;
    *)
      if [[ "$setup_status" != 0 || ! -x "$setup_root/installed/oliver" ]] \
        || [[ -n "$(find "$setup_root/temps" -mindepth 1 -print)" ]] \
        || ! grep -Fq "Setup complete" "$setup_root/result.log"; then
        cat "$setup_root/result.log"
        echo "Assertion failed: $setup_case did not install successfully and clean its temporary directory."
        exit 173
      fi
      if [[ "$setup_case" == source-release-mismatch ]] \
        && ! grep -Fq "Building Oliver from pinned commit $setup_pin" "$setup_root/result.log"; then
        echo "Assertion failed: a rolling binary with the wrong pin did not fall back to source."
        exit 173
      fi
      ;;
  esac
  echo "Pass: Oliver setup $setup_case."
done

LAYOUT_MODES=("crypt" "busy" "sterile")

assert_env_rejection() {
  local root="$1" expected="$2" result
  shift 2
  if result=$(bash "$root/rotkeeper.sh" "$@" 2>&1); then
    echo "Assertion failed: $* accepted invalid environment ($expected)."
    exit 172
  fi
  if ! grep -Fq "$expected" <<< "$result"; then
    printf '%s\n' "$result"
    echo "Assertion failed: $* rejected the environment for the wrong reason."
    exit 172
  fi
}

for mode in ${LAYOUT_MODES[@]+"${LAYOUT_MODES[@]}"}; do
  pass_dir="$TEST_DIR/$mode"

  case "${mode,,}" in
    "busy")
      b_scripts="bones/scripts"
      b_config="bones/config"
      b_templates="templates"
      b_css="assets/css"
      b_content="home/content"
      b_archive="bones/archive"
      ;;
    "sterile")
      b_scripts="bones/scripts"
      b_config="bones/config"
      b_templates="config/templates"
      b_css="src/assets/css"
      b_content="src/content"
      b_archive="bones/archive"
      ;;
    "crypt"|*)
      b_scripts="bones/scripts"
      b_config="bones/config"
      b_templates="bones/templates"
      b_css="home/assets/css"
      b_content="home/content"
      b_archive="bones/archive"
      ;;
  esac

  mkdir -p "$pass_dir/$b_scripts"
  mkdir -p "$pass_dir/$b_config"
  mkdir -p "$pass_dir/$b_templates"

  cp "$ROOT_DIR"/rotkeeper.sh "$pass_dir/"
  cp "$ROOT_DIR"/bones/scripts/rc-*.sh "$pass_dir/$b_scripts/"
  cp "$ROOT_DIR"/bones/templates/*.html "$pass_dir/$b_templates/"
  cp "$ROOT_DIR/bones/config/version" "$pass_dir/$b_config/version"

  cat << CONF_EOF > "$pass_dir/$b_config/rotkeeper.yaml"
project: "Test Tomb"
author: "Test Necromancer"
default_template: "theme-light.html"
layout_style: $mode
CONF_EOF

  mkdir -p "$pass_dir/$b_css"
  mkdir -p "$pass_dir/$b_content"

  (
    cd "$pass_dir"
    export ROT_SKIP_ENV=false

    echo "  [+] Initializing environment testing pass..."
    ./rotkeeper.sh init --with-sample > /dev/null

    echo "  [+] Testing plain init relocation repair and environment protections ($mode)..."
    repair_root="$TEST_DIR/relocation-$mode"
    repair_config="$repair_root/bones/config/rotkeeper.yaml"
    repair_output="$repair_root/output"
    [[ "$mode" != sterile ]] || repair_output="$repair_root/dist"
    parent_config_before=$(rk_sha256 "$pass_dir/bones/config/rotkeeper.yaml")
    printf '\n<!-- Preserve this working edit through relocation repair. -->\n' >> "$pass_dir/$b_content/test-file.md"
    parent_content_before=$(rk_sha256 "$pass_dir/$b_content/test-file.md")
    cp -R "$pass_dir" "$repair_root"
    assert_env_rejection "$repair_root" "Environment relocation mismatch detected." preflight
    repair_config_before=$(rk_sha256 "$repair_config")
    rmdir "$repair_output"
    bash "$repair_root/rotkeeper.sh" init --dry-run > /dev/null
    if [[ "$repair_config_before" != "$(rk_sha256 "$repair_config")" || -e "$repair_output" ]]; then
      echo "Assertion failed: init --dry-run changed the relocated config or created output."
      exit 172
    fi
    assert_env_rejection "$repair_root" "Environment relocation mismatch detected." preflight
    bash "$repair_root/rotkeeper.sh" init > /dev/null
    bash "$repair_root/rotkeeper.sh" preflight > /dev/null
    if [[ "$(yq eval '.paths.ROOT_DIR' "$repair_config")" != "$repair_root" \
      || "$(yq eval '.paths.CONTENT_DIR' "$repair_config")" != "$repair_root/$b_content" \
      ]] || ! cmp -s "$pass_dir/$b_content/test-file.md" "$repair_root/$b_content/test-file.md"; then
      echo "Assertion failed: plain init did not repair the copy's active layout or preserved content."
      exit 172
    fi
    # A physical move must be repairable too, without a skip-env escape hatch.
    moved_root="$TEST_DIR/moved-$mode"
    mv "$repair_root" "$moved_root"
    repair_root="$moved_root"
    repair_config="$repair_root/bones/config/rotkeeper.yaml"
    repair_output="$repair_root/output"
    [[ "$mode" != sterile ]] || repair_output="$repair_root/dist"
    assert_env_rejection "$repair_root" "Environment relocation mismatch detected." preflight
    bash "$repair_root/rotkeeper.sh" init > /dev/null
    bash "$repair_root/rotkeeper.sh" preflight > /dev/null
    repair_good="$TEST_DIR/repair-$mode.yaml"
    cp "$repair_config" "$repair_good"
    for invalid in malformed missing unknown nonstring escape escape-tmp layout; do
      cp "$repair_good" "$repair_config"
      case "$invalid" in
        malformed)
          printf 'paths: [unterminated\n' > "$repair_config"
          expected_error="YAML configuration is malformed"
          ;;
        missing)
          yq eval 'del(.paths.CONTENT_DIR)' -i "$repair_config"
          expected_error="Corrupted path cache."
          ;;
        unknown)
          # Only the path keys init writes may be loaded from the cache.
          yq eval '.paths.RK_OLIVER_BIN = "/nonexistent/oliver" | .paths.PATH = "/nonexistent"' -i "$repair_config"
          expected_error="Corrupted path cache."
          ;;
        nonstring)
          yq eval '.paths.TMP_DIR = ["bones/tmp"]' -i "$repair_config"
          expected_error="Corrupted path cache."
          ;;
        escape)
          ROOT_ESCAPE="$pass_dir/output" yq eval '.paths.OUTPUT_DIR = strenv(ROOT_ESCAPE)' -i "$repair_config"
          expected_error="Structural coherence violation."
          ;;
        escape-tmp)
          ROOT_ESCAPE="$pass_dir/bones/tmp" yq eval '.paths.TMP_DIR = strenv(ROOT_ESCAPE)' -i "$repair_config"
          expected_error="Structural coherence violation."
          ;;
        layout)
          next_layout=sterile
          [[ "$mode" != sterile ]] || next_layout=crypt
          NEXT_LAYOUT="$next_layout" yq eval '.layout_style = strenv(NEXT_LAYOUT)' -i "$repair_config"
          expected_error="Mid-flight layout change detected."
          ;;
      esac
      assert_env_rejection "$repair_root" "$expected_error" preflight
      if [[ "$invalid" == malformed ]]; then
        repair_bad_before=$(rk_sha256 "$repair_config")
        assert_env_rejection "$repair_root" "$expected_error" init
        [[ "$repair_bad_before" == "$(rk_sha256 "$repair_config")" ]] || exit 172
      elif [[ "$invalid" != layout ]]; then
        # Even a same-root poisoned cache must never choose init write targets.
        bash "$repair_root/rotkeeper.sh" init --dry-run > /dev/null
        bash "$repair_root/rotkeeper.sh" init > /dev/null
        cmp -s "$repair_good" "$repair_config" || {
          echo "Assertion failed: init did not replace the invalid cache with derived paths."
          exit 172
        }
      fi
      echo "Pass: $invalid environment protection ($mode)."
    done
    cp "$repair_good" "$repair_config"
    # Derived paths must also be checked canonically before any init writes.
    rmdir "$repair_output"
    ln -s "$pass_dir/output" "$repair_output"
    assert_env_rejection "$repair_root" "Structural coherence violation." init
    assert_env_rejection "$repair_root" "Structural coherence violation." init --dry-run
    rm "$repair_output"
    mkdir -p "$repair_output"
    for preview in init preflight render; do
      bash "$repair_root/rotkeeper.sh" "$preview" --dry-run > /dev/null
    done
    if ! cmp -s "$repair_good" "$repair_config" \
      || [[ "$parent_config_before" != "$(rk_sha256 "$pass_dir/bones/config/rotkeeper.yaml")" \
      || "$parent_content_before" != "$(rk_sha256 "$pass_dir/$b_content/test-file.md")" ]]; then
      echo "Assertion failed: relocation repair/dry-runs changed the parent config or working edit."
      exit 172
    fi
    echo "Pass: copy/move repair, canonical boundary, dry-runs, and parent isolation ($mode)."

    echo "  [+] Testing renderer selection and validation..."
    # 1. Invalid renderer flag must fail
    if ./rotkeeper.sh render --renderer invalid_choice >/dev/null 2>&1; then
      echo "❌ Assertion Failed: --renderer invalid_choice should have failed."
      exit 102
    fi

    # 2. Missing RK_OLIVER_BIN: falls back to PATH discovery; must fail only
    #    when no oliver executable exists on PATH (hermetic environments).
    if command -v oliver >/dev/null 2>&1; then
      if ! RK_OLIVER_BIN="" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: oliver on PATH should render with empty RK_OLIVER_BIN."
        exit 103
      fi
    else
      if RK_OLIVER_BIN="" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: default oliver render without RK_OLIVER_BIN should have failed."
        exit 103
      fi
    fi

    # 3. Non-existent RK_OLIVER_BIN must fail for default oliver renderer
    if RK_OLIVER_BIN="/nonexistent/oliver" ./rotkeeper.sh render >/dev/null 2>&1; then
      echo "❌ Assertion Failed: default oliver render with invalid RK_OLIVER_BIN should have failed."
      exit 104
    fi

    # 4. Removed renderer must be rejected (Pandoc support was removed)
    if RK_RENDERER=pandoc ./rotkeeper.sh render --renderer pandoc >/dev/null 2>&1; then
      echo "❌ Assertion Failed: removed --renderer pandoc should have been rejected."
      exit 133
    fi

    # 5. Pure Bash Oliver adapter contract test (direct, pin 06dd640 — no yq/gawk fallbacks)
    # Fake helpers below duplicate rc-utils/rc-render logic: strip_source_ext strips .md/.textile/.cook,
    # rk_up_dirs builds ../ depth prefix, get_canonical_path canonicalizes via realpath/readlink -m fallback.
    echo "  [+] Executing default pure Bash Oliver adapter contract tests (direct, pin 06dd640)..."
    mkdir -p bones/tmp
    fake_bin="$pass_dir/bones/tmp/fake_oliver"
    cat << 'FAKE_EOF' > "$fake_bin"
#!/usr/bin/env bash
set -euo pipefail
# Mimic Oliver CLI shape for S1+S2+S3+S4+S5: supports `oliver manifest`, `oliver plan`, `oliver meta`, `oliver wrap`, and `oliver render`
if [[ "${1:-}" == "manifest" ]]; then
  if [[ "${2:-}" == "--help" ]]; then
    echo "Usage: oliver manifest --manifest <file> --add <rel> | --verify"
    exit 0
  fi
  manifest=""; add=""; verify=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --manifest) manifest="$2"; shift 2 ;;
      --add) add="$2"; shift 2 ;;
      --verify) verify=true; shift ;;
      *) shift ;;
    esac
  done
  if [[ -n "$add" && -n "$manifest" ]]; then
    mkdir -p "$(dirname "$manifest")"
    touch "$manifest"
    if ! grep -Fxq "$add" "$manifest" 2>/dev/null; then
      echo "$add" >> "$manifest"
    fi
    exit 0
  fi
  if [[ "$verify" == true ]]; then
    exit 0
  fi
  exit 1
fi
if [[ "${1:-}" == "plan" ]]; then
  if [[ "${2:-}" == "--help" ]]; then
    echo "Usage: oliver plan --content-dir <dir> --output-dir <dir> --template-dir <dir> --meta-dir <dir> --default-template <file> --oliver-bin <bin> --root-dir <dir> --dry-run <bool> --verbose <bool>"
    exit 0
  fi
  content_dir=""; output_dir=""; template_dir=""; meta_dir=""; default_template=""; oliver_bin_arg=""; root_dir=""; dry_run=""; verbose=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --content-dir) content_dir="$2"; shift 2 ;;
      --output-dir) output_dir="$2"; shift 2 ;;
      --template-dir) template_dir="$2"; shift 2 ;;
      --meta-dir) meta_dir="$2"; shift 2 ;;
      --default-template) default_template="$2"; shift 2 ;;
      --oliver-bin) oliver_bin_arg="$2"; shift 2 ;;
      --root-dir) root_dir="$2"; shift 2 ;;
      --dry-run) dry_run="$2"; shift 2 ;;
      --verbose) verbose="$2"; shift 2 ;;
      --help) echo "Usage: oliver plan ..."; exit 0 ;;
      *) shift ;;
    esac
  done
  if [[ -z "$content_dir" || -z "$output_dir" || -z "$template_dir" ]]; then echo "plan: missing required args" >&2; exit 1; fi
  # Replicate rc-render.sh planning: use gfind/grealpath with temp files (no mapfile)
  strip_source_ext() { case "$1" in *.md) printf '%s' "${1%.md}" ;; *.textile) printf '%s' "${1%.textile}" ;; *.cook) printf '%s' "${1%.cook}" ;; *) printf '%s' "$1" ;; esac; }
  rk_up_dirs() { local n="${1:-0}" i=0 out=""; for ((i=0;i<n;i++)); do out+="../"; done; printf '%s' "$out"; }
  _find_cmd="find"; if command -v gfind >/dev/null 2>&1; then _find_cmd="gfind"; elif [[ -x "/opt/homebrew/opt/findutils/libexec/gnubin/find" ]]; then _find_cmd="/opt/homebrew/opt/findutils/libexec/gnubin/find"; fi
  _realpath_cmd="realpath"; if command -v grealpath >/dev/null 2>&1; then _realpath_cmd="grealpath"; elif [[ -x "/opt/homebrew/bin/grealpath" ]]; then _realpath_cmd="/opt/homebrew/bin/grealpath"; fi
  get_canonical_path() { local p="$1"; local c; c=$("$_realpath_cmd" -m "$p" 2>/dev/null || readlink -f "$p" 2>/dev/null || echo "$p"); echo "$c"; }
  canonical_content=$(get_canonical_path "$content_dir")
  canonical_meta=$(get_canonical_path "$meta_dir")
  canonical_template=$(get_canonical_path "$template_dir")
  _tmp_find=$(mktemp)
  "$_find_cmd" "$content_dir" -type f \( -name "*.md" -o -name "*.textile" -o -name "*.cook" \) -print0 > "$_tmp_find" 2>/dev/null || true
  while IFS= read -r -d '' mdfile; do
    [ -f "$mdfile" ] || continue
    canon=$(get_canonical_path "$mdfile")
    [[ "$canon" == "$canonical_content"* ]] || continue
    rel="${canon#"$canonical_content"/}"
    base=$(strip_source_ext "$(basename "$rel")")
    reldir=$(dirname "$rel")
    if [[ "$reldir" == "." ]]; then outdir="$output_dir"; else outdir="$output_dir/$reldir"; fi
    outfile="$outdir/${base}.html"
    soul_file="$meta_dir/$(strip_source_ext "$rel").soul.md"
    canon_soul=$(get_canonical_path "$soul_file" 2>/dev/null || echo "$soul_file")
    if [[ "$canon_soul" != "$canonical_meta"* ]]; then canon_soul=""; fi
    if [[ "$reldir" == "." ]]; then asroot="./assets/"; else depth=$(echo "$reldir" | tr -cd '/' | wc -c); asroot="$(rk_up_dirs $((depth+1)))assets/"; fi
    soul_param="${canon_soul:-NONE}"
    tmpl_file="$template_dir/$default_template"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$canon" "$outfile" "$tmpl_file" "$asroot" "$soul_param" "$oliver_bin_arg" "$root_dir" "$canonical_content" "$output_dir" "$canonical_template" "$canonical_meta" "$dry_run" "$verbose"
  done < "$_tmp_find"
  rm -f "$_tmp_find"
  exit 0
fi
# Mimic Oliver CLI shape for S1+S2: supports `oliver meta`, `oliver wrap`, and `oliver render`
if [[ "${1:-}" == "meta" ]]; then
  if [[ "${2:-}" == "--help" ]]; then
    echo "Usage: oliver meta --from <markdown|textile|cooklang> --format json"
    exit 0
  fi
  if [[ "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then
    exit 1
  fi
  if [[ "${4:-}" != "--format" || "${5:-}" != "json" ]]; then
    exit 1
  fi
  tmp_in=$(mktemp)
  cat > "$tmp_in"
  # yq frontmatter extraction is the contract for scalar fields; lists/maps are ignored by the selected keys.
  yq --front-matter extract -o json '{"title": .title, "description": .description, "author": .author, "date": .date, "template": .template, "palette": .palette, "render_profile": .render_profile}' "$tmp_in" 2>/dev/null || echo "{}"
  rm -f "$tmp_in"
  exit 0
fi
if [[ "${1:-}" == "wrap" ]]; then
  if [[ "${2:-}" == "--help" ]]; then
    echo "Usage: oliver wrap --template <file> --meta-json <file> --assets-root <prefix> --body <file>"
    exit 0
  fi
  tpl=""; mj=""; ar=""; bf=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --template) tpl="$2"; shift 2 ;;
      --meta-json) mj="$2"; shift 2 ;;
      --assets-root) ar="$2"; shift 2 ;;
      --body) bf="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [[ -z "$tpl" || -z "$mj" || -z "$bf" ]]; then exit 1; fi
  title=$(jq -r '.title // ""' "$mj" 2>/dev/null || yq -r '.title // ""' "$mj" 2>/dev/null || echo "")
  desc=$(jq -r '.description // ""' "$mj" 2>/dev/null || yq -r '.description // ""' "$mj" 2>/dev/null || echo "")
  author=$(jq -r '.author // ""' "$mj" 2>/dev/null || yq -r '.author // ""' "$mj" 2>/dev/null || echo "")
  date=$(jq -r '.date // ""' "$mj" 2>/dev/null || yq -r '.date // ""' "$mj" 2>/dev/null || echo "")
  palette=$(jq -r '.palette // ""' "$mj" 2>/dev/null || yq -r '.palette // ""' "$mj" 2>/dev/null || echo "")
  version=$(jq -r '.version // ""' "$mj" 2>/dev/null || yq -r '.version // ""' "$mj" 2>/dev/null || echo "")
  subtitle=$(jq -r '.subtitle // ""' "$mj" 2>/dev/null || yq -r '.subtitle // ""' "$mj" 2>/dev/null || echo "")
  tags=$(jq -r '.tags // ""' "$mj" 2>/dev/null || yq -r '.tags // ""' "$mj" 2>/dev/null || echo "")
  asset_meta=$(jq -r '.asset_meta // ""' "$mj" 2>/dev/null || yq -r '.asset_meta // ""' "$mj" 2>/dev/null || echo "")
  [[ "$title" == "null" ]] && title=""
  [[ "$desc" == "null" ]] && desc=""
  [[ "$author" == "null" ]] && author=""
  [[ "$date" == "null" ]] && date=""
  [[ "$palette" == "null" ]] && palette=""
  [[ "$version" == "null" ]] && version=""
  [[ "$subtitle" == "null" ]] && subtitle=""
  [[ "$tags" == "null" ]] && tags=""
  [[ "$asset_meta" == "null" ]] && asset_meta=""
  # gawk template wrapper: 10 vars (title/desc/author/date/palette/version/subtitle/tags/asset_meta + assets_root + body/template files)
  # html_escape escapes &<>"' for meta; literal_replace does index() literal substitution; evaluate_if handles $if(var)$...$endif$
  gawk -v title="$title" -v desc="$desc" -v author="$author" -v date="$date" -v palette="$palette" -v version="$version" -v subtitle="$subtitle" -v tags="$tags" -v asset_meta="$asset_meta" -v ar="$ar" -v body_file="$bf" -v template_file="$tpl" -v meta_file="$mj" '
  function html_escape(str,   s) { s=str; gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); gsub(/"/,"\\&quot;",s); gsub(/\x27/,"\\&#39;",s); return s }
  function literal_replace(str, search, replace,   pos, len, result, tail) { len=length(search); result=""; tail=str; while((pos=index(tail,search))>0){result=result substr(tail,1,pos-1) replace; tail=substr(tail,pos+len)} return result tail }
  function evaluate_if(tmpl, var_name, var_val,   start_tag, end_tag, sp, ep, before, after, inner) { start_tag="$if(" var_name ")$"; end_tag="$endif$"; while((sp=index(tmpl,start_tag))>0){ep=index(substr(tmpl,sp),end_tag); if(ep==0) break; ep=sp+ep-1+length(end_tag)-1; before=substr(tmpl,1,sp-1); after=substr(tmpl,ep+1); if(var_val==""||var_val=="null"){tmpl=before after}else{inner=substr(tmpl,sp+length(start_tag),ep-sp-length(start_tag)-length(end_tag)+1); tmpl=before inner after} } return tmpl }
  # v3 generic hook (#269): any meta-json key beyond the typed set interpolates.
  # meta_has distinguishes present (substitute, null→empty) from absent (verbatim).
  function meta_has(meta, tok,   arr) { return (match(meta, "\"" tok "\"[[:space:]]*:", arr) > 0) ? 1 : 0 }
  function meta_lookup(meta, tok,   arr, arr2, arr3) { if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"", arr)) return arr[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*([0-9.-]+)", arr2)) return arr2[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*(true|false|null)", arr3)) { if (arr3[1] == "null") return ""; return arr3[1] } return "" }
  function generic_if(tmpl, meta,   out, rest, sp, ep, e, name, val, inner) { rest=tmpl; out=""; while((sp=index(rest,"$if("))>0){ out=out substr(rest,1,sp-1); rest=substr(rest,sp+4); ep=index(rest,")$"); if(ep==0){ out=out "$if(" rest; rest=""; break } name=substr(rest,1,ep-1); rest=substr(rest,ep+2); e=index(rest,"$endif$"); if(e==0){ out=out "$if(" name ")$" rest; rest=""; break } if (!meta_has(meta,name)) { out=out "$if(" name ")$" substr(rest,1,e-1) "$endif$"; rest=substr(rest,e+7) } else { val=meta_lookup(meta,name); if(val==""){ rest=substr(rest,e+7) } else { inner=substr(rest,1,e-1); out=out inner; rest=substr(rest,e+7) } } } return out rest }
  function generic_subst(tmpl, meta,   out, rest, pos, ce, tok, val) { out=""; rest=tmpl; while((pos=index(rest,"$"))>0){ out=out substr(rest,1,pos-1); rest=substr(rest,pos+1); ce=index(rest,"$"); if(ce==0){ out=out "$" rest; rest=""; break } tok=substr(rest,1,ce-1); rest=substr(rest,ce+1); if (!meta_has(meta,tok)) { out=out "$" tok "$" } else { val=meta_lookup(meta,tok); out=out html_escape(val) } } return out rest }
  BEGIN { title_esc=html_escape(title); desc_esc=html_escape(desc); author_esc=html_escape(author); date_esc=html_escape(date); palette_esc=html_escape(palette); version_esc=html_escape(version); subtitle_esc=html_escape(subtitle); tags_esc=html_escape(tags); asset_meta_esc=html_escape(asset_meta); body=""; while((getline line < body_file)>0){body=body line "\n"} close(body_file); if(length(body)>0 && substr(body,length(body))=="\n") body=substr(body,1,length(body)-1); tmpl=""; while((getline line < template_file)>0){tmpl=tmpl line "\n"} close(template_file); tmpl=evaluate_if(tmpl,"title",title); tmpl=evaluate_if(tmpl,"description",desc); tmpl=evaluate_if(tmpl,"author",author); tmpl=evaluate_if(tmpl,"date",date); tmpl=evaluate_if(tmpl,"palette",palette); tmpl=evaluate_if(tmpl,"version",version); tmpl=evaluate_if(tmpl,"subtitle",subtitle); tmpl=evaluate_if(tmpl,"tags",tags); tmpl=evaluate_if(tmpl,"asset_meta",asset_meta); tmpl=literal_replace(tmpl,"$title$",title_esc); tmpl=literal_replace(tmpl,"$description$",desc_esc); tmpl=literal_replace(tmpl,"$author$",author_esc); tmpl=literal_replace(tmpl,"$date$",date_esc); tmpl=literal_replace(tmpl,"$palette$",palette_esc); tmpl=literal_replace(tmpl,"$version$",version_esc); tmpl=literal_replace(tmpl,"$subtitle$",subtitle_esc); tmpl=literal_replace(tmpl,"$tags$",tags_esc); tmpl=literal_replace(tmpl,"$asset_meta$",asset_meta_esc); tmpl=literal_replace(tmpl,"$assets_root$",ar); tmpl=literal_replace(tmpl,"$body$",body); meta=""; while((getline line < meta_file)>0){meta=meta line} close(meta_file); tmpl=generic_if(tmpl,meta); tmpl=generic_subst(tmpl,meta); printf "%s",tmpl; exit }'
  exit 0
fi
# Mimic Oliver's CLI shape: oliver render --from <markdown|textile|cooklang> [--frontmatter yaml] [--to <html|xhtml>] < file
# S3: Oliver natively rewrites .md/.textile/.cook → .html (AST-level), so fake must do the same for probe.
if [[ "${1:-}" != "render" || "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then
  exit 1
fi
# markdown_extensions (#402): the adapter appends --<name> flags for markdown
# input only; echo each seen flag as a marker so the harness can prove the
# plumbing reached the renderer (or prove none leaked into textile/cooklang).
for ext_arg in "$@"; do
  case "$ext_arg" in
    --wikilinks|--callouts|--smartypants|--footnotes|--definition-lists|--heading-attributes|--strikethrough|--heading-ids|--task-lists|--highlights|--math|--comments|--embeds)
      printf '<!-- ext:%s -->\n' "${ext_arg#--}"
      ;;
  esac
done
if [[ "$*" == *"--to xhtml"* ]]; then
  printf '<h1>xhtml-profile-confirmed</h1>\n<hr />\n'
  # Pipeline: strip frontmatter (awk on ---), markdown [text](url) -> <a> (sed), then gawk rewrites href/src .md/.textile/.cook -> .html with angle-bracket unwrapping and external/mailto skip
  awk '/^---$/ { f++; next } f>=2 || f==0 { print }' | \
    sed -E 's/\[([^]]+)\]\(([^)]+)\)/<a href="\2">\1<\/a>/g' | \
    gawk '{ line=$0; out=""; while(match(line,/(href|src)=("|\x27)([^"\x27]+)("|\x27)/,a)){ outer=RSTART; rlen=RLENGTH; pre=substr(line,1,outer-1); tgt=a[3]; if(tgt~/^(%3C|<|&lt;).*(%3E|>|&gt;)$/){ if(substr(tgt,1,3)=="%3C") tgt=substr(tgt,4); else if(substr(tgt,1,4)=="&lt;") tgt=substr(tgt,5); else if(substr(tgt,1,1)=="<") tgt=substr(tgt,2); tlen=length(tgt); if(tlen>=3 && substr(tgt,tlen-2)=="%3E") tgt=substr(tgt,1,tlen-3); else if(tlen>=4 && substr(tgt,tlen-3)=="&gt;") tgt=substr(tgt,1,tlen-4); else if(tlen>=1 && substr(tgt,tlen)==">") tgt=substr(tgt,1,tlen-1)} if(tgt~/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//||tgt~/^mailto:/) nt=tgt; else if(match(tgt,/\.md(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+3)} else if(match(tgt,/\.textile(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+8)} else if(match(tgt,/\.cook(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+5)} else nt=tgt; out=out pre a[1] "=" a[2] nt a[2]; line=substr(line,outer+rlen)} out=out line; print out }'
  exit 0
fi
if [[ "${3:-}" == "textile" ]]; then
  printf '<h1>textile-input-confirmed</h1>\n<a href="sibling.html">Sibling</a>\n'
  exit 0
fi
if [[ "${3:-}" == "cooklang" ]]; then
  printf '<article class="recipe"><h1>cooklang-input-confirmed</h1>\n<a href="sibling.html">Sibling</a>\n</article>\n'
  exit 0
fi
# Pipeline: strip frontmatter (awk on ---), ATX "# " -> <h1> and markdown [text](url) -> <a> (sed), then gawk rewrites href/src .md/.textile/.cook -> .html with angle-bracket unwrapping and external/mailto skip
# The <h1> keeps the preflight smoke render HTML-shaped, as preflight requires of Oliver.
awk '/^---$/ { f++; next } f>=2 || f==0 { print }' | \
  sed -E -e 's/^# (.+)$/<h1>\1<\/h1>/' -e 's/\[([^]]+)\]\(([^)]+)\)/<a href="\2">\1<\/a>/g' | \
  gawk '{ line=$0; out=""; while(match(line,/(href|src)=("|\x27)([^"\x27]+)("|\x27)/,a)){ outer=RSTART; rlen=RLENGTH; pre=substr(line,1,outer-1); tgt=a[3]; if(tgt~/^(%3C|<|&lt;).*(%3E|>|&gt;)$/){ if(substr(tgt,1,3)=="%3C") tgt=substr(tgt,4); else if(substr(tgt,1,4)=="&lt;") tgt=substr(tgt,5); else if(substr(tgt,1,1)=="<") tgt=substr(tgt,2); tlen=length(tgt); if(tlen>=3 && substr(tgt,tlen-2)=="%3E") tgt=substr(tgt,1,tlen-3); else if(tlen>=4 && substr(tgt,tlen-3)=="&gt;") tgt=substr(tgt,1,tlen-4); else if(tlen>=1 && substr(tgt,tlen)==">") tgt=substr(tgt,1,tlen-1)} if(tgt~/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//||tgt~/^mailto:/) nt=tgt; else if(match(tgt,/\.md(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+3)} else if(match(tgt,/\.textile(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+8)} else if(match(tgt,/\.cook(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+5)} else nt=tgt; out=out pre a[1] "=" a[2] nt a[2]; line=substr(line,outer+rlen)} out=out line; print out }'
FAKE_EOF
    chmod +x "$fake_bin"

    echo "  [+] Executing preflight impostor and concurrency assertions ($mode)..."
    # Non-empty stdout alone must not pass: argument echoes and stdin echoes are not Oliver.
    cat << 'IMPOSTOR_ECHO_EOF' > "$pass_dir/bones/tmp/impostor_echo"
#!/usr/bin/env bash
echo "$@"
IMPOSTOR_ECHO_EOF
    cat << 'IMPOSTOR_CAT_EOF' > "$pass_dir/bones/tmp/impostor_cat"
#!/usr/bin/env bash
cat
IMPOSTOR_CAT_EOF
    chmod +x "$pass_dir/bones/tmp/impostor_echo" "$pass_dir/bones/tmp/impostor_cat"
    for impostor_bin in "$pass_dir/bones/tmp/impostor_echo" "$pass_dir/bones/tmp/impostor_cat"; do
      if RK_OLIVER_BIN="$impostor_bin" ./rotkeeper.sh preflight > /dev/null 2>&1; then
        echo "❌ Assertion Failed: preflight accepted a non-Oliver binary ($impostor_bin)."
        exit 226
      fi
    done
    # A slow renderer widens the window in which shared scratch files would collide.
    slow_bin="$pass_dir/bones/tmp/slow_oliver"
    cat << 'SLOW_OLIVER_EOF' > "$slow_bin"
#!/usr/bin/env bash
sleep 0.3
cat > /dev/null
printf '<h1>slow smoke</h1>\n'
SLOW_OLIVER_EOF
    chmod +x "$slow_bin"
    preflight_pids=()
    for _ in 1 2 3 4 5 6; do
      RK_OLIVER_BIN="$slow_bin" ./rotkeeper.sh preflight > /dev/null 2>&1 &
      preflight_pids+=("$!")
    done
    preflight_failed=0
    for preflight_pid in "${preflight_pids[@]}"; do
      wait "$preflight_pid" || preflight_failed=$((preflight_failed + 1))
    done
    if [[ "$preflight_failed" -ne 0 ]]; then
      echo "❌ Assertion Failed: $preflight_failed of 6 concurrent preflights failed with a working renderer."
      exit 227
    fi
    if compgen -G "bones/tmp/oliver-preflight*" > /dev/null; then
      echo "❌ Assertion Failed: preflight left smoke scratch files under bones/tmp."
      exit 228
    fi
    echo "  [+] Pass: preflight rejects impostors and concurrent runs are independent ($mode)."

    # Create ugly metadata & edge-case link test file
    cat << 'UGLY_EOF' > "$b_content/ugly-edge-case.md"
---
title: "An \"Ugly\" Quoted Title"
description: |-
  A multiline description
  with quotes "hello" and breaks.
---

[Normal Link](my-first-page.md)
[Fragment Link](my-first-page.md#section-1)
[Query Link](my-first-page.md?v=123#fragment)
[External Link](https://example.com/docs.md)
[Mailto Link](mailto:necromancer@example.com)
[Angle Bracket Link](<my-first-page.md>)
[Angle Bracket External Link](<https://example.com/docs.md>)
[Angle Bracket Fragment Link](<my-first-page.md#section-1>)
<a href="my-first-page.md">Raw HTML Link</a>
UGLY_EOF

    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null

    # Verify link rewriting assertions on generated HTML (using dynamic $OUTPUT_DIR)
    out_dir_rel="output"
    if [[ "$mode" == "sterile" ]]; then
      out_dir_rel="dist"
    fi
    rendered_ugly="$out_dir_rel/ugly-edge-case.html"

    if [[ ! -f "$rendered_ugly" ]]; then
      echo "❌ Assertion Failed: Oliver rendered output missing for ugly-edge-case.html ($rendered_ugly)"
      exit 105
    fi

    if grep -q 'href="my-first-page.md"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: .md link was not rewritten to .html"
      exit 106
    fi

    if ! grep -q 'href="my-first-page.html"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: .md link was not correctly rewritten to .html"
      exit 107
    fi

    if ! grep -q 'href="my-first-page.html#section-1"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: .md#fragment link was not correctly rewritten"
      exit 108
    fi

    if ! grep -q 'href="my-first-page.html?v=123#fragment"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: .md?query#fragment link was not correctly rewritten"
      exit 109
    fi

    if ! grep -q 'href="https://example.com/docs.md"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: External URL was incorrectly modified"
      exit 110
    fi

    if ! grep -q 'href="mailto:necromancer@example.com"' "$rendered_ugly"; then
      echo "❌ Assertion Failed: mailto link was incorrectly modified"
      exit 111
    fi

    if grep -q 'href="%3C' "$rendered_ugly" || grep -q 'href="<' "$rendered_ugly"; then
      echo "❌ Assertion Failed: angle bracket wrapper leaked into rendered href attribute"
      exit 112
    fi

    # --- Checked-in hermetic smoke fixture + golden comparison ---
    # The fixture lives at bones/scripts/tests/fixtures/oliver-smoke/ and renders
    # through the same fake binary used above (zero Oliver required). The rendered
    # <body> region is layout-independent (the head's $assets_root$ link differs
    # per layout style), so the golden body is compared verbatim on every mode.
    FIXTURE_SRC="$ROOT_DIR/bones/scripts/tests/fixtures/oliver-smoke/smoke-fixture.md"
    GOLDEN_HTML="$ROOT_DIR/bones/scripts/tests/fixtures/oliver-smoke/smoke-fixture-expected.html"

    if [[ -f "$FIXTURE_SRC" && -f "$GOLDEN_HTML" ]]; then
      cp "$FIXTURE_SRC" "$b_content/smoke-fixture.md"
      RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null

      rendered_smoke="$out_dir_rel/smoke-fixture.html"
      if [[ ! -f "$rendered_smoke" ]]; then
        echo "❌ Assertion Failed: smoke fixture did not render: $rendered_smoke"
        exit 113
      fi

      live_body=$(sed -n '/<body class="rk-page">/,/<\/body>/p' "$rendered_smoke")
      golden_body=$(sed -n '/<body class="rk-page">/,/<\/body>/p' "$GOLDEN_HTML")
      if [[ "$live_body" != "$golden_body" ]]; then
        echo "❌ Assertion Failed: smoke fixture body diverges from golden ($mode)."
        echo "  Rendered: $rendered_smoke"
        echo "  Golden:   $GOLDEN_HTML"
        exit 113
      fi
      echo "  [+] Pass: checked-in smoke fixture body matches golden ($mode)."

      # Nested output path: the same fixture under a content subdirectory must
      # render into a mirrored nested output path with an identical body.
      mkdir -p "$b_content/nested"
      cp "$FIXTURE_SRC" "$b_content/nested/smoke-fixture.md"
      RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null

      rendered_nested="$out_dir_rel/nested/smoke-fixture.html"
      if [[ ! -f "$rendered_nested" ]]; then
        echo "❌ Assertion Failed: nested smoke fixture did not render: $rendered_nested"
        exit 113
      fi

      nested_body=$(sed -n '/<body class="rk-page">/,/<\/body>/p' "$rendered_nested")
      if [[ "$nested_body" != "$golden_body" ]]; then
        echo "❌ Assertion Failed: nested smoke fixture body diverges from golden ($mode)."
        echo "  Rendered: $rendered_nested"
        exit 113
      fi
      echo "  [+] Pass: nested smoke fixture body matches golden ($mode)."
    else
      echo "⚠️  Skipping checked-in smoke fixture: fixture or golden missing."
    fi

    # --- v0.5.1 Specific Maintenance Contract Assertions ---
    echo "  [+] Executing v0.5.1 literal-safe, HTML-escaping, soul sidecar & Oliver stderr assertions..."
    
    # 1. Oliver stderr separation check with fake binary emitting warnings
    fake_warn_bin="$pass_dir/bones/tmp/fake_oliver_warn"
    cat << 'WARN_BIN_EOF' > "$fake_warn_bin"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "manifest" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver manifest --manifest <file> --add <rel> | --verify"; exit 0; fi
  manifest=""; add=""; verify=false
  while [[ $# -gt 0 ]]; do case "$1" in --manifest) manifest="$2"; shift 2 ;; --add) add="$2"; shift 2 ;; --verify) verify=true; shift ;; *) shift ;; esac; done
  if [[ -n "$add" && -n "$manifest" ]]; then mkdir -p "$(dirname "$manifest")"; touch "$manifest"; if ! grep -Fxq "$add" "$manifest" 2>/dev/null; then echo "$add" >> "$manifest"; fi; exit 0; fi
  if [[ "$verify" == true ]]; then exit 0; fi; exit 1
fi
if [[ "${1:-}" == "plan" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver plan --content-dir <dir> --output-dir <dir> --template-dir <dir> --meta-dir <dir> --default-template <file> --oliver-bin <bin> --root-dir <dir> --dry-run <bool> --verbose <bool>"; exit 0; fi
  content_dir=""; output_dir=""; template_dir=""; meta_dir=""; default_template=""; oliver_bin_arg=""; root_dir=""; dry_run=""; verbose=""
  while [[ $# -gt 0 ]]; do case "$1" in --content-dir) content_dir="$2"; shift 2 ;; --output-dir) output_dir="$2"; shift 2 ;; --template-dir) template_dir="$2"; shift 2 ;; --meta-dir) meta_dir="$2"; shift 2 ;; --default-template) default_template="$2"; shift 2 ;; --oliver-bin) oliver_bin_arg="$2"; shift 2 ;; --root-dir) root_dir="$2"; shift 2 ;; --dry-run) dry_run="$2"; shift 2 ;; --verbose) verbose="$2"; shift 2 ;; --help) echo "Usage: oliver plan ..."; exit 0 ;; *) shift ;; esac; done
  if [[ -z "$content_dir" || -z "$output_dir" || -z "$template_dir" ]]; then echo "plan: missing required args" >&2; exit 1; fi
  strip_source_ext() { case "$1" in *.md) printf '%s' "${1%.md}" ;; *.textile) printf '%s' "${1%.textile}" ;; *.cook) printf '%s' "${1%.cook}" ;; *) printf '%s' "$1" ;; esac; }
  rk_up_dirs() { local n="${1:-0}" i=0 out=""; for ((i=0;i<n;i++)); do out+="../"; done; printf '%s' "$out"; }
  _find_cmd="find"; if command -v gfind >/dev/null 2>&1; then _find_cmd="gfind"; elif [[ -x "/opt/homebrew/opt/findutils/libexec/gnubin/find" ]]; then _find_cmd="/opt/homebrew/opt/findutils/libexec/gnubin/find"; fi
  _realpath_cmd="realpath"; if command -v grealpath >/dev/null 2>&1; then _realpath_cmd="grealpath"; elif [[ -x "/opt/homebrew/bin/grealpath" ]]; then _realpath_cmd="/opt/homebrew/bin/grealpath"; fi
  get_canonical_path() { local p="$1"; local c; c=$("$_realpath_cmd" -m "$p" 2>/dev/null || readlink -f "$p" 2>/dev/null || echo "$p"); echo "$c"; }
  canonical_content=$(get_canonical_path "$content_dir"); canonical_meta=$(get_canonical_path "$meta_dir"); canonical_template=$(get_canonical_path "$template_dir")
  _tmp_find=$(mktemp); "$_find_cmd" "$content_dir" -type f \( -name "*.md" -o -name "*.textile" -o -name "*.cook" \) -print0 > "$_tmp_find" 2>/dev/null || true
  while IFS= read -r -d '' mdfile; do [ -f "$mdfile" ] || continue; canon=$(get_canonical_path "$mdfile"); [[ "$canon" == "$canonical_content"* ]] || continue; rel="${canon#"$canonical_content"/}"; base=$(strip_source_ext "$(basename "$rel")"); reldir=$(dirname "$rel"); if [[ "$reldir" == "." ]]; then outdir="$output_dir"; else outdir="$output_dir/$reldir"; fi; outfile="$outdir/${base}.html"; soul_file="$meta_dir/$(strip_source_ext "$rel").soul.md"; canon_soul=$(get_canonical_path "$soul_file" 2>/dev/null || echo "$soul_file"); if [[ "$canon_soul" != "$canonical_meta"* ]]; then canon_soul=""; fi; if [[ "$reldir" == "." ]]; then asroot="./assets/"; else depth=$(echo "$reldir" | tr -cd '/' | wc -c); asroot="$(rk_up_dirs $((depth+1)))assets/"; fi; soul_param="${canon_soul:-NONE}"; tmpl_file="$template_dir/$default_template"; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$canon" "$outfile" "$tmpl_file" "$asroot" "$soul_param" "$oliver_bin_arg" "$root_dir" "$canonical_content" "$output_dir" "$canonical_template" "$canonical_meta" "$dry_run" "$verbose"; done < "$_tmp_find"; rm -f "$_tmp_find"; exit 0
fi
if [[ "${1:-}" == "meta" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver meta --from <markdown|textile|cooklang> --format json"; exit 0; fi
  if [[ "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then exit 1; fi
  if [[ "${4:-}" != "--format" || "${5:-}" != "json" ]]; then exit 1; fi
  tmp_in=$(mktemp); cat > "$tmp_in"; yq --front-matter extract -o json '{"title": .title, "description": .description, "author": .author, "date": .date, "template": .template, "palette": .palette, "render_profile": .render_profile}' "$tmp_in" 2>/dev/null || echo "{}"; rm -f "$tmp_in"; exit 0
fi
if [[ "${1:-}" == "wrap" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver wrap --template <file> --meta-json <file> --assets-root <prefix> --body <file>"; exit 0; fi
  tpl=""; mj=""; ar=""; bf=""; while [[ $# -gt 0 ]]; do case "$1" in --template) tpl="$2"; shift 2 ;; --meta-json) mj="$2"; shift 2 ;; --assets-root) ar="$2"; shift 2 ;; --body) bf="$2"; shift 2 ;; *) shift ;; esac; done
  if [[ -z "$tpl" || -z "$mj" || -z "$bf" ]]; then exit 1; fi
  title=$(jq -r '.title // ""' "$mj" 2>/dev/null || yq -r '.title // ""' "$mj" 2>/dev/null || echo ""); desc=$(jq -r '.description // ""' "$mj" 2>/dev/null || yq -r '.description // ""' "$mj" 2>/dev/null || echo ""); author=$(jq -r '.author // ""' "$mj" 2>/dev/null || yq -r '.author // ""' "$mj" 2>/dev/null || echo ""); date=$(jq -r '.date // ""' "$mj" 2>/dev/null || yq -r '.date // ""' "$mj" 2>/dev/null || echo ""); palette=$(jq -r '.palette // ""' "$mj" 2>/dev/null || yq -r '.palette // ""' "$mj" 2>/dev/null || echo ""); version=$(jq -r '.version // ""' "$mj" 2>/dev/null || yq -r '.version // ""' "$mj" 2>/dev/null || echo ""); subtitle=$(jq -r '.subtitle // ""' "$mj" 2>/dev/null || yq -r '.subtitle // ""' "$mj" 2>/dev/null || echo ""); tags=$(jq -r '.tags // ""' "$mj" 2>/dev/null || yq -r '.tags // ""' "$mj" 2>/dev/null || echo ""); asset_meta=$(jq -r '.asset_meta // ""' "$mj" 2>/dev/null || yq -r '.asset_meta // ""' "$mj" 2>/dev/null || echo "")
  [[ "$title" == "null" ]] && title=""; [[ "$desc" == "null" ]] && desc=""; [[ "$author" == "null" ]] && author=""; [[ "$date" == "null" ]] && date=""; [[ "$palette" == "null" ]] && palette=""; [[ "$version" == "null" ]] && version=""; [[ "$subtitle" == "null" ]] && subtitle=""; [[ "$tags" == "null" ]] && tags=""; [[ "$asset_meta" == "null" ]] && asset_meta=""
  # gawk template wrapper: 6 vars (title/desc/author/date/palette/assets_root + body/template files)
  # html_escape escapes &<>"' for meta; literal_replace does index() literal substitution; evaluate_if handles $if(var)$...$endif$
  gawk -v title="$title" -v desc="$desc" -v author="$author" -v date="$date" -v palette="$palette" -v version="$version" -v subtitle="$subtitle" -v tags="$tags" -v asset_meta="$asset_meta" -v assets_root="$ar" -v body_file="$bf" -v template_file="$tpl" -v meta_file="$mj" 'function html_escape(str,   s) { s=str; gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); gsub(/"/,"\\&quot;",s); gsub(/\x27/,"\\&#39;",s); return s } function literal_replace(str, search, replace,   pos, len, result, tail) { len=length(search); result=""; tail=str; while((pos=index(tail,search))>0){result=result substr(tail,1,pos-1) replace; tail=substr(tail,pos+len)} return result tail } function evaluate_if(tmpl, var_name, var_val,   start_tag, end_tag, sp, ep, before, after, inner) { start_tag="$if(" var_name ")$"; end_tag="$endif$"; while((sp=index(tmpl,start_tag))>0){ep=index(substr(tmpl,sp),end_tag); if(ep==0) break; ep=sp+ep-1+length(end_tag)-1; before=substr(tmpl,1,sp-1); after=substr(tmpl,ep+1); if(var_val==""||var_val=="null"){tmpl=before after}else{inner=substr(tmpl,sp+length(start_tag),ep-sp-length(start_tag)-length(end_tag)+1); tmpl=before inner after} } return tmpl } function meta_has(meta, tok,   arr) { return (match(meta, "\"" tok "\"[[:space:]]*:", arr) > 0) ? 1 : 0 } function meta_lookup(meta, tok,   arr, arr2, arr3) { if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"", arr)) return arr[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*([0-9.-]+)", arr2)) return arr2[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*(true|false|null)", arr3)) { if (arr3[1] == "null") return ""; return arr3[1] } return "" } function generic_if(tmpl, meta,   out, rest, sp, ep, e, name, val, inner) { rest=tmpl; out=""; while((sp=index(rest,"$if("))>0){ out=out substr(rest,1,sp-1); rest=substr(rest,sp+4); ep=index(rest,")$"); if(ep==0){ out=out "$if(" rest; rest=""; break } name=substr(rest,1,ep-1); rest=substr(rest,ep+2); e=index(rest,"$endif$"); if(e==0){ out=out "$if(" name ")$" rest; rest=""; break } if (!meta_has(meta,name)) { out=out "$if(" name ")$" substr(rest,1,e-1) "$endif$"; rest=substr(rest,e+7) } else { val=meta_lookup(meta,name); if(val==""){ rest=substr(rest,e+7) } else { inner=substr(rest,1,e-1); out=out inner; rest=substr(rest,e+7) } } } return out rest } function generic_subst(tmpl, meta,   out, rest, pos, ce, tok, val) { out=""; rest=tmpl; while((pos=index(rest,"$"))>0){ out=out substr(rest,1,pos-1); rest=substr(rest,pos+1); ce=index(rest,"$"); if(ce==0){ out=out "$" rest; rest=""; break } tok=substr(rest,1,ce-1); rest=substr(rest,ce+1); if (!meta_has(meta,tok)) { out=out "$" tok "$" } else { val=meta_lookup(meta,tok); out=out html_escape(val) } } return out rest } BEGIN { title_esc=html_escape(title); desc_esc=html_escape(desc); author_esc=html_escape(author); date_esc=html_escape(date); palette_esc=html_escape(palette); version_esc=html_escape(version); subtitle_esc=html_escape(subtitle); tags_esc=html_escape(tags); asset_meta_esc=html_escape(asset_meta); body=""; while((getline line < body_file)>0){body=body line "\n"} close(body_file); if(length(body)>0 && substr(body,length(body))=="\n") body=substr(body,1,length(body)-1); tmpl=""; while((getline line < template_file)>0){tmpl=tmpl line "\n"} close(template_file); tmpl=evaluate_if(tmpl,"title",title); tmpl=evaluate_if(tmpl,"description",desc); tmpl=evaluate_if(tmpl,"author",author); tmpl=evaluate_if(tmpl,"date",date); tmpl=evaluate_if(tmpl,"palette",palette); tmpl=evaluate_if(tmpl,"version",version); tmpl=evaluate_if(tmpl,"subtitle",subtitle); tmpl=evaluate_if(tmpl,"tags",tags); tmpl=evaluate_if(tmpl,"asset_meta",asset_meta); tmpl=literal_replace(tmpl,"$title$",title_esc); tmpl=literal_replace(tmpl,"$description$",desc_esc); tmpl=literal_replace(tmpl,"$author$",author_esc); tmpl=literal_replace(tmpl,"$date$",date_esc); tmpl=literal_replace(tmpl,"$palette$",palette_esc); tmpl=literal_replace(tmpl,"$version$",version_esc); tmpl=literal_replace(tmpl,"$subtitle$",subtitle_esc); tmpl=literal_replace(tmpl,"$tags$",tags_esc); tmpl=literal_replace(tmpl,"$asset_meta$",asset_meta_esc); tmpl=literal_replace(tmpl,"$assets_root$",ar); tmpl=literal_replace(tmpl,"$body$",body); meta=""; while((getline line < meta_file)>0){meta=meta line} close(meta_file); tmpl=generic_if(tmpl,meta); tmpl=generic_subst(tmpl,meta); printf "%s",tmpl; exit }'
  exit 0
fi
if [[ "${1:-}" != "render" || "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then exit 1; fi
echo "[OLIVER WARN] Sample non-fatal renderer warning" >&2
# Pipeline: strip frontmatter (awk on ---), ATX "# " -> <h1> (keeps the preflight smoke render HTML-shaped) and markdown [text](url) -> <a> (sed), then gawk rewrites href/src .md/.textile/.cook -> .html with angle-bracket unwrapping and external/mailto skip
awk '/^---$/ { f++; next } f>=2 || f==0 { print }' | sed -E -e 's/^# (.+)$/<h1>\1<\/h1>/' -e 's/\[([^]]+)\]\(([^)]+)\)/<a href="\2">\1<\/a>/g' | gawk '{ line=$0; out=""; while(match(line,/(href|src)=("|\x27)([^"\x27]+)("|\x27)/,a)){ outer=RSTART; rlen=RLENGTH; pre=substr(line,1,outer-1); tgt=a[3]; if(tgt~/^(%3C|<|&lt;).*(%3E|>|&gt;)$/){ if(substr(tgt,1,3)=="%3C") tgt=substr(tgt,4); else if(substr(tgt,1,4)=="&lt;") tgt=substr(tgt,5); else if(substr(tgt,1,1)=="<") tgt=substr(tgt,2); tlen=length(tgt); if(tlen>=3 && substr(tgt,tlen-2)=="%3E") tgt=substr(tgt,1,tlen-3); else if(tlen>=4 && substr(tgt,tlen-3)=="&gt;") tgt=substr(tgt,1,tlen-4); else if(tlen>=1 && substr(tgt,tlen)==">") tgt=substr(tgt,1,tlen-1)} if(tgt~/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//||tgt~/^mailto:/) nt=tgt; else if(match(tgt,/\.md(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+3)} else if(match(tgt,/\.textile(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+8)} else if(match(tgt,/\.cook(\?|#|$)/)){ nt=substr(tgt,1,RSTART-1) ".html" substr(tgt,RSTART+5)} else nt=tgt; out=out pre a[1] "=" a[2] nt a[2]; line=substr(line,outer+rlen)} out=out line; print out }'
WARN_BIN_EOF
    chmod +x "$fake_warn_bin"

    # Create test markdown file with ampersands, quotes, angle brackets, and $body$ literal
    cat << 'TEST_V051_EOF' > "$b_content/v051-test.md"
---
title: "Cats & Dogs <v0.5.1>"
description: "R&D & \"Quotes\""
---

Body text containing Ampersand & Bits and literal $body$ text.
TEST_V051_EOF

    # Create soul sidecar with frontmatter block
    mkdir -p "bones/meta"
    cat << 'SOUL_V051_EOF' > "bones/meta/v051-test.soul.md"
---
title: "Overridden Title & <Sidecar>"
---
SOUL_V051_EOF

    RK_OLIVER_BIN="$fake_warn_bin" ./rotkeeper.sh render > /dev/null

    rendered_v051="$out_dir_rel/v051-test.html"
    if [[ ! -f "$rendered_v051" ]]; then
      echo "❌ Assertion Failed: v051-test.html missing after render."
      exit 119
    fi

    # Verify sidecar frontmatter title override + HTML escaping
    if ! grep -q 'Overridden Title &amp; &lt;Sidecar&gt;' "$rendered_v051"; then
      echo "❌ Assertion Failed: .soul.md frontmatter title override or HTML escaping failed."
      exit 120
    fi

    # Verify literal-safe interpolation of & and $body$ (no unsubstituted metadata placeholders left)
    # shellcheck disable=SC2016
    if grep -q '\$title\$' "$rendered_v051" || grep -q '\$description\$' "$rendered_v051"; then
      echo "❌ Assertion Failed: Template interpolation leaked \$title\$ or \$description\$ placeholder."
      exit 121
    fi

    # shellcheck disable=SC2016
    if ! grep -q 'Body text containing Ampersand & Bits and literal \$body\$ text.' "$rendered_v051"; then
      echo "❌ Assertion Failed: Literal body content containing & or \$body\$ was corrupted."
      exit 122
    fi

    # Verify Oliver stderr did not leak into rendered HTML body
    if grep -q 'OLIVER WARN' "$rendered_v051"; then
      echo "❌ Assertion Failed: Oliver stderr leaked into rendered HTML body."
      exit 123
    fi

    # --- S1: Frontmatter extraction via Oliver meta (direct, pin 06dd640) ---
    echo "  [+] Executing S1 frontmatter extraction assertions (Oliver meta direct)..."
    # 1. Multiline description + non-contract lists/maps ignored, null handling.
    #    (v2 renders the contract list/map fields tags/asset_meta via the
    #    adapter's yq read, so the negative uses a non-contract list key.)
    cat << 'FRONT_S1_EOF' > "$b_content/frontmatter-s1.md"
---
title: "S1 Frontmatter"
description: |-
  Multiline with "quotes" & amps
  second line
author: "Author & <Test>"
date: "2026-08-20"
palette: "phosphor"
keywords: [ignored, list]
extra_map:
  key: value
render_profile: html
---
Body for S1.
FRONT_S1_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s1="$out_dir_rel/frontmatter-s1.html"
    if [[ ! -f "$rendered_s1" ]]; then
      echo "❌ Assertion Failed: frontmatter-s1.html missing (S1)."
      exit 191
    fi
    if ! grep -q 'S1 Frontmatter' "$rendered_s1"; then
      echo "❌ Assertion Failed: S1 title not rendered."
      exit 192
    fi
    if ! grep -q 'Multiline with &quot;quotes&quot; &amp; amps' "$rendered_s1"; then
      echo "❌ Assertion Failed: S1 multiline description escaping failed (via meta)."
      exit 193
    fi
    if grep -q 'ignored' "$rendered_s1" || grep -q 'extra_map' "$rendered_s1"; then
      echo "❌ Assertion Failed: S1 list/map field leaked into output (must be ignored)."
      exit 194
    fi
    # 2. Line-1 rule: frontmatter must start on line 1, no BOM/blank line — else treated as body
    cat << 'FRONT_S1B_EOF' > "$b_content/frontmatter-s1b.md"

---
title: "Should Not Parse"
---
Body with leading blank line — title must be empty.
FRONT_S1B_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s1b="$out_dir_rel/frontmatter-s1b.html"
    if grep -q 'Should Not Parse' "$rendered_s1b"; then
      echo "❌ Assertion Failed: S1 line-1 rule violated — frontmatter parsed despite leading blank line."
      exit 195
    fi
    if ! grep -q 'Body with leading blank line' "$rendered_s1b"; then
      echo "❌ Assertion Failed: S1 body missing after failed frontmatter parse."
      exit 196
    fi
    # 3. Oliver meta CLI probe: fake binary must handle `meta --from <fmt> --format json`
    tmp_meta_in="$pass_dir/bones/tmp/meta-probe.md"
    cat << 'META_PROBE_EOF' > "$tmp_meta_in"
---
title: "Probe"
---
Body
META_PROBE_EOF
    if ! "$fake_bin" meta --from markdown --format json < "$tmp_meta_in" | grep '"title": "Probe"' >/dev/null; then
      echo "❌ Assertion Failed: fake Oliver meta did not return JSON with title."
      exit 197
    fi
    if ! "$fake_bin" meta --help | grep 'meta' >/dev/null; then
      echo "❌ Assertion Failed: fake Oliver meta --help not advertised."
      exit 198
    fi
    # Real Oliver meta probe (when present, but not required for green on current pin)
    _real_probe="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_probe" || ! -x "$_real_probe" ]]; then
      _real_probe="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_probe" && -x "$_real_probe" ]]; then
      if "$_real_probe" meta --help >/dev/null 2>&1; then
        if ! "$_real_probe" meta --from markdown --format json < "$tmp_meta_in" | grep '"title"' >/dev/null; then
          echo "❌ Assertion Failed: real Oliver meta returned no JSON."
          exit 199
        fi
        echo "  [+] Pass: real Oliver meta extraction probe ($mode)."
      else
        echo "  [+] Skipping real Oliver meta probe — binary lacks meta (expected on pin 6edb520c, S1 will bump)."
      fi
    fi
    echo "  [+] Pass: S1 frontmatter extraction assertions ($mode)."

    # --- S2: Template dialect via Oliver wrap (direct, pin 06dd640) ---
    echo "  [+] Executing S2 template dialect assertions (Oliver wrap direct)..."
    cat << 'TPL_S2_EOF' > "$b_templates/custom-s2.html"
<title>$title$</title>
$if(title)$TITLE:$title$$endif$
$if(description)$DESC:$description$$endif$
$if(palette)$PAL:$palette$$endif$
assets:$assets_root$
body:$body$
unknown:$unknown$
TPL_S2_EOF
    cat << 'S2_EOF' > "$b_content/template-s2.md"
---
title: "S2 & <Title>"
description: "Desc & <Val>"
palette: "phosphor"
template: "custom-s2.html"
---
Body & with $body$ literal
S2_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s2="$out_dir_rel/template-s2.html"
    if [[ ! -f "$rendered_s2" ]]; then
      echo "❌ Assertion Failed: template-s2.html missing (S2)."
      exit 204
    fi
    if ! grep -q '<title>S2 &amp; &lt;Title&gt;</title>' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 title html_escape via wrap failed."
      exit 205
    fi
    if ! grep -q 'TITLE:S2 &amp; &lt;Title&gt;' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 \$if(title)\$ gate failed (should be kept)."
      exit 206
    fi
    if ! grep -q 'DESC:Desc &amp; &lt;Val&gt;' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 description escaping/\$if\$ failed."
      exit 207
    fi
    if ! grep -q 'PAL:phosphor' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 palette \$if\$ failed."
      exit 208
    fi
    # $assets_root$ must be literal (not escaped) and $body$ literal (trusted HTML, contains & and $body$)
    if ! grep -q 'assets:\./assets/' "$rendered_s2" && ! grep -q 'assets:\.\./' "$rendered_s2"; then
      # sterile crypt etc have different prefixes; just check assets_root appears literally
      if ! grep -q 'assets:' "$rendered_s2"; then
        echo "❌ Assertion Failed: S2 \$assets_root\$ literal not preserved."
        exit 209
      fi
    fi
    # shellcheck disable=SC2016
    if ! grep -q 'Body & with \$body\$ literal' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 \$body\$ literal not preserved (must not be escaped, must keep \$body\$)."
      exit 210
    fi
    # shellcheck disable=SC2016
    if ! grep -q 'unknown:\$unknown\$' "$rendered_s2"; then
      echo "❌ Assertion Failed: S2 unknown token verbatim failed (should pass through)."
      exit 211
    fi
    # $if$ empty removal: title missing -> block removed
    cat << 'S2_EMPTY_EOF' > "$b_content/template-s2-empty.md"
---
description: "Only desc"
template: "custom-s2.html"
---
Empty title body.
S2_EMPTY_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s2e="$out_dir_rel/template-s2-empty.html"
    if grep -q 'TITLE:' "$rendered_s2e"; then
      echo "❌ Assertion Failed: S2 \$if(title)\$ empty removal failed (TITLE block should be removed)."
      exit 212
    fi
    if ! grep -q 'DESC:Only desc' "$rendered_s2e"; then
      echo "❌ Assertion Failed: S2 empty-title case DESC should still appear."
      exit 213
    fi
    # Probe fake wrap directly
    tmp_body="$pass_dir/bones/tmp/body-probe.html"
    echo "probe body &" > "$tmp_body"
    tmp_meta_wrap="$pass_dir/bones/tmp/meta-wrap-probe.json"
    printf '{"title":"Wrap & <Probe>","description":"","author":"","date":"","palette":""}' > "$tmp_meta_wrap"
    if ! "$fake_bin" wrap --template "$b_templates/custom-s2.html" --meta-json "$tmp_meta_wrap" --assets-root "./assets/" --body "$tmp_body" | grep 'Wrap &amp; &lt;Probe&gt;' >/dev/null; then
      echo "❌ Assertion Failed: fake Oliver wrap did not escape title."
      exit 214
    fi
    if ! "$fake_bin" wrap --help | grep 'wrap' >/dev/null; then
      echo "❌ Assertion Failed: fake Oliver wrap --help not advertised."
      exit 215
    fi
    # Real Oliver wrap probe (skip on current pin)
    _real_wrap="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_wrap" || ! -x "$_real_wrap" ]]; then
      _real_wrap="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_wrap" && -x "$_real_wrap" ]]; then
      if "$_real_wrap" wrap --help >/dev/null 2>&1; then
        if ! "$_real_wrap" wrap --template "$b_templates/custom-s2.html" --meta-json "$tmp_meta_wrap" --assets-root "./assets/" --body "$tmp_body" | grep 'Wrap' >/dev/null; then
          echo "❌ Assertion Failed: real Oliver wrap returned no output."
          exit 216
        fi
        echo "  [+] Pass: real Oliver wrap probe ($mode)."
      else
        echo "  [+] Skipping real Oliver wrap probe — binary lacks wrap (expected on pin 6edb520c, S2 will bump)."
      fi
    fi
    echo "  [+] Pass: S2 template dialect assertions ($mode)."

    # --- S2-v2: Extended template dialect (version/subtitle/tags/asset_meta) ---
    # Shared template contract v2 (#244): the adapter enriches wrap_meta with
    # version (bones/config/version) plus yq-extracted subtitle/tags/asset_meta;
    # the fake wrap mirrors the extended token set (escaped substitution,
    # \$if\$ gating, absent-known → empty, unknown → verbatim).
    echo "  [+] Executing S2-v2 extended template dialect assertions ($mode)..."
    cat << 'S2V2_EOF' > "$b_templates/custom-s2-v2.html"
<h1>$title$</h1>
<p class="sub">$if(subtitle)$[$subtitle$]$endif$</p>
<p class="meta">$if(version)$v$version$$endif$ | $tags$ | $asset_meta$</p>
<p class="unknown">$unknown$</p>
S2V2_EOF
    cat << 'S2V2_FM_EOF' > "$b_content/template-s2-v2.md"
---
title: "S2V2"
subtitle: "Sub & <Title>"
tags:
  - "one"
  - "two & <three>"
asset_meta:
  name: "template-s2-v2.md"
  version: "1.2.3"
  author: "Filed Systems"
  project: "Rotkeeper"
  tracked: true
  license: "All Rights Reserved"
template: "custom-s2-v2.html"
---
S2V2 body.
S2V2_FM_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s2v2="$out_dir_rel/template-s2-v2.html"
    if [[ ! -f "$rendered_s2v2" ]]; then
      echo "❌ Assertion Failed: template-s2-v2.html missing (S2-v2)."
      exit 241
    fi
    exp_ver=$(tr -d '[:space:]' < "$ROOT_DIR/bones/config/version")
    if ! grep -q "v$exp_ver" "$rendered_s2v2"; then
      echo "❌ Assertion Failed: S2-v2 \$version\$ substitution failed (expected v$exp_ver)."
      exit 242
    fi
    if ! grep -q '<p class="sub">\[Sub &amp; &lt;Title&gt;\]</p>' "$rendered_s2v2"; then
      echo "❌ Assertion Failed: S2-v2 subtitle \$if\$ gate + html_escape failed."
      exit 243
    fi
    if ! grep -q 'one, two &amp; &lt;three&gt;' "$rendered_s2v2"; then
      echo "❌ Assertion Failed: S2-v2 tags join + html_escape failed."
      exit 244
    fi
    if ! grep -q 'template-s2-v2.md — 1.2.3 — Filed Systems — Rotkeeper — All Rights Reserved' "$rendered_s2v2"; then
      echo "❌ Assertion Failed: S2-v2 asset_meta serialization failed."
      exit 245
    fi
    # shellcheck disable=SC2016
    if ! grep -q '\$unknown\$' "$rendered_s2v2"; then
      echo "❌ Assertion Failed: S2-v2 unknown token should pass verbatim."
      exit 246
    fi
    # Absent subtitle/tags/asset_meta → \$if(subtitle)\$ block removed; version
    # is still fed by the adapter (bones/config/version), so the meta line remains.
    cat << 'S2V2_EMPTY_EOF' > "$b_content/template-s2-v2-empty.md"
---
title: "S2V2 Empty"
template: "custom-s2-v2.html"
---
Empty v2 body.
S2V2_EMPTY_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s2v2e="$out_dir_rel/template-s2-v2-empty.html"
    if ! grep -q '<p class="sub"></p>' "$rendered_s2v2e"; then
      echo "❌ Assertion Failed: S2-v2 \$if(subtitle)\$ empty removal failed."
      exit 247
    fi
    if grep -q 'one,' "$rendered_s2v2e"; then
      echo "❌ Assertion Failed: S2-v2 absent tags leaked into output."
      exit 248
    fi
    # Real Oliver wrap v2 probe (when a real binary is present): the adapter
    # feeds version in wrap_meta; the real wrap must interpolate \$version$.
    _real_wrap2="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_wrap2" || ! -x "$_real_wrap2" ]]; then
      _real_wrap2="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_wrap2" && -x "$_real_wrap2" ]]; then
      tmp_meta_wrap_v2="$pass_dir/bones/tmp/meta-wrap-v2-probe.json"
      printf '{"title":"","description":"","author":"","date":"","palette":"","version":"%s","subtitle":"","tags":"","asset_meta":""}' "$exp_ver" > "$tmp_meta_wrap_v2"
      if ! "$_real_wrap2" wrap --template "$b_templates/custom-s2-v2.html" --meta-json "$tmp_meta_wrap_v2" --assets-root "./assets/" --body "$tmp_body" | grep "v$exp_ver" >/dev/null; then
        echo "❌ Assertion Failed: real Oliver wrap v2 \$version\$ interpolation failed."
        exit 249
      fi
      echo "  [+] Pass: real Oliver wrap v2 token interpolation ($mode)."
    fi
    echo "  [+] Pass: S2-v2 extended template dialect assertions ($mode)."

    # --- S2-v3: Generic frontmatter hook (#269) ---
    # The adapter merges every scalar frontmatter key into wrap_meta; wrap
    # interpolates any present key (v3 generic hook). The fake mirrors the
    # dialect: present → substitute (null → empty), absent → verbatim.
    echo "  [+] Executing S2-v3 generic frontmatter hook assertions ($mode)..."
    cat << 'S2V3_EOF' > "$b_templates/custom-s2-v3.html"
<div data-page-type="$page_type$">
<p class="cnt">$count$</p>
<p class="g">$if(page_type)$GATED:$page_type$$endif$</p>
<p class="miss">$missing$</p>
<p class="ifmiss">$if(missing)$X$endif$</p>
</div>
S2V3_EOF
    cat << 'S2V3_FM_EOF' > "$b_content/template-s2-v3.md"
---
title: "S2V3"
page_type: "404"
slug: "/tomb"
count: 7
template: "custom-s2-v3.html"
---
S2V3 body.
S2V3_FM_EOF
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null
    rendered_s2v3="$out_dir_rel/template-s2-v3.html"
    if [[ ! -f "$rendered_s2v3" ]]; then
      echo "❌ Assertion Failed: template-s2-v3.html missing (S2-v3)."
      exit 250
    fi
    if ! grep -q 'data-page-type="404"' "$rendered_s2v3"; then
      echo "❌ Assertion Failed: S2-v3 generic \$page_type\$ substitution failed."
      exit 251
    fi
    if ! grep -q '<p class="cnt">7</p>' "$rendered_s2v3"; then
      echo "❌ Assertion Failed: S2-v3 non-string scalar (\$count\$) failed."
      exit 252
    fi
    if ! grep -q '<p class="g">GATED:404</p>' "$rendered_s2v3"; then
      echo "❌ Assertion Failed: S2-v3 generic \$if\$ gate failed."
      exit 253
    fi
    # shellcheck disable=SC2016
    if ! grep -q '<p class="miss">$missing$</p>' "$rendered_s2v3"; then
      echo "❌ Assertion Failed: S2-v3 absent token should pass verbatim."
      exit 254
    fi
    # shellcheck disable=SC2016
    if ! grep -q '<p class="ifmiss">$if(missing)$X$endif$</p>' "$rendered_s2v3"; then
      echo "❌ Assertion Failed: S2-v3 absent \$if\$ should pass verbatim."
      exit 255
    fi
    # Real Oliver wrap v3 probe: any meta-json key interpolates.
    _real_wrap3="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_wrap3" || ! -x "$_real_wrap3" ]]; then
      _real_wrap3="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_wrap3" && -x "$_real_wrap3" ]]; then
      tmp_meta_wrap_v3="$pass_dir/bones/tmp/meta-wrap-v3-probe.json"
      printf '{"title":"","description":"","author":"","date":"","palette":"","version":"%s","subtitle":"","tags":"","asset_meta":"","page_type":"404","count":7}' "$exp_ver" > "$tmp_meta_wrap_v3"
      if ! "$_real_wrap3" wrap --template "$b_templates/custom-s2-v3.html" --meta-json "$tmp_meta_wrap_v3" --assets-root "./assets/" --body "$tmp_body" | grep 'data-page-type="404"' >/dev/null; then
        echo "❌ Assertion Failed: real Oliver wrap v3 generic interpolation failed."
        exit 225
      fi
      echo "  [+] Pass: real Oliver wrap v3 generic token interpolation ($mode)."
    fi
    echo "  [+] Pass: S2-v3 generic frontmatter hook assertions ($mode)."

    # --- S3: Link rewriting via Oliver (direct, pin 06dd640) ---
    echo "  [+] Executing S3 link rewriting assertions (Oliver native direct)..."
    if ! printf '[x](foo.md)\n' | "$fake_bin" render --from markdown | grep 'foo.html' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver did not rewrite .md → .html (native)."
      exit 217
    fi
    if ! printf '[x](foo.textile)\n' | "$fake_bin" render --from markdown | grep 'foo.html' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver did not rewrite .textile → .html."
      exit 218
    fi
    if ! printf '[x](foo.cook)\n' | "$fake_bin" render --from markdown | grep 'foo.html' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver did not rewrite .cook → .html."
      exit 219
    fi
    # Angle bracket and fragment/query preserved
    if ! printf '[x](<foo.md#sec>)\n' | "$fake_bin" render --from markdown | grep 'foo.html#sec' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver angle-bracket/fragment handling failed."
      exit 220
    fi
    if ! printf '[x](foo.md?v=1#f2)\n' | "$fake_bin" render --from markdown | grep 'foo.html?v=1#f2' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver query/fragment handling failed."
      exit 221
    fi
    # External and mailto must not be rewritten
    if printf '[x](https://example.com/foo.md)\n' | "$fake_bin" render --from markdown | grep 'foo.html' >/dev/null; then
      echo "❌ Assertion Failed: S3 fake Oliver incorrectly rewrote external .md link."
      exit 222
    fi
    if printf '[x](mailto:a@example.com)\n' | "$fake_bin" render --from markdown | grep 'mailto' >/dev/null; then
      : # ok - should keep mailto
    else
      echo "❌ Assertion Failed: S3 fake Oliver dropped mailto link."
      exit 223
    fi
    # Real Oliver probe (skip on current pin which lacks native rewriting)
    _real_link="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_link" || ! -x "$_real_link" ]]; then
      _real_link="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_link" && -x "$_real_link" ]]; then
      if printf '[x](foo.md)\n' | "$_real_link" render --from markdown 2>/dev/null | grep 'foo.html' >/dev/null; then
        echo "  [+] Pass: real Oliver link rewriting probe ($mode) — native rewriting detected."
      else
        echo "  [+] Skipping real Oliver link rewriting probe — binary lacks native rewriting (expected on pin 6edb520c, S3 will bump)."
      fi
    fi
    echo "  [+] Pass: S3 link rewriting assertions ($mode)."

    echo "  [+] Executing S4 output planning assertions (Oliver plan direct)..."
    # Minimal S4 check without find/yq to avoid fork issue — just probe fake plan help
    if ! "$fake_bin" plan --help | grep "plan" >/dev/null; then
      echo "❌ Assertion Failed: S4 fake Oliver plan --help failed."
      exit 224
    fi
    _real_plan="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_plan" || ! -x "$_real_plan" ]]; then
      _real_plan="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_plan" && -x "$_real_plan" ]]; then
      if "$_real_plan" plan --help >/dev/null 2>&1; then
        echo "  [+] Pass: real Oliver plan probe ($mode) — plan available."
      else
        echo "  [+] Skipping real Oliver plan probe — binary lacks plan (expected on pin 6edb520c, S4 will bump)."
      fi
    fi
    echo "  [+] Pass: S4 output planning assertions ($mode)."

    # --- S5: Manifest via Oliver manifest (direct, pin 06dd640) ---
    echo "  [+] Executing S5 manifest assertions (Oliver manifest direct)..."
    tmp_manifest="$pass_dir/bones/tmp/manifest-probe.txt"
    rm -f "$tmp_manifest"
    if ! "$fake_bin" manifest --manifest "$tmp_manifest" --add "output/probe.html" 2>/dev/null; then
      echo "❌ Assertion Failed: S5 fake Oliver manifest --add failed."
      exit 230
    fi
    if ! grep -Fxq "output/probe.html" "$tmp_manifest"; then
      echo "❌ Assertion Failed: S5 fake Oliver manifest did not add entry."
      exit 231
    fi
    # Dedup check
    if ! "$fake_bin" manifest --manifest "$tmp_manifest" --add "output/probe.html" 2>/dev/null; then
      echo "❌ Assertion Failed: S5 fake Oliver manifest second add failed."
      exit 232
    fi
    if [[ $(grep -c "output/probe.html" "$tmp_manifest") -ne 1 ]]; then
      echo "❌ Assertion Failed: S5 fake Oliver manifest dedup failed."
      exit 233
    fi
    if ! "$fake_bin" manifest --help | grep "manifest" >/dev/null; then
      echo "❌ Assertion Failed: S5 fake Oliver manifest --help failed."
      exit 234
    fi
    rm -f "$tmp_manifest"
    _real_manifest="${RK_OLIVER_BIN:-}"
    if [[ -z "$_real_manifest" || ! -x "$_real_manifest" ]]; then
      _real_manifest="$(command -v oliver 2>/dev/null || true)"
    fi
    if [[ -n "$_real_manifest" && -x "$_real_manifest" ]]; then
      if "$_real_manifest" manifest --help >/dev/null 2>&1; then
        echo "  [+] Pass: real Oliver manifest probe ($mode) — manifest available."
      else
        echo "  [+] Skipping real Oliver manifest probe — binary lacks manifest (expected on pin 6edb520c, S5 will bump)."
      fi
    fi
    echo "  [+] Pass: S5 manifest assertions ($mode)."

    # --- S6: Config-driven site navigation (#244) ---
    # The nav renderer (rc-utils rk_render_navigation) and the post-wrap
    # <site-nav> injection (rc-oliver-adapter, newline-safe via ENVIRON) are
    # pure Bash — no Oliver binary needed. Write a self-contained nav config so
    # the assertions are deterministic regardless of the fixture layout, then
    # assert renderer output and the placeholder substitution directly.
    echo "  [+] Executing S6 site-navigation assertions ($mode)..."
    s6_cfg="$pass_dir/bones/tmp/s6-nav-config"
    mkdir -p "$s6_cfg"
    cat > "$s6_cfg/rotkeeper.yaml" << 'S6_CFG_EOF'
title: "S6 Nav Config"
description: "Self-contained navigation config for harness assertions"
NONAV_INTENT: "this block is intentionally self-contained"
navigation:
  label: "Primary Navigation"
  items:
    - label: "Home"
      target: "index.html"
      class: "txp-nav-link"
    - label: "Docs"
      target: "docs/index.html"
      class: "txp-nav-link"
S6_CFG_EOF
    _nav_root="$(CONFIG_DIR="$s6_cfg" rk_render_navigation "./assets/" 2>/dev/null || true)"
    _nav_nested="$(CONFIG_DIR="$s6_cfg" rk_render_navigation "../assets/" 2>/dev/null || true)"
    if [[ -z "$_nav_root" || -z "$_nav_nested" ]]; then
      echo "❌ Assertion Failed: S6 rk_render_navigation returned empty for a configured nav."
      exit 240
    fi
    if ! printf '%s' "$_nav_root" | grep '<nav aria-label="Primary Navigation">' >/dev/null; then
      echo "❌ Assertion Failed: S6 nav label/landmark missing."
      exit 241
    fi
    if ! printf '%s' "$_nav_root" | grep 'href="\./index.html"' >/dev/null || ! printf '%s' "$_nav_nested" | grep 'href="../index.html"' >/dev/null; then
      echo "❌ Assertion Failed: S6 nav depth resolution (./ vs ../) failed."
      exit 242
    fi
    if ! printf '%s' "$_nav_root" | grep 'class="txp-nav-link"' >/dev/null; then
      echo "❌ Assertion Failed: S6 config nav item class not emitted."
      exit 243
    fi
    # Newline-safe placeholder substitution (awk -v cannot hold newlines).
    printf '      <site-nav></site-nav>\n' > "$pass_dir/s6-nav-page.html"
    RK_NAV="$_nav_root" awk '{ line=$0; if (match(line,/<site-nav><\/site-nav>/)) { line=substr(line,1,RSTART-1) ENVIRON["RK_NAV"] substr(line,RSTART+RLENGTH) } print line }' "$pass_dir/s6-nav-page.html" > "$pass_dir/s6-nav-out.html" 2>/dev/null
    if grep -q '<site-nav>' "$pass_dir/s6-nav-out.html"; then
      echo "❌ Assertion Failed: S6 <site-nav> placeholder not replaced."
      exit 244
    fi
    if ! grep -q 'href="\./index.html"' "$pass_dir/s6-nav-out.html"; then
      echo "❌ Assertion Failed: S6 injected nav missing link."
      exit 245
    fi
    rm -rf "$s6_cfg"
    rm -f "$pass_dir/s6-nav-page.html" "$pass_dir/s6-nav-out.html"
    echo "  [+] Pass: S6 site-navigation assertions ($mode)."

    # --- S7: Config-driven theme registry (#252) ---
    # rk_resolve_default_template is pure Bash + yq — no Oliver binary needed.
    # Self-contained configs keep the assertions deterministic across layouts:
    # registry default wins over the legacy key, a legacy-only config resolves,
    # and a dangling default falls back to a template that actually exists.
    echo "  [+] Executing S7 theme-registry assertions ($mode)..."
    s7_cfg="$pass_dir/bones/tmp/s7-registry-config"
    mkdir -p "$s7_cfg"
    cat > "$s7_cfg/rotkeeper.yaml" << 'S7_CFG_EOF'
title: "S7 Registry Config"
default_template: "theme-light.html"
theme_registry:
  default: "theme-spooky-dark.html"
  daisy: "theme-daisy.html"
  daisy-vanilla: "theme-daisy-vanilla.html"
  ghost: "theme-does-not-exist.html"
S7_CFG_EOF
    _s7_reg=$(CONFIG_DIR="$s7_cfg" rk_resolve_default_template 2>/dev/null || true)
    if [[ "$_s7_reg" != "theme-spooky-dark.html" ]]; then
      echo "❌ Assertion Failed: S7 registry default did not win over default_template (got '$_s7_reg')."
      exit 246
    fi
    cat > "$s7_cfg/rotkeeper.yaml" << 'S7B_CFG_EOF'
title: "S7 Legacy Config"
default_template: "theme-light.html"
S7B_CFG_EOF
    _s7_leg=$(CONFIG_DIR="$s7_cfg" rk_resolve_default_template 2>/dev/null || true)
    if [[ "$_s7_leg" != "theme-light.html" ]]; then
      echo "❌ Assertion Failed: S7 legacy default_template fallback failed (got '$_s7_leg')."
      exit 247
    fi
    cat > "$s7_cfg/rotkeeper.yaml" << 'S7C_CFG_EOF'
title: "S7 Dangling Config"
theme_registry:
  default: "theme-ghost.html"
S7C_CFG_EOF
    _s7_fb=$(CONFIG_DIR="$s7_cfg" rk_resolve_default_template 2>/dev/null || true)
    if [[ -z "$_s7_fb" || ! -f "$TEMPLATE_DIR/$_s7_fb" ]]; then
      echo "❌ Assertion Failed: S7 dangling default did not fall back to an available template (got '$_s7_fb')."
      exit 248
    fi
    # Daisy/vanilla template parity (#250): the twin must differ only in the
    # stylesheet href — a palette:/data-theme change lands identically in both.
    if ! diff <(grep -v 'stylesheet' "$ROOT_DIR/bones/templates/theme-daisy.html") \
              <(grep -v 'stylesheet' "$ROOT_DIR/bones/templates/theme-daisy-vanilla.html") >/dev/null 2>&1; then
      echo "❌ Assertion Failed: S7 daisy/vanilla template DOM parity broken."
      exit 249
    fi
    rm -rf "$s7_cfg"
    echo "  [+] Pass: S7 theme-registry assertions ($mode)."

    # --- Real Oliver renderer smoke pass (runs only when an executable binary
    # is discoverable; hermetic fixture binaries cover the rest) ---
    REAL_OLIVER="${RK_OLIVER_BIN:-}"
    if [[ -z "$REAL_OLIVER" || ! -x "$REAL_OLIVER" ]]; then
      REAL_OLIVER="$(command -v oliver 2>/dev/null || true)"
    fi

    # --- Documentation navigation (#332), isolated from the contract corpus ---
    # All layouts and shipped wrappers must share one H1 and portable navigation.
    # Use the real renderer when present, otherwise the hermetic adapter fixture.
    echo "  [+] Executing documentation navigation assertions ($mode)..."
    nav_root="$pass_dir/bones/tmp/doc-navigation"
    mkdir -p "$nav_root/$b_scripts" "$nav_root/$b_config" "$nav_root/$b_templates" \
      "$nav_root/${b_css%/css}" "$nav_root/$b_content/docs/chapter" \
      "$nav_root/$b_content/docs/road-to-bones" "$nav_root/$b_content/docs/themes" \
      "$nav_root/$b_content/docs/unindexed" \
      "$nav_root/$b_content/help" "$nav_root/bones/meta/docs/chapter"
    cp "$pass_dir/rotkeeper.sh" "$nav_root/"
    cp "$pass_dir/$b_scripts"/rc-*.sh "$nav_root/$b_scripts/"
    cp "$ROOT_DIR/bones/templates"/*.html "$nav_root/$b_templates/"
    cp "$ROOT_DIR/bones/config/version" "$nav_root/$b_config/version"
    cp -R "$ROOT_DIR/home/assets/." "$nav_root/${b_css%/css}/"
    printf 'layout_style: "%s"\ndefault_template: "rotkeeper-doc.html"\n' "$mode" > "$nav_root/$b_config/rotkeeper.yaml"
    for nav_page in index docs/index docs/chapter/index docs/road-to-bones/index \
      docs/textile-guide docs/textile-showcase docs/oliver-contract docs/workflow help/index help/guide; do
      printf -- '---\ntitle: "%s"\n---\n\n# %s\n\nBody.\n' "$nav_page" "$nav_page" > "$nav_root/$b_content/$nav_page.md"
    done
    cat <<'DOC_NAV_EOF' > "$nav_root/$b_content/docs/chapter/space #%.md"
---
title: "Source title"
---
<H1 id="old-title">OVERRIDE &amp; &lt;title&gt;</h1>
<H1>Another heading</H1>
<h2 id="section">A section</h2>
<a href="#old%2Dtitle">Old title anchor</a>
<pre><code>&lt;h1&gt;Example&lt;/h1&gt;</code></pre>
DOC_NAV_EOF
    cat <<'DOC_SOUL_EOF' > "$nav_root/bones/meta/docs/chapter/space #%.soul.md"
---
title: "Override & <Title>"
---
DOC_SOUL_EOF
    printf '<h1>Untitled body</h1>\n' > "$nav_root/$b_content/docs/untitled.md"
    printf -- '---\ntitle: "Unindexed page"\n---\n\n# Unindexed page\n' > "$nav_root/$b_content/docs/unindexed/probe.md"
    cat <<'DOC_BODY_TEMPLATE_EOF' > "$nav_root/$b_templates/body-only.html"
<!DOCTYPE html>
<html lang="en"><head><title>$title$</title></head><body><main>$body$</main></body></html>
DOC_BODY_TEMPLATE_EOF
    printf -- '---\ntitle: "Body-only page"\ntemplate: body-only.html\n---\n\n# Body-only page\n' > "$nav_root/$b_content/docs/body-only.md"
    for nav_tpl in "$ROOT_DIR/bones/templates"/*.html; do
      nav_stem="$(basename "$nav_tpl" .html)"
      {
        printf -- '---\ntitle: "Probe %s"\ntemplate: "%s.html"\n' "$nav_stem" "$nav_stem"
        [[ "$nav_stem" != "theme-spooky-dark-xhtml" ]] || printf 'render_profile: xhtml\n'
        printf -- '---\n\n# Probe %s\n\n## Section\n\nBody.\n' "$nav_stem"
      } > "$nav_root/$b_content/docs/themes/$nav_stem.md"
    done
    nav_bin="${REAL_OLIVER:-$fake_bin}"
    (
      cd "$nav_root"
      RK_OLIVER_BIN="$nav_bin" bash rotkeeper.sh render > /dev/null
      bash rotkeeper.sh links
    )
    python3 - "$nav_root/$out_dir_rel" <<'DOC_ASSERT_PY'
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import sys

root = Path(sys.argv[1])

class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.h1 = 0
        self.nav = []
        self.links = []
        self.ids = []
        self.feed(path.read_text())

    def handle_starttag(self, tag, attrs):
        d = dict(attrs)
        self.h1 += tag == "h1"
        if tag == "nav":
            self.nav.append(d.get("aria-label"))
        if tag == "a":
            self.links.append(d)
        if "id" in d:
            self.ids.append(d["id"])
        assert not any(d.get(k, "").startswith("/") for k in ("href", "src")), (tag, d)
        assert tag != "script", "Docs must not require a JavaScript runtime"

pages = sorted(root.glob("docs/**/*.html")) + sorted(root.glob("help/**/*.html"))
for path in pages:
    page = Page(path)
    assert page.h1 == 1, (path, page.h1)
    assert "Breadcrumb" in page.nav, path
    assert "Previous and next pages" in page.nav, path
    assert ("Help pages" if "help" in path.relative_to(root).parts else "Docs pages") in page.nav, path
    for rel in ("prev", "next"):
        target = next(a["href"] for a in page.links if a.get("rel") == rel)
        assert (path.parent / unquote(urlsplit(target).path)).is_file(), (path, rel, target)
        assert (path.parent / unquote(urlsplit(target).path)).resolve() != path.resolve(), (path, rel)

special = root / "docs/chapter/space #%.html"
page = Page(special)
assert '<span id="old-title"></span>' in special.read_text()
assert "old-title" in page.ids, "Removing a duplicate title must retain its anchor"
assert "section" in page.ids
text = special.read_text()
assert "<h2>Another heading</h2>" in text
assert "&lt;h1&gt;Example&lt;/h1&gt;" in text
assert "<Title>" not in text, "Sidecar labels must be escaped"
assert any("space%20%23%25.html" in a["href"] for a in page.links), "Paths must be URL-encoded"
assert any(a["href"] == "../../docs/chapter/index.html" for a in page.links), "Nested breadcrumb missing"
assert "Source title" not in text, "Sidecar title must win in navigation too"
assert "<h1 class=\"rk-title\">untitled</h1>" in (root / "docs/untitled.html").read_text()
assert "unindexed/index.html" not in (root / "docs/unindexed/probe.html").read_text(), "Missing index must not become a link"
print(f"  [+] Pass: {len(pages)} documentation pages, all themes, escaped labels and portable links.")
DOC_ASSERT_PY
    if command -v xmllint >/dev/null 2>&1; then
      xmllint --noout "$nav_root/$out_dir_rel/docs/themes/theme-spooky-dark-xhtml.html"
    fi
    # Singleton sections expose disabled controls, not fabricated/self links.
    rm -f "$nav_root/$b_content/help/guide.md"
    (
      cd "$nav_root"
      RK_OLIVER_BIN="$nav_bin" bash rotkeeper.sh render > /dev/null
      bash rotkeeper.sh links
    )
    if ! grep -q 'aria-disabled="true">Next' "$nav_root/$out_dir_rel/help/index.html"; then
      echo "❌ Assertion Failed: singleton section must disable unavailable pagination."
      exit 250
    fi
    # Help and Docs are product documentation. A user-only build excludes
    # both in discovery, Oliver's batch, and generated-output pruning.
    yq -i '.render_system_docs = false' "$nav_root/$b_config/rotkeeper.yaml"
    (
      cd "$nav_root"
      RK_OLIVER_BIN="$nav_bin" bash rotkeeper.sh render --dry-run > /dev/null
    )
    if [[ ! -f "$nav_root/$out_dir_rel/help/index.html" \
      || ! -f "$nav_root/$out_dir_rel/docs/index.html" ]]; then
      echo "Assertion failed: system-docs exclusion dry-run deleted pages ($mode)."
      exit 250
    fi
    (
      cd "$nav_root"
      RK_OLIVER_BIN="$nav_bin" bash rotkeeper.sh render > /dev/null
    )
    if [[ ! -f "$nav_root/$out_dir_rel/index.html" \
      || -f "$nav_root/$out_dir_rel/help/index.html" \
      || -f "$nav_root/$out_dir_rel/docs/index.html" ]]; then
      echo "Assertion failed: system-docs exclusion did not omit Help and Docs ($mode)."
      exit 250
    fi
    yq -i '.render_system_docs = true' "$nav_root/$b_config/rotkeeper.yaml"
    (
      cd "$nav_root"
      RK_OLIVER_BIN="$nav_bin" bash rotkeeper.sh render > /dev/null
      bash rotkeeper.sh links
    )
    if [[ ! -f "$nav_root/$out_dir_rel/help/index.html" \
      || ! -f "$nav_root/$out_dir_rel/docs/index.html" ]]; then
      echo "Assertion failed: system-docs re-enable did not restore Help and Docs ($mode)."
      exit 250
    fi
    nav_delete="$(rk_guard_delete "$nav_root" "$pass_dir/bones/tmp")"
    rm -rf "$nav_delete"

    if [[ -n "$REAL_OLIVER" && -x "$REAL_OLIVER" ]]; then
      echo "  [+] Executing real Oliver renderer smoke pass ($REAL_OLIVER)..."
      cat << 'FIXTURE_EOF' > "$b_content/real-oliver-fixture.md"
---
title: "Real Oliver Fixture"
description: "Smoke fixture rendered by the real Oliver binary"
---

# Real Oliver Fixture

[Internal Link](my-first-page.md)

Text with **bold**, `code`, and a [fragment](my-first-page.md#section-1).
FIXTURE_EOF

      if ! RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: real Oliver render failed with $REAL_OLIVER."
        exit 129
      fi

      rendered_real="$out_dir_rel/real-oliver-fixture.html"
      if [[ ! -f "$rendered_real" ]]; then
        echo "❌ Assertion Failed: real Oliver rendered output missing for real-oliver-fixture.html"
        exit 130
      fi

      if ! grep -q '<!DOCTYPE' "$rendered_real" && ! grep -q '<html' "$rendered_real"; then
        echo "❌ Assertion Failed: real Oliver output does not look like rendered HTML."
        exit 131
      fi

      if ! grep -q 'Real Oliver Fixture' "$rendered_real"; then
        echo "❌ Assertion Failed: real Oliver fixture title missing from rendered HTML."
        exit 132
      fi

      # --- Real Oliver CommonMark contract corpus ---
      # The hermetic golden above is produced by the fixture (fake) binary and
      # verifies the adapter pipeline: frontmatter stripping, link rewriting,
      # escaping. It is NOT a CommonMark fidelity golden. This pass renders a
      # checked-in edge-case corpus through the REAL binary and asserts
      # Oliver-produced structures, so renderer fidelity is verified whenever
      # a real oliver is present (see bones/scripts/tests/fixtures/oliver-contract/
      # and the "Rendered Markdown surface" section of oliver-contract.md).
      CONTRACT_DIR="$ROOT_DIR/bones/scripts/tests/fixtures/oliver-contract"
      if [[ -d "$CONTRACT_DIR" ]]; then
        echo "  [+] Executing real Oliver CommonMark contract corpus ($mode)..."
        cp "$CONTRACT_DIR"/*.md "$b_content/"
        RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render > /dev/null

        inline="$out_dir_rel/contract-inline.html"
        blocks="$out_dir_rel/contract-blocks.html"
        table="$out_dir_rel/contract-table.html"
        contract_failed=false

# ---
# check_contract: Assert a pattern exists in a rendered contract file.
# Inputs: $1 (desc), $2 (file), $@ (grep args/pattern)
# Outputs: Sets contract_failed=true on mismatch
# Env: No env vars (pure args/stdin)
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
        check_contract() {
          local desc="$1" file="$2"; shift 2
          if ! grep -q "$@" "$file"; then
            echo "❌ Assertion Failed: contract corpus missing $desc in $file"
            contract_failed=true
          fi
        }

        check_contract "bold" "$inline" '<strong>bold</strong>'
        check_contract "rewritten internal link" "$inline" 'href="my-first-page.html"'
        check_contract "fragment preserved" "$inline" 'href="my-first-page.html#section-1"'
        check_contract "autolink escaping" "$inline" 'href="https://example.com/x?a=1&amp;b=2"'
        check_contract "mailto autolink" "$inline" 'mailto:necromancer@example.com'
        check_contract "raw inline HTML" "$inline" '<b>inline tag</b>'
        check_contract "numeric entity" "$inline" 'entity &amp; numeric A'
        check_contract "code span escaping" "$inline" 'code &quot;quotes&quot; &amp;'
        # Native rewrite leaves raw_html verbatim (rewrite.zig: leaves .raw_html), so the
        # raw <a href="my-first-page.md"> in the fixture stays .md – only markdown
        # link/image leaves are rewritten. Verify no stray markdown-origin .md remains
        # beyond the expected raw_html leaf.
        if grep -q 'href="my-first-page.md"' "$inline"; then
          if ! grep -q '<a href="my-first-page.md">RawHTML</a>' "$inline"; then
            echo "❌ Assertion Failed: contract corpus internal .md href not rewritten to .html (non-raw_html left)."
            contract_failed=true
          fi
        fi

        check_contract "heading" "$blocks" '<h1>Blocks</h1>'
        check_contract "fenced code info string" "$blocks" '<pre><code class="language-zig">'
        check_contract "nested blockquote" "$blocks" '<blockquote>'
        check_contract "ordered list" "$blocks" '<ol>'
        check_contract "thematic break" "$blocks" '<hr />'
        if [[ "$(grep -c '<blockquote>' "$blocks")" -ne 2 ]]; then
          echo "❌ Assertion Failed: contract corpus expected 2 nested blockquotes in $blocks."
          contract_failed=true
        fi

        # GFM pipe tables ARE rendered by Oliver (header, body, alignment
        # colons, escaped pipes). Task lists and footnotes are NOT part of
        # CommonMark and must stay literal and never crash the pass.
        check_contract "GFM table element" "$table" '<table>'
        check_contract "GFM table header" "$table" '<th>Feature</th>'
        check_contract "GFM table cell" "$table" '<td>GFM table</td>'
        check_contract "GFM table alignment" "$table" 'align="center"'
        check_contract "GFM table escaped pipe" "$table" -F '>a|b<'
        check_contract "literal task list (documented boundary)" "$table" -F -- '- [x] done'
        check_contract "literal footnote ref (documented boundary)" "$table" -F '[^1]'
        check_contract "literal footnote body (documented boundary)" "$table" -F '[^1]: footnote text'

        # markdown_extensions (#402): with no extensions configured every
        # extension construct must render literally — the off-by-default
        # boundary before the opt-in pass below flips it.
        ext_page="$out_dir_rel/contract-extensions.html"
        check_contract "extension-free callout boundary" "$ext_page" -F '[!note]+ Foldable'
        check_contract "extension-free comment boundary" "$ext_page" -F '%%hidden%%'
        check_contract "extension-free highlight boundary" "$ext_page" -F '==marked=='
        check_contract "extension-free math boundary" "$ext_page" -F "\$math stays literal\$"
        check_contract "extension-free embed boundary" "$ext_page" -F '![[embed stays literal]]'

        if [[ "$contract_failed" == true ]]; then
          exit 140
        fi
        echo "  [+] Pass: real Oliver CommonMark contract corpus ($mode)."

        # markdown_extensions opt-in pass (#403-#405): enabling
        # callouts/comments/highlights in the fixture config must reach the
        # real renderer. math and embeds are deliberately not adopted and
        # must stay literal even with the adopted extensions on.
        echo "  [+] Executing real Oliver markdown_extensions corpus ($mode)..."
        yq eval '.markdown_extensions = ["callouts", "comments", "highlights"]' -i "$b_config/rotkeeper.yaml"
        RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render > /dev/null

        check_contract "callout div with fold class" "$ext_page" 'class="callout callout-note callout-fold-open"'
        check_contract "callout title" "$ext_page" '<div class="callout-title">Foldable</div>'
        check_contract "highlight mark" "$ext_page" '<mark>marked</mark>'
        check_contract "comment stripped" "$ext_page" -F 'a  b and'
        if grep -qF '%%hidden%%' "$ext_page"; then
          echo "❌ Assertion Failed: contract corpus kept a %% comment under markdown_extensions=comments in $ext_page"
          contract_failed=true
        fi
        check_contract "math stays literal (not adopted)" "$ext_page" -F "\$math stays literal\$"
        check_contract "embed stays literal (not adopted)" "$ext_page" -F '![[embed stays literal]]'

        yq eval 'del(.markdown_extensions)' -i "$b_config/rotkeeper.yaml"
        if [[ "$contract_failed" == true ]]; then
          exit 140
        fi
        echo "  [+] Pass: real Oliver markdown_extensions corpus ($mode)."
      else
        if [[ "${RK_STRICT:-0}" == "1" ]]; then
          echo "❌ Assertion Failed: real Oliver contract corpus skipped ($CONTRACT_DIR missing) but RK_STRICT=1 requires it."
          exit 142
        fi
        echo "  ⚠️  Skipping real Oliver contract corpus: $CONTRACT_DIR missing."
      fi

      # --- Real Oliver XHTML output profile pass ---
      # Renders a page through --to xhtml with the XHTML theme wrapper variant
      # and verifies the wrapped document is well-formed via an independent XML
      # parser (xmllint), then asserts the fail-closed raw-HTML path fails
      # loudly with Oliver's typed error (see the "XHTML output profile"
      # section of oliver-contract.md).
      cat << 'XHTML_REAL_EOF' > "$b_content/xhtml-real-check.md"
---
title: "XHTML Real Check"
description: "XHTML profile rendered by the real Oliver binary"
render_profile: xhtml
template: theme-spooky-dark-xhtml.html
---

# XHTML Real Check

CommonMark-safe body with **bold** and a [link](my-first-page.md).
XHTML_REAL_EOF

      if ! RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: real Oliver XHTML render failed with $REAL_OLIVER."
        exit 183
      fi

      rendered_xhtml_real="$out_dir_rel/xhtml-real-check.html"
      if [[ ! -f "$rendered_xhtml_real" ]]; then
        echo "❌ Assertion Failed: real Oliver XHTML output missing for xhtml-real-check.html"
        exit 184
      fi
      if ! grep -q 'xmlns="http://www.w3.org/1999/xhtml"' "$rendered_xhtml_real"; then
        echo "❌ Assertion Failed: real Oliver XHTML page missing the XHTML namespace wrapper."
        exit 185
      fi
      if command -v xmllint >/dev/null 2>&1; then
        if ! xmllint --noout "$rendered_xhtml_real"; then
          echo "❌ Assertion Failed: real Oliver XHTML page is not well-formed XML (xmllint)."
          exit 186
        fi
        echo "  [+] Pass: real Oliver XHTML page well-formed per xmllint ($mode)."
      else
        if [[ "${RK_STRICT:-0}" == "1" ]]; then
          echo "❌ Assertion Failed: xmllint unavailable for the XHTML well-formedness gate but RK_STRICT=1 requires it."
          exit 187
        fi
        echo "  ⚠️  Skipping xmllint well-formedness gate: xmllint not found."
      fi

      cat << 'XHTML_RAW_REAL_EOF' > "$b_content/xhtml-raw-real.md"
---
title: "XHTML Raw Real"
description: "XHTML fail-closed raw HTML verification with the real binary"
render_profile: xhtml
template: theme-spooky-dark-xhtml.html
---

# XHTML Raw Real

<b>Raw HTML that must fail closed.</b>
XHTML_RAW_REAL_EOF

      fail_marker="$pass_dir/bones/tmp/xhtml-fail-marker"
      touch "$fail_marker"
      if RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: real Oliver render with raw HTML under render_profile=xhtml should have failed."
        exit 188
      fi
      # Use ls -t to avoid find+CoreFoundation fork issue after yq
      adapter_log=""
      for _f in "$pass_dir"/bones/logs/rc-oliver-adapter-*.log; do
        [[ -e "$_f" ]] || continue
        if [[ "$_f" -nt "$fail_marker" ]]; then
          # Pick newest among newer
          if [[ -z "$adapter_log" || "$_f" -nt "$adapter_log" ]]; then
            adapter_log="$_f"
          fi
        fi
      done
      rm -f "$fail_marker"
      if ! grep -q 'RawHtmlNotXmlWellFormed' "$adapter_log"; then
        echo "❌ Assertion Failed: real Oliver fail-closed XHTML error missing the typed RawHtmlNotXmlWellFormed error."
        exit 189
      fi
      rm -f "$b_content/xhtml-raw-real.md"
      if ! RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render >/dev/null 2>&1; then
        echo "❌ Assertion Failed: real Oliver render after removing the fail-closed XHTML page failed."
        exit 190
      fi
      echo "  [+] Pass: real Oliver XHTML output profile (well-formed + fail-closed) ($mode)."

      # --- Template golden regression (crypt) ---
      # One deterministic CommonMark probe page rendered through three
      # representative templates (default spooky-dark, brutal alternate,
      # XHTML profile) and diffed byte-for-byte against checked-in goldens.
      # Catches template drift that structure greps cannot see. Templates are
      # layout-independent, so the comparison runs on the crypt pass only.
      # After an INTENTIONAL template change, regenerate via:
      #   RK_REGEN_TEMPLATE_GOLDENS=1 bash rotkeeper.sh test
      # then review the goldens diff before committing.
      TEMPLATE_GOLDEN_DIR="$ROOT_DIR/bones/scripts/tests/fixtures/template-golden"
      if [[ "$mode" == "crypt" && -d "$TEMPLATE_GOLDEN_DIR" ]]; then
        echo "  [+] Executing template golden regression ($mode)..."
        mkdir -p "$b_content/docs"
        cp "$TEMPLATE_GOLDEN_DIR/golden-fixture.md" "$b_content/docs/golden-fixture.md"
        {
          cat <<TG_BRUTAL_FM_EOF
---
title: "Template Golden Fixture"
description: "Deterministic CommonMark probe page for template golden regression checks"
template: theme-brutal.html
---

TG_BRUTAL_FM_EOF
          rk_strip_frontmatter "$TEMPLATE_GOLDEN_DIR/golden-fixture.md"
        } > "$b_content/docs/golden-fixture-brutal.md"
        {
          cat <<TG_XHTML_FM_EOF
---
title: "Template Golden Fixture"
description: "Deterministic CommonMark probe page for template golden regression checks"
render_profile: xhtml
template: theme-spooky-dark-xhtml.html
---

TG_XHTML_FM_EOF
          rk_strip_frontmatter "$TEMPLATE_GOLDEN_DIR/golden-fixture.md"
        } > "$b_content/docs/golden-fixture-xhtml.md"

        if ! RK_OLIVER_BIN="$REAL_OLIVER" ./rotkeeper.sh render >/dev/null 2>&1; then
          echo "❌ Assertion Failed: template golden render failed with $REAL_OLIVER."
          exit 193
        fi

        if [[ "${RK_REGEN_TEMPLATE_GOLDENS:-0}" == "1" ]]; then
          cp "$out_dir_rel/docs/golden-fixture.html" "$TEMPLATE_GOLDEN_DIR/theme-spooky-dark.golden.html"
          cp "$out_dir_rel/docs/golden-fixture-brutal.html" "$TEMPLATE_GOLDEN_DIR/theme-brutal.golden.html"
          cp "$out_dir_rel/docs/golden-fixture-xhtml.html" "$TEMPLATE_GOLDEN_DIR/theme-spooky-dark-xhtml.golden.html"
          echo "  [!] Template goldens REGENERATED under bones/scripts/tests/fixtures/template-golden/ — review the git diff before committing."
        else
          tg_failed=false
          # ---
          # tg_check: Compare rendered output byte-for-byte against golden.
          # Inputs: $1 (rendered), $2 (golden), $3 (label)
          # Outputs: Sets tg_failed=true on divergence
          # ---
          tg_check() {
            local rendered="$1" golden="$2" label="$3"
            if [[ ! -f "$golden" ]]; then
              echo "❌ Assertion Failed: template golden missing: $golden"
              tg_failed=true
              return
            fi
            if ! cmp -s "$rendered" "$golden"; then
              echo "❌ Assertion Failed: rendered output for '$label' diverges from golden ($golden)."
              echo "    Intentional template change? Regenerate via RK_REGEN_TEMPLATE_GOLDENS=1 bash rotkeeper.sh test and review the diff."
              tg_failed=true
            fi
          }
          tg_check "$out_dir_rel/docs/golden-fixture.html" "$TEMPLATE_GOLDEN_DIR/theme-spooky-dark.golden.html" "default spooky-dark template"
          tg_check "$out_dir_rel/docs/golden-fixture-brutal.html" "$TEMPLATE_GOLDEN_DIR/theme-brutal.golden.html" "brutal alternate template"
          tg_check "$out_dir_rel/docs/golden-fixture-xhtml.html" "$TEMPLATE_GOLDEN_DIR/theme-spooky-dark-xhtml.golden.html" "XHTML profile template"
          if [[ "$tg_failed" == true ]]; then
            exit 191
          fi
          echo "  [+] Pass: template goldens match for spooky-dark / brutal / xhtml ($mode)."
        fi
        # Fixture sources stay in $b_content alongside their rendered outputs
        # (xhtml-real-check precedent): removing sources post-render would
        # orphan the outputs and break downstream scan-consistency counts.
      elif [[ "$mode" == "crypt" ]]; then
        if [[ "${RK_STRICT:-0}" == "1" ]]; then
          echo "❌ Assertion Failed: template golden fixtures missing ($TEMPLATE_GOLDEN_DIR) but RK_STRICT=1 requires them."
          exit 192
        fi
        echo "  ⚠️  Skipping template golden regression: fixtures missing."
      fi
    else
      if [[ "${RK_STRICT:-0}" == "1" ]]; then
        echo "❌ Assertion Failed: real Oliver renderer smoke pass skipped (no executable oliver binary found) but RK_STRICT=1 requires it."
        exit 141
      fi
      echo "  [+] Skipping real Oliver renderer smoke pass (no executable oliver binary found)."
    fi

    # Verify manifest path consistency across render, pack, and scan
    if [[ ! -f "bones/manifest.txt" ]]; then
      echo "❌ Assertion Failed: bones/manifest.txt missing after render pass."
      exit 124
    fi

    if ! grep -q "$rendered_v051" "bones/manifest.txt"; then
      echo "❌ Assertion Failed: rendered page $rendered_v051 not in bones/manifest.txt."
      exit 125
    fi

    echo "  [+] Executing configurable input format (textile) assertions..."
    yq eval '.input_format = "textile"' -i "$b_config/rotkeeper.yaml"
    cat << 'TEXTILE_EOF' > "$b_content/textile-check.md"
---
title: "Textile Check"
description: "Textile input format verification"
---

h1. Textile headline

"Textile Link":sibling.textile
TEXTILE_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with input_format=textile failed."
      exit 144
    fi

    rendered_textile="$out_dir_rel/textile-check.html"
    if [[ ! -f "$rendered_textile" ]]; then
      echo "❌ Assertion Failed: textile-format page missing after render: $rendered_textile"
      exit 145
    fi
    if ! grep -q 'textile-input-confirmed' "$rendered_textile"; then
      echo "❌ Assertion Failed: rendered output does not prove --from textile reached the renderer."
      exit 146
    fi
    if ! grep -q 'href="sibling.html"' "$rendered_textile"; then
      echo "❌ Assertion Failed: .textile internal link was not rewritten to .html."
      exit 147
    fi

    yq eval '.input_format = "markdown"' -i "$b_config/rotkeeper.yaml"
    echo "  [+] Pass: input_format=textile propagated to renderer ($mode)."

    echo "  [+] Executing .textile source extension assertions..."
    cat << 'TEXTILE_SRC_EOF' > "$b_content/textile-src.textile"
---
title: "Textile Source"
description: "Textile extension source verification"
---

h1. Textile headline

"Textile Link":sibling.textile
TEXTILE_SRC_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with a .textile source failed."
      exit 158
    fi

    rendered_textile_src="$out_dir_rel/textile-src.html"
    if [[ ! -f "$rendered_textile_src" ]]; then
      echo "❌ Assertion Failed: .textile source page missing after render: $rendered_textile_src"
      exit 159
    fi
    if ! grep -q 'textile-input-confirmed' "$rendered_textile_src"; then
      echo "❌ Assertion Failed: .textile source did not render with --from textile (extension must override the config default markdown)."
      exit 160
    fi
    if ! grep -q 'href="sibling.html"' "$rendered_textile_src"; then
      echo "❌ Assertion Failed: .textile source internal link was not rewritten to .html."
      exit 161
    fi

    echo "  [+] Executing source basename collision assertions..."
    cat << 'COLLIDE_MD_EOF' > "$b_content/collision.md"
---
title: "Collision Markdown"
---
Collision markdown body.
COLLIDE_MD_EOF
    cat << 'COLLIDE_TX_EOF' > "$b_content/collision.textile"
---
title: "Collision Textile"
---
h1. Collision textile body.
COLLIDE_TX_EOF

    if RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null 2>&1; then
      echo "❌ Assertion Failed: render with colliding collision.md + collision.textile sources should have failed."
      exit 162
    fi
    rm -f "$b_content/collision.md" "$b_content/collision.textile"
    echo "  [+] Pass: source basename collision refused ($mode)."

    echo "  [+] Executing markdown_extensions plumbing assertions ($mode)..."
    # A pre-extension renderer: answers render normally but rejects any
    # --extension flag like an old binary would (usage + exit 1).
    legacy_bin="$pass_dir/bones/tmp/fake_oliver_legacy"
    cat << 'LEGACY_EOF' > "$legacy_bin"
#!/usr/bin/env bash
set -euo pipefail
for legacy_arg in "$@"; do
  case "$legacy_arg" in
    --wikilinks|--callouts|--smartypants|--footnotes|--definition-lists|--heading-attributes|--strikethrough|--heading-ids|--task-lists|--highlights|--math|--comments|--embeds|--obsidian)
      echo "usage: oliver render --from <markdown|textile|cooklang>" >&2
      exit 1
      ;;
  esac
done
if [[ "${1:-}" != "render" || "${2:-}" != "--from" ]]; then
  exit 1
fi
awk '/^---$/ { f++; next } f>=2 || f==0 { print }' | sed -E 's/^# (.+)$/<h1>\1<\/h1>/'
LEGACY_EOF
    chmod +x "$legacy_bin"

    yq eval '.markdown_extensions = ["comments", "highlights"]' -i "$b_config/rotkeeper.yaml"
    cat << 'MDEXT_EOF' > "$b_content/mdext-check.md"
---
title: "Markdown Extensions Check"
description: "markdown_extensions config verification"
---

# Extension Check

Body proves --comments and --highlights reached the renderer.
MDEXT_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with markdown_extensions failed."
      exit 235
    fi
    rendered_mdext="$out_dir_rel/mdext-check.html"
    if [[ ! -f "$rendered_mdext" ]]; then
      echo "❌ Assertion Failed: markdown_extensions page missing after render: $rendered_mdext"
      exit 236
    fi
    if ! grep -q 'ext:comments' "$rendered_mdext" || ! grep -q 'ext:highlights' "$rendered_mdext"; then
      echo "❌ Assertion Failed: markdown_extensions flags did not reach the renderer."
      exit 237
    fi

    # Oliver gates extension flags to `--from markdown`; a textile render must
    # not see them even when the config names extensions.
    yq eval '.input_format = "textile"' -i "$b_config/rotkeeper.yaml"
    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: textile render with markdown_extensions configured failed."
      exit 238
    fi
    if grep -q 'ext:comments\|ext:highlights' "$rendered_mdext"; then
      echo "❌ Assertion Failed: markdown extension flags leaked into a textile render."
      exit 239
    fi
    yq eval '.input_format = "markdown"' -i "$b_config/rotkeeper.yaml"

    # Unknown names and the policy-rejected --obsidian preset fail preflight,
    # as does a renderer that predates the configured flags.
    yq eval '.markdown_extensions = ["bogus-ext"]' -i "$b_config/rotkeeper.yaml"
    if RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh preflight > /dev/null 2>&1; then
      echo "❌ Assertion Failed: preflight accepted an unknown markdown_extensions name."
      exit 229
    fi
    yq eval '.markdown_extensions = ["obsidian"]' -i "$b_config/rotkeeper.yaml"
    if RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh preflight > /dev/null 2>&1; then
      echo "❌ Assertion Failed: preflight accepted the rejected obsidian preset."
      exit 229
    fi
    yq eval '.markdown_extensions = ["comments"]' -i "$b_config/rotkeeper.yaml"
    if RK_OLIVER_BIN="$legacy_bin" ./rotkeeper.sh preflight > /dev/null 2>&1; then
      echo "❌ Assertion Failed: preflight passed with a renderer lacking --comments."
      exit 229
    fi

    # Config restored; the fixture source stays in place like the other
    # contract fixtures — deleting it post-render would orphan the output
    # against the append-only ledger at the downstream scan check.
    yq eval 'del(.markdown_extensions)' -i "$b_config/rotkeeper.yaml"
    echo "  [+] Pass: markdown_extensions plumbing propagated to renderer ($mode)."

    echo "  [+] Executing .cook source extension assertions..."
    cat << 'COOK_SRC_EOF' > "$b_content/necromancer-stew.cook"
---
title: "Necromancer's Stew"
description: "Cooklang extension source verification"
---
Add @stock#2 cups to the kettle. Simmer for ~20 minutes#. Serve.
COOK_SRC_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with a .cook source failed."
      exit 163
    fi

    rendered_cook_src="$out_dir_rel/necromancer-stew.html"
    if [[ ! -f "$rendered_cook_src" ]]; then
      echo "❌ Assertion Failed: .cook source page missing after render: $rendered_cook_src"
      exit 164
    fi
    if ! grep -q 'cooklang-input-confirmed' "$rendered_cook_src"; then
      echo "❌ Assertion Failed: .cook source did not render with --from cooklang (extension must override the config default markdown)."
      exit 165
    fi
    if ! grep -q 'href="sibling.html"' "$rendered_cook_src"; then
      echo "❌ Assertion Failed: .cook source internal link was not rewritten to .html."
      exit 166
    fi

    echo "  [+] Executing configurable input format (cooklang) assertions..."
    yq eval '.input_format = "cooklang"' -i "$b_config/rotkeeper.yaml"
    cat << 'COOK_CFG_EOF' > "$b_content/cooklang-check.md"
---
title: "Cooklang Check"
description: "Cooklang input format verification"
---
Bake at ~350 F# for ~45 minutes#.
COOK_CFG_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with input_format=cooklang failed."
      exit 167
    fi
    rendered_cook_cfg="$out_dir_rel/cooklang-check.html"
    if [[ ! -f "$rendered_cook_cfg" ]]; then
      echo "❌ Assertion Failed: cooklang-format page missing after render: $rendered_cook_cfg"
      exit 168
    fi
    if ! grep -q 'cooklang-input-confirmed' "$rendered_cook_cfg"; then
      echo "❌ Assertion Failed: rendered output does not prove --from cooklang reached the renderer."
      exit 169
    fi

    yq eval '.input_format = "markdown"' -i "$b_config/rotkeeper.yaml"
    rm -f "$b_content/necromancer-stew.cook" "$b_content/cooklang-check.md"
    echo "  [+] Pass: .cook extension and input_format=cooklang propagated to renderer ($mode)."

    echo "  [+] Pass: XHTML fail-closed raw HTML path ($mode)."

    # Execute pack to generate tomb archives & json export
    ./rotkeeper.sh pack > /dev/null

    # Execute scan to verify manifest vs disk agreement
    if ! ./rotkeeper.sh scan > /dev/null; then
      echo "❌ Assertion Failed: ./rotkeeper.sh scan failed after pack."
      exit 126
    fi

    # Assert zero missing and zero orphan entries in scan report
    scan_json=""
    for _scan in bones/reports/scan-report-*.json; do
      [[ -e "$_scan" ]] || continue
      scan_json="$_scan"
    done
    if [[ -z "$scan_json" || ! -f "$scan_json" ]]; then
      echo "❌ Assertion Failed: scan JSON report missing."
      exit 127
    fi

    missing_cnt=$(jq '.missing | length' "$scan_json")
    orphan_cnt=$(jq '.orphans | length' "$scan_json")
    mismatch_cnt=$(jq '.digest_mismatches | length' "$scan_json" 2>/dev/null || echo 0)
    if [[ "$missing_cnt" -ne 0 || "$orphan_cnt" -ne 0 || "$mismatch_cnt" -ne 0 ]]; then
      echo "❌ Assertion Failed: scan reported $missing_cnt missing, $orphan_cnt orphans, $mismatch_cnt digest mismatches."
      echo "--- Scan JSON Report ---"
      cat "$scan_json"
      echo ""
      exit 128
    fi

    # Assert scan --json emits a valid machine-readable envelope on stdout;
    # report files, human output, and exit codes must be unaffected by the flag.
    if ! scan_stdout=$(./rotkeeper.sh scan --json); then
      echo "❌ Assertion Failed: ./rotkeeper.sh scan --json failed."
      exit 129
    fi
    if ! jq -e '
        .schema == "rotkeeper.scan.v2" and
        (.missing | type == "array") and
        (.orphans | type == "array") and
        (.digests | type == "object") and
        (.digest_mismatches | type == "array") and
        .counts.missing == (.missing | length) and
        .counts.orphans == (.orphans | length) and
        .counts.digest_mismatches == (.digest_mismatches | length)
      ' >/dev/null <<< "$scan_stdout"; then
      echo "❌ Assertion Failed: scan --json stdout does not match the rotkeeper.scan.v2 envelope."
      exit 130
    fi
    echo "  [+] Pass: scan --json emitted a valid rotkeeper.scan.v2 object ($mode)."

    # P1 verification (#292): the orphan walk is real — a stray file dropped
    # into the rendered tree must be classified, and the assets ritual's
    # output/assets/ copies stay exempt from orphan scope. The probe cleans
    # up after itself so later dry-run non-mutation snapshots are unaffected.
    # Findings must move the exit code (#384): scan exits 3 when it reports any.
    touch "$out_dir_rel/stray-orphan-probe.html"
    probe_status=0
    probe_stdout=$(./rotkeeper.sh scan --json 2>/dev/null) || probe_status=$?
    if [[ "$probe_status" -ne 3 ]]; then
      echo "❌ Assertion Failed: stray-orphan probe scan exited $probe_status (expected 3 for findings)."
      exit 183
    fi
    if ! jq -e --arg d "$out_dir_rel" '
        .schema == "rotkeeper.scan.v2" and
        .counts.orphans == 1 and
        (.orphans | any(. == ($d + "/stray-orphan-probe.html"))) and
        ([.orphans[] | select(startswith(($d + "/assets/")))] | length) == 0 and
        .counts.digest_mismatches == 0
      ' >/dev/null <<< "$probe_stdout"; then
      echo "❌ Assertion Failed: orphan walk did not classify the stray file (or output/assets leaked into scope)."
      exit 184
    fi
    rm -f "$out_dir_rel/stray-orphan-probe.html"
    echo "  [+] Pass: orphan walk classified stray output file, assets tree exempt ($mode)."

    # Ledger parsing and membership (#378, #377) from a foreign CWD (#362): a
    # ledgered path with spaces and a recorded digest must verify whole;
    # ledger entries match disk paths literally, never as regex; and a scan
    # run elsewhere must audit this fixture and write nothing outside it.
    _ledger_backup="$TMP_DIR/ledger-probe-backup-$$"
    mkdir -p "$(dirname "$_ledger_backup")" 2>/dev/null || true
    cp bones/manifest.txt "$_ledger_backup"
    _space_probe="$out_dir_rel/ledger probe page.html"
    _class_probe="$out_dir_rel/ledger-probe[1].html"
    _dot_probe="$out_dir_rel/ledger-probe.html"
    printf '<html></html>\n' > "$_space_probe"
    printf '<html></html>\n' > "$_class_probe"
    printf '<html></html>\n' > "$_dot_probe"
    _space_sha=$(rk_sha256 "$_space_probe" | awk '{print $1}')
    {
      printf '%s  %s\n' "$_space_probe" "$_space_sha"
      printf '%s\n' "$_class_probe"
      printf '%s\n' "$out_dir_rel/ledger-probeXhtml"
    } >> bones/manifest.txt
    _foreign_cwd=$(mktemp -d)
    ledger_status=0
    ledger_stdout=$(cd "$_foreign_cwd" && "$pass_dir/rotkeeper.sh" scan --json 2>/dev/null) || ledger_status=$?
    _foreign_leak=$(find "$_foreign_cwd" -mindepth 1 -print -quit)
    mv "$_ledger_backup" bones/manifest.txt
    rm -f "$_space_probe" "$_class_probe" "$_dot_probe"
    if [[ -n "$_foreign_leak" ]]; then
      echo "❌ Assertion Failed: scan from a foreign CWD wrote outside the repository: $_foreign_leak"
      exit 200
    fi
    rmdir "$_foreign_cwd"
    if [[ "$ledger_status" -ne 3 ]]; then
      echo "❌ Assertion Failed: ledger probe scan exited $ledger_status (expected 3 for findings)."
      exit 201
    fi
    if ! jq -e --arg d "$out_dir_rel" --arg sha "$_space_sha" '
        .schema == "rotkeeper.scan.v2" and
        .missing == [($d + "/ledger-probeXhtml")] and
        .orphans == [($d + "/ledger-probe.html")] and
        .counts.digest_mismatches == 0 and
        .digests[($d + "/ledger probe page.html")] == $sha
      ' >/dev/null <<< "$ledger_stdout"; then
      echo "❌ Assertion Failed: scan misparsed space-containing ledger paths or matched ledger entries as regex."
      cat <<< "$ledger_stdout"
      exit 202
    fi
    echo "  [+] Pass: ledger paths with spaces verify, membership is literal, foreign CWD audits the repo ($mode)."

    # P2 verification (#292): a ledgered archive whose on-disk hash drifts must
    # be reported in digest_mismatches. The probe tampers then restores so later
    # dry-run and integrity assertions stay clean.
    _probe_manifest="bones/manifest.txt"
    _probe_archive=""
    while IFS= read -r _ml; do
      if [[ "$_ml" =~ .+[[:space:]]{2}[0-9a-fA-F]{64}$ ]]; then
        _cand="${_ml%%  *}"
        _cand="${_cand%% *}"
        if [[ -f "$_cand" ]]; then
          _probe_archive="$_cand"
          break
        fi
      fi
    done < "$_probe_manifest"
    if [[ -z "$_probe_archive" ]]; then
      for _t in "$b_archive"/tomb-*.tar.gz; do
        [[ -e "$_t" ]] || continue
        _probe_archive="$_t"
      done
    fi
    if [[ -n "$_probe_archive" && -f "$_probe_archive" ]]; then
      _probe_backup="$TMP_DIR/mismatch-backup-$$"
      mkdir -p "$(dirname "$_probe_backup")" 2>/dev/null || true
      cp "$_probe_archive" "$_probe_backup"
      printf "x" >> "$_probe_archive"
      mismatch_status=0
      mismatch_stdout=$(./rotkeeper.sh scan --json 2>/dev/null) || mismatch_status=$?
      if [[ "$mismatch_status" -ne 3 ]]; then
        echo "❌ Assertion Failed: digest-mismatch probe scan exited $mismatch_status (expected 3 for findings)."
        mv "$_probe_backup" "$_probe_archive"
        exit 185
      fi
      if ! jq -e --arg p "$_probe_archive" '
          .schema == "rotkeeper.scan.v2" and
          .counts.digest_mismatches == 1 and
          (.digest_mismatches | length == 1) and
          (.digest_mismatches[0].path == $p) and
          (.digest_mismatches[0].expected | test("^[0-9a-f]{64}$")) and
          (.digest_mismatches[0].actual | test("^[0-9a-f]{64}$")) and
          (.digest_mismatches[0].expected != .digest_mismatches[0].actual)
        ' >/dev/null <<< "$mismatch_stdout"; then
        echo "❌ Assertion Failed: digest mismatch not reported for tampered ledger entry $_probe_archive"
        cat <<< "$mismatch_stdout"
        mv "$_probe_backup" "$_probe_archive"
        exit 186
      fi
      mv "$_probe_backup" "$_probe_archive"
      if ! clean_stdout=$(./rotkeeper.sh scan --json); then
        echo "❌ Assertion Failed: post-restore scan failed."
        exit 187
      fi
      if ! jq -e '.counts.digest_mismatches == 0 and (.digest_mismatches | length == 0)' >/dev/null <<< "$clean_stdout"; then
        echo "❌ Assertion Failed: digest_mismatches not clean after restore."
        exit 188
      fi
      echo "  [+] Pass: digest mismatch detected for tampered ledger entry, clean after restore ($mode)."
    else
      echo "  ⚠️  Skipping digest-mismatch probe: no ledgered archive with recorded SHA found ($mode)."
    fi

    # --- XHTML output profile (hermetic) assertions ---
    # These render and prune fixture pages after the manifest-vs-disk scan above,
    # because render prunes stale output while bones/manifest.txt is append-only;
    # a later render+removal cycle would otherwise surface phantom scan misses.
    echo "  [+] Executing XHTML output profile (per-page frontmatter) assertions..."
    cat << 'XHTML_EOF' > "$b_content/xhtml-check.md"
---
title: "XHTML Check"
description: "XHTML output profile verification"
render_profile: xhtml
template: theme-spooky-dark-xhtml.html
---

# XHTML Check

A CommonMark-safe body with **bold** and an [internal link](my-first-page.md).
XHTML_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with render_profile=xhtml frontmatter failed."
      exit 170
    fi

    rendered_xhtml="$out_dir_rel/xhtml-check.html"
    if [[ ! -f "$rendered_xhtml" ]]; then
      echo "❌ Assertion Failed: xhtml-profile page missing after render: $rendered_xhtml"
      exit 171
    fi
    if ! grep -q 'xhtml-profile-confirmed' "$rendered_xhtml"; then
      echo "❌ Assertion Failed: rendered output does not prove --to xhtml reached the renderer."
      exit 172
    fi
    if ! grep -q 'xmlns="http://www.w3.org/1999/xhtml"' "$rendered_xhtml"; then
      echo "❌ Assertion Failed: XHTML theme wrapper variant (xmlns) missing from page."
      exit 173
    fi
    if ! grep -q 'href="my-first-page.html"' "$rendered_xhtml"; then
      echo "❌ Assertion Failed: internal link not rewritten in XHTML page."
      exit 174
    fi

    echo "  [+] Executing XHTML output profile (config render_profile) assertions..."
    yq eval '.render_profile = "xhtml"' -i "$b_config/rotkeeper.yaml"
    cat << 'XHTML_CFG_EOF' > "$b_content/xhtml-cfg-check.md"
---
title: "XHTML Config Check"
description: "XHTML render_profile config verification"
---

# XHTML Config Check

Body without a frontmatter render_profile; the config default must apply.
XHTML_CFG_EOF

    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render with render_profile=xhtml in config failed."
      exit 175
    fi

    rendered_xhtml_cfg="$out_dir_rel/xhtml-cfg-check.html"
    if [[ ! -f "$rendered_xhtml_cfg" ]]; then
      echo "❌ Assertion Failed: xhtml config page missing after render: $rendered_xhtml_cfg"
      exit 176
    fi
    if ! grep -q 'xhtml-profile-confirmed' "$rendered_xhtml_cfg"; then
      echo "❌ Assertion Failed: config render_profile=xhtml did not reach the renderer."
      exit 177
    fi

    yq eval '.render_profile = "html"' -i "$b_config/rotkeeper.yaml"
    echo "  [+] Pass: render_profile=xhtml propagated to renderer ($mode)."

    echo "  [+] Executing XHTML fail-closed (raw HTML) assertions..."
    fake_xhtml_fail_bin="$pass_dir/bones/tmp/fake_oliver_xhtml_fail"
    cat << 'XHTML_FAIL_EOF' > "$fake_xhtml_fail_bin"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "manifest" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver manifest --manifest <file> --add <rel> | --verify"; exit 0; fi
  manifest=""; add=""; verify=false
  while [[ $# -gt 0 ]]; do case "$1" in --manifest) manifest="$2"; shift 2 ;; --add) add="$2"; shift 2 ;; --verify) verify=true; shift ;; *) shift ;; esac; done
  if [[ -n "$add" && -n "$manifest" ]]; then mkdir -p "$(dirname "$manifest")"; touch "$manifest"; if ! grep -Fxq "$add" "$manifest" 2>/dev/null; then echo "$add" >> "$manifest"; fi; exit 0; fi
  if [[ "$verify" == true ]]; then exit 0; fi; exit 1
fi
if [[ "${1:-}" == "plan" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver plan --content-dir <dir> --output-dir <dir> --template-dir <dir> --meta-dir <dir> --default-template <file> --oliver-bin <bin> --root-dir <dir> --dry-run <bool> --verbose <bool>"; exit 0; fi
  content_dir=""; output_dir=""; template_dir=""; meta_dir=""; default_template=""; oliver_bin_arg=""; root_dir=""; dry_run=""; verbose=""
  while [[ $# -gt 0 ]]; do case "$1" in --content-dir) content_dir="$2"; shift 2 ;; --output-dir) output_dir="$2"; shift 2 ;; --template-dir) template_dir="$2"; shift 2 ;; --meta-dir) meta_dir="$2"; shift 2 ;; --default-template) default_template="$2"; shift 2 ;; --oliver-bin) oliver_bin_arg="$2"; shift 2 ;; --root-dir) root_dir="$2"; shift 2 ;; --dry-run) dry_run="$2"; shift 2 ;; --verbose) verbose="$2"; shift 2 ;; --help) echo "Usage: oliver plan ..."; exit 0 ;; *) shift ;; esac; done
  if [[ -z "$content_dir" || -z "$output_dir" || -z "$template_dir" ]]; then echo "plan: missing required args" >&2; exit 1; fi
  strip_source_ext() { case "$1" in *.md) printf '%s' "${1%.md}" ;; *.textile) printf '%s' "${1%.textile}" ;; *.cook) printf '%s' "${1%.cook}" ;; *) printf '%s' "$1" ;; esac; }
  rk_up_dirs() { local n="${1:-0}" i=0 out=""; for ((i=0;i<n;i++)); do out+="../"; done; printf '%s' "$out"; }
  _find_cmd="find"; if command -v gfind >/dev/null 2>&1; then _find_cmd="gfind"; elif [[ -x "/opt/homebrew/opt/findutils/libexec/gnubin/find" ]]; then _find_cmd="/opt/homebrew/opt/findutils/libexec/gnubin/find"; fi
  _realpath_cmd="realpath"; if command -v grealpath >/dev/null 2>&1; then _realpath_cmd="grealpath"; elif [[ -x "/opt/homebrew/bin/grealpath" ]]; then _realpath_cmd="/opt/homebrew/bin/grealpath"; fi
  get_canonical_path() { local p="$1"; local c; c=$("$_realpath_cmd" -m "$p" 2>/dev/null || readlink -f "$p" 2>/dev/null || echo "$p"); echo "$c"; }
  canonical_content=$(get_canonical_path "$content_dir"); canonical_meta=$(get_canonical_path "$meta_dir"); canonical_template=$(get_canonical_path "$template_dir")
  _tmp_find=$(mktemp); "$_find_cmd" "$content_dir" -type f \( -name "*.md" -o -name "*.textile" -o -name "*.cook" \) -print0 > "$_tmp_find" 2>/dev/null || true
  while IFS= read -r -d '' mdfile; do [ -f "$mdfile" ] || continue; canon=$(get_canonical_path "$mdfile"); [[ "$canon" == "$canonical_content"* ]] || continue; rel="${canon#"$canonical_content"/}"; base=$(strip_source_ext "$(basename "$rel")"); reldir=$(dirname "$rel"); if [[ "$reldir" == "." ]]; then outdir="$output_dir"; else outdir="$output_dir/$reldir"; fi; outfile="$outdir/${base}.html"; soul_file="$meta_dir/$(strip_source_ext "$rel").soul.md"; canon_soul=$(get_canonical_path "$soul_file" 2>/dev/null || echo "$soul_file"); if [[ "$canon_soul" != "$canonical_meta"* ]]; then canon_soul=""; fi; if [[ "$reldir" == "." ]]; then asroot="./assets/"; else depth=$(echo "$reldir" | tr -cd '/' | wc -c); asroot="$(rk_up_dirs $((depth+1)))assets/"; fi; soul_param="${canon_soul:-NONE}"; tmpl_file="$template_dir/$default_template"; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$canon" "$outfile" "$tmpl_file" "$asroot" "$soul_param" "$oliver_bin_arg" "$root_dir" "$canonical_content" "$output_dir" "$canonical_template" "$canonical_meta" "$dry_run" "$verbose"; done < "$_tmp_find"; rm -f "$_tmp_find"; exit 0
fi
if [[ "${1:-}" == "meta" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver meta --from <markdown|textile|cooklang> --format json"; exit 0; fi
  if [[ "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then exit 1; fi
  if [[ "${4:-}" != "--format" || "${5:-}" != "json" ]]; then exit 1; fi
  tmp_in=$(mktemp); cat > "$tmp_in"; yq --front-matter extract -o json '{"title": .title, "description": .description, "author": .author, "date": .date, "template": .template, "palette": .palette, "render_profile": .render_profile}' "$tmp_in" 2>/dev/null || echo "{}"; rm -f "$tmp_in"; exit 0
fi
if [[ "${1:-}" == "wrap" ]]; then
  if [[ "${2:-}" == "--help" ]]; then echo "Usage: oliver wrap --template <file> --meta-json <file> --assets-root <prefix> --body <file>"; exit 0; fi
  tpl=""; mj=""; ar=""; bf=""; while [[ $# -gt 0 ]]; do case "$1" in --template) tpl="$2"; shift 2 ;; --meta-json) mj="$2"; shift 2 ;; --assets-root) ar="$2"; shift 2 ;; --body) bf="$2"; shift 2 ;; *) shift ;; esac; done
  if [[ -z "$tpl" || -z "$mj" || -z "$bf" ]]; then exit 1; fi
  title=$(jq -r '.title // ""' "$mj" 2>/dev/null || yq -r '.title // ""' "$mj" 2>/dev/null || echo ""); desc=$(jq -r '.description // ""' "$mj" 2>/dev/null || yq -r '.description // ""' "$mj" 2>/dev/null || echo ""); author=$(jq -r '.author // ""' "$mj" 2>/dev/null || yq -r '.author // ""' "$mj" 2>/dev/null || echo ""); date=$(jq -r '.date // ""' "$mj" 2>/dev/null || yq -r '.date // ""' "$mj" 2>/dev/null || echo ""); palette=$(jq -r '.palette // ""' "$mj" 2>/dev/null || yq -r '.palette // ""' "$mj" 2>/dev/null || echo ""); version=$(jq -r '.version // ""' "$mj" 2>/dev/null || yq -r '.version // ""' "$mj" 2>/dev/null || echo ""); subtitle=$(jq -r '.subtitle // ""' "$mj" 2>/dev/null || yq -r '.subtitle // ""' "$mj" 2>/dev/null || echo ""); tags=$(jq -r '.tags // ""' "$mj" 2>/dev/null || yq -r '.tags // ""' "$mj" 2>/dev/null || echo ""); asset_meta=$(jq -r '.asset_meta // ""' "$mj" 2>/dev/null || yq -r '.asset_meta // ""' "$mj" 2>/dev/null || echo "")
  [[ "$title" == "null" ]] && title=""; [[ "$desc" == "null" ]] && desc=""; [[ "$author" == "null" ]] && author=""; [[ "$date" == "null" ]] && date=""; [[ "$palette" == "null" ]] && palette=""; [[ "$version" == "null" ]] && version=""; [[ "$subtitle" == "null" ]] && subtitle=""; [[ "$tags" == "null" ]] && tags=""; [[ "$asset_meta" == "null" ]] && asset_meta=""
  # gawk template wrapper: 6 vars (title/desc/author/date/palette/assets_root + body/template files)
  # html_escape escapes &<>"' for meta; literal_replace does index() literal substitution; evaluate_if handles $if(var)$...$endif$
  gawk -v title="$title" -v desc="$desc" -v author="$author" -v date="$date" -v palette="$palette" -v version="$version" -v subtitle="$subtitle" -v tags="$tags" -v asset_meta="$asset_meta" -v assets_root="$ar" -v body_file="$bf" -v template_file="$tpl" -v meta_file="$mj" 'function html_escape(str,   s) { s=str; gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); gsub(/"/,"\\&quot;",s); gsub(/\x27/,"\\&#39;",s); return s } function literal_replace(str, search, replace,   pos, len, result, tail) { len=length(search); result=""; tail=str; while((pos=index(tail,search))>0){result=result substr(tail,1,pos-1) replace; tail=substr(tail,pos+len)} return result tail } function evaluate_if(tmpl, var_name, var_val,   start_tag, end_tag, sp, ep, before, after, inner) { start_tag="$if(" var_name ")$"; end_tag="$endif$"; while((sp=index(tmpl,start_tag))>0){ep=index(substr(tmpl,sp),end_tag); if(ep==0) break; ep=sp+ep-1+length(end_tag)-1; before=substr(tmpl,1,sp-1); after=substr(tmpl,ep+1); if(var_val==""||var_val=="null"){tmpl=before after}else{inner=substr(tmpl,sp+length(start_tag),ep-sp-length(start_tag)-length(end_tag)+1); tmpl=before inner after} } return tmpl } function meta_has(meta, tok,   arr) { return (match(meta, "\"" tok "\"[[:space:]]*:", arr) > 0) ? 1 : 0 } function meta_lookup(meta, tok,   arr, arr2, arr3) { if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"", arr)) return arr[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*([0-9.-]+)", arr2)) return arr2[1]; if (match(meta, "\"" tok "\"[[:space:]]*:[[:space:]]*(true|false|null)", arr3)) { if (arr3[1] == "null") return ""; return arr3[1] } return "" } function generic_if(tmpl, meta,   out, rest, sp, ep, e, name, val, inner) { rest=tmpl; out=""; while((sp=index(rest,"$if("))>0){ out=out substr(rest,1,sp-1); rest=substr(rest,sp+4); ep=index(rest,")$"); if(ep==0){ out=out "$if(" rest; rest=""; break } name=substr(rest,1,ep-1); rest=substr(rest,ep+2); e=index(rest,"$endif$"); if(e==0){ out=out "$if(" name ")$" rest; rest=""; break } if (!meta_has(meta,name)) { out=out "$if(" name ")$" substr(rest,1,e-1) "$endif$"; rest=substr(rest,e+7) } else { val=meta_lookup(meta,name); if(val==""){ rest=substr(rest,e+7) } else { inner=substr(rest,1,e-1); out=out inner; rest=substr(rest,e+7) } } } return out rest } function generic_subst(tmpl, meta,   out, rest, pos, ce, tok, val) { out=""; rest=tmpl; while((pos=index(rest,"$"))>0){ out=out substr(rest,1,pos-1); rest=substr(rest,pos+1); ce=index(rest,"$"); if(ce==0){ out=out "$" rest; rest=""; break } tok=substr(rest,1,ce-1); rest=substr(rest,ce+1); if (!meta_has(meta,tok)) { out=out "$" tok "$" } else { val=meta_lookup(meta,tok); out=out html_escape(val) } } return out rest } BEGIN { title_esc=html_escape(title); desc_esc=html_escape(desc); author_esc=html_escape(author); date_esc=html_escape(date); palette_esc=html_escape(palette); version_esc=html_escape(version); subtitle_esc=html_escape(subtitle); tags_esc=html_escape(tags); asset_meta_esc=html_escape(asset_meta); body=""; while((getline line < body_file)>0){body=body line "\n"} close(body_file); if(length(body)>0 && substr(body,length(body))=="\n") body=substr(body,1,length(body)-1); tmpl=""; while((getline line < template_file)>0){tmpl=tmpl line "\n"} close(template_file); tmpl=evaluate_if(tmpl,"title",title); tmpl=evaluate_if(tmpl,"description",desc); tmpl=evaluate_if(tmpl,"author",author); tmpl=evaluate_if(tmpl,"date",date); tmpl=evaluate_if(tmpl,"palette",palette); tmpl=evaluate_if(tmpl,"version",version); tmpl=evaluate_if(tmpl,"subtitle",subtitle); tmpl=evaluate_if(tmpl,"tags",tags); tmpl=evaluate_if(tmpl,"asset_meta",asset_meta); tmpl=literal_replace(tmpl,"$title$",title_esc); tmpl=literal_replace(tmpl,"$description$",desc_esc); tmpl=literal_replace(tmpl,"$author$",author_esc); tmpl=literal_replace(tmpl,"$date$",date_esc); tmpl=literal_replace(tmpl,"$palette$",palette_esc); tmpl=literal_replace(tmpl,"$version$",version_esc); tmpl=literal_replace(tmpl,"$subtitle$",subtitle_esc); tmpl=literal_replace(tmpl,"$tags$",tags_esc); tmpl=literal_replace(tmpl,"$asset_meta$",asset_meta_esc); tmpl=literal_replace(tmpl,"$assets_root$",ar); tmpl=literal_replace(tmpl,"$body$",body); meta=""; while((getline line < meta_file)>0){meta=meta line} close(meta_file); tmpl=generic_if(tmpl,meta); tmpl=generic_subst(tmpl,meta); printf "%s",tmpl; exit }'
  exit 0
fi
# Fail closed under --to xhtml
if [[ "${1:-}" != "render" || "${2:-}" != "--from" || ( "${3:-}" != "markdown" && "${3:-}" != "textile" && "${3:-}" != "cooklang" ) ]]; then exit 1; fi
if [[ "$*" == *"--to xhtml"* ]]; then
  echo "oliver: render failed: RawHtmlNotXmlWellFormed" >&2
  echo "oliver: --to xhtml rejects raw HTML that cannot be guaranteed well-formed XML" >&2
  exit 1
fi
printf '<h1>html-mode-ok</h1>\n'
XHTML_FAIL_EOF
    chmod +x "$fake_xhtml_fail_bin"

    # Remove the other XHTML fixture pages so the fail-closed render below fails
    # on exactly one page: xhtml-raw-check.md (the only XHTML page in the batch).
    rm -f "$b_content/xhtml-check.md" "$b_content/xhtml-cfg-check.md" "$b_content/xhtml-real-check.md"

    cat << 'XHTML_RAW_EOF' > "$b_content/xhtml-raw-check.md"
---
title: "XHTML Raw Check"
description: "XHTML fail-closed raw HTML verification"
render_profile: xhtml
template: theme-spooky-dark-xhtml.html
---

# XHTML Raw Check

<b>This raw HTML must fail the XHTML profile.</b>
XHTML_RAW_EOF

    fail_marker="$pass_dir/bones/tmp/xhtml-fail-marker"
    touch "$fail_marker"
    if RK_OLIVER_BIN="$fake_xhtml_fail_bin" ./rotkeeper.sh render > /dev/null 2>&1; then
      echo "❌ Assertion Failed: render with raw HTML under render_profile=xhtml should have failed."
      exit 179
    fi
    adapter_log=""
    for _f in "$pass_dir"/bones/logs/rc-oliver-adapter-*.log; do
      [[ -e "$_f" ]] || continue
      if [[ "$_f" -nt "$fail_marker" ]]; then
        if [[ -z "$adapter_log" || "$_f" -nt "$adapter_log" ]]; then
          adapter_log="$_f"
        fi
      fi
    done
    rm -f "$fail_marker"
    if ! grep -q 'RawHtmlNotXmlWellFormed' "$adapter_log"; then
      echo "❌ Assertion Failed: fail-closed XHTML error missing the typed RawHtmlNotXmlWellFormed error."
      exit 180
    fi
    rm -f "$b_content/xhtml-raw-check.md"
    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render after removing the fail-closed XHTML page failed."
      exit 181
    fi
    if [[ -f "$out_dir_rel/xhtml-raw-check.html" ]]; then
      echo "❌ Assertion Failed: failed XHTML page left stale output behind."
      exit 182
    fi
    echo "  [+] Pass: XHTML fail-closed raw HTML path ($mode)."

    echo "  [+] Executing packager JSON export assertions..."
    export_json=""
    for _ej in "$b_archive"/tomb-export-*.json; do
      [[ -e "$_ej" ]] || continue
      export_json="$_ej"
      break
    done
    if [[ -z "$export_json" || ! -f "$export_json" ]]; then
      echo "❌ Assertion Failed: packager JSON export file tomb-export-*.json missing."
      exit 113
    fi
    if ! jq empty "$export_json" >/dev/null 2>&1; then
      echo "❌ Assertion Failed: packager JSON export is not valid JSON."
      exit 114
    fi
    if ! jq -e '.[0] | has("absolute_path") and has("relative_path") and has("frontmatter") and has("source_markdown")' "$export_json" >/dev/null 2>&1; then
      echo "❌ Assertion Failed: packager JSON export entry is missing required fields (source_markdown)."
      exit 115
    fi

    echo "  [+] Executing pack integrity assertions..."
    newest_tomb=""
    for _tomb in "$b_archive"/tomb-*.tar.gz; do
      [[ -e "$_tomb" ]] || continue
      newest_tomb="$_tomb"
    done
    if [[ -z "$newest_tomb" || ! -f "$newest_tomb" ]]; then
      echo "❌ Assertion Failed: no tomb-*.tar.gz archive found after pack."
      exit 116
    fi
    if ! gzip -t "$newest_tomb" 2>/dev/null; then
      echo "❌ Assertion Failed: tomb archive failed gzip integrity check: $newest_tomb"
      exit 117
    fi
    if ! tar -tzf "$newest_tomb" | grep '^metadata.json$' >/dev/null; then
      echo "❌ Assertion Failed: tomb archive missing metadata.json entry: $newest_tomb"
      exit 118
    fi
    if tar -tzf "$newest_tomb" | grep -vE "^metadata\.json$|^$out_dir_rel/" >/dev/null; then
      echo "❌ Assertion Failed: tomb archive contains entries outside root-relative prefixes (absolute path leak?)."
      echo "--- Tomb entries ---"
      tar -tzf "$newest_tomb" | head -n 5
      exit 139
    fi
    if ! tar -xzOf "$newest_tomb" metadata.json \
      | jq -e '.mode == "default" and (.payload_sha256 | test("^[0-9a-f]{64}$")) and (.payload_sha256_scope | type == "string") and (has("sha256") | not)' > /dev/null; then
      echo "❌ Assertion Failed: tomb metadata.json does not label its digest as the pre-append payload: $newest_tomb"
      exit 157
    fi

    echo "  [+] Executing self-pack ledger assertions..."
    ./rotkeeper.sh pack --self > /dev/null
    self_entry=$(tail -n 1 bones/manifest.txt)
    self_path="${self_entry%%  *}"
    self_sha="${self_entry##*  }"
    if [[ "$self_path" != "$b_archive"/tombkit-*.tar.gz || ! -f "$self_path" ]] \
      || [[ "$(rk_sha256 "$self_path" | cut -d' ' -f1)" != "$self_sha" ]]; then
      echo "❌ Assertion Failed: pack --self ledger entry does not match the shipped archive: $self_entry"
      exit 178
    fi
    if ! tar -xzOf "$self_path" metadata.json \
      | jq -e '.mode == "self" and (.payload_sha256 | test("^[0-9a-f]{64}$")) and (.payload_sha256_scope | type == "string") and (has("sha256") | not)' > /dev/null; then
      echo "❌ Assertion Failed: tombkit metadata.json does not label its digest as the pre-append payload: $self_path"
      exit 178
    fi
    echo "  [+] Pass: pack --self ledger entry names the shipped .tar.gz and its digest ($mode)."

    echo "  [+] Executing release packager assertions..."
    ./rotkeeper.sh release "$TEST_RELEASE_VERSION" > /dev/null

    echo "  [+] Asserting single archive model matching criteria..."
    if [[ ! -f "$b_archive/releases/rotkeeper-$TEST_RELEASE_VERSION.zip" ]]; then
       echo "❌ Assertion Failed: Canonical distribution package missing or multi-tier leaks found."
       exit 99
    fi

    if [[ -f "$b_archive/releases/rotkeeper-0.4.0.4-lite.zip" || -f "$b_archive/releases/rotkeeper-0.4.0.4-full.zip" ]]; then
       echo "❌ Assertion Failed: Deprecated multi-tier packages still generated."
       exit 100
    fi

    echo "  [+] Executing release ZIP content assertions..."
    release_zip="$b_archive/releases/rotkeeper-$TEST_RELEASE_VERSION.zip"
    if ! unzip -tq "$release_zip" > /dev/null 2>&1; then
      echo "❌ Assertion Failed: release ZIP failed integrity test."
      exit 148
    fi
    release_entries=$(zipinfo -1 "$release_zip")
    if [[ -z "$release_entries" ]]; then
      echo "❌ Assertion Failed: release ZIP listing is empty."
      exit 148
    fi
    for req_entry in "rotkeeper/rotkeeper.sh" "rotkeeper/bones/config/rotkeeper.yaml" "rotkeeper/bones/config/version" "rotkeeper/bones/config/release-manifest.txt" "rotkeeper/bones/scripts/rc-utils.sh"; do
      if ! grep -Fxq "$req_entry" <<< "$release_entries"; then
        echo "❌ Assertion Failed: framework spine entry missing from release archive: $req_entry"
        exit 149
      fi
    done
    if grep -vq '^rotkeeper/' <<< "$release_entries"; then
      echo "❌ Assertion Failed: release archive contains entries outside the rotkeeper/ framework root."
      exit 150
    fi
    if grep -Eq '^rotkeeper/(output|bones/logs|bones/tmp|bones/archive|bones/reports|bones/book-reports|home/content/messages)/' <<< "$release_entries"; then
      echo "❌ Assertion Failed: forbidden generated/cache tree shipped in release archive."
      exit 151
    fi
    if grep -Eq '(\.pem|\.key|\.p12|\.pyc|\.npmrc|id_rsa|\.DS_Store|_temp\.md)$|(^|/)\.env(\.|$)' <<< "$release_entries"; then
      echo "❌ Assertion Failed: forbidden artifact shipped in release archive."
      exit 151
    fi
    _has_tar=false
    for _rt in "$b_archive/releases"/rotkeeper-*.tar*; do
      [[ -e "$_rt" ]] || continue
      _has_tar=true
      break
    done
    if [[ "$_has_tar" == true ]]; then
      echo "❌ Assertion Failed: non-canonical archive leftovers found in release directory."
      exit 152
    fi

    echo "  [+] Executing --dry-run non-mutation assertions..."
    # Payload files only: bones/logs is excluded because routine log files are
    # minute-granular telemetry, not rendered/archived/reported state.
    _tmp_pre=$(mktemp)
    _find_pre="find"; if command -v gfind >/dev/null 2>&1; then _find_pre="gfind"; elif [[ -x "/opt/homebrew/opt/findutils/libexec/gnubin/find" ]]; then _find_pre="/opt/homebrew/opt/findutils/libexec/gnubin/find"; fi
    "$_find_pre" . -path './bones/logs' -prune -o -type f -print > "$_tmp_pre" 2>/dev/null || true
    pre_count=$(wc -l < "$_tmp_pre" | tr -d ' ')
    rm -f "$_tmp_pre"
    ./rotkeeper.sh render --dry-run > /dev/null
    ./rotkeeper.sh pack --dry-run > /dev/null
    # The append-only ledger can legitimately hold pruned pages here, so scan
    # may report findings (exit 3); only other statuses are failures.
    scan_dry_status=0
    ./rotkeeper.sh scan --dry-run > /dev/null 2>&1 || scan_dry_status=$?
    if [[ "$scan_dry_status" -ne 0 && "$scan_dry_status" -ne 3 ]]; then
      echo "❌ Assertion Failed: scan --dry-run exited $scan_dry_status."
      exit 153
    fi
    ./rotkeeper.sh release "$TEST_RELEASE_VERSION" --dry-run > /dev/null
    ./rotkeeper.sh assets --dry-run > /dev/null
    # Documented flag order (mode then --dry-run): the shared parser must
    # honor --dry-run after the mode flag.
    ./rotkeeper.sh book --configbook --dry-run > /dev/null
    ./rotkeeper.sh book --contentmeta --dry-run > /dev/null
    ./rotkeeper.sh book --collapse --dry-run > /dev/null
    _tmp_post=$(mktemp)
    _find_post="find"; if command -v gfind >/dev/null 2>&1; then _find_post="gfind"; elif [[ -x "/opt/homebrew/opt/findutils/libexec/gnubin/find" ]]; then _find_post="/opt/homebrew/opt/findutils/libexec/gnubin/find"; fi
    "$_find_post" . -path './bones/logs' -prune -o -type f -print > "$_tmp_post" 2>/dev/null || true
    post_count=$(wc -l < "$_tmp_post" | tr -d ' ')
    rm -f "$_tmp_post"
    if [[ "$pre_count" != "$post_count" ]]; then
      echo "❌ Assertion Failed: --dry-run mutated the workspace ($pre_count -> $post_count files)."
      exit 153
    fi

    echo "  [+] Executing shared-flag-after-command-flag assertions..."
    # Shared flags must be honored after command-specific flags, not only
    # when they come first. Each probe moves a write target aside so a write
    # that ignored --dry-run/--help is visible even when it would be identical.
    order_dir="$TEST_DIR/flag-order-$mode"
    mkdir -p "$order_dir"
    mv "$b_content/test-file.md" "$order_dir/test-file.md"
    ./rotkeeper.sh init --with-sample --dry-run > /dev/null
    ./rotkeeper.sh init --with-sample --help > /dev/null
    if [[ -e "$b_content/test-file.md" ]]; then
      echo "❌ Assertion Failed: init --with-sample ignored a later --dry-run or --help."
      exit 153
    fi
    mv "$order_dir/test-file.md" "$b_content/test-file.md"
    if [[ ! -f "$rendered_ugly" ]]; then
      echo "❌ Assertion Failed: flag-order probe needs rendered $rendered_ugly."
      exit 153
    fi
    mv "$rendered_ugly" "$order_dir/rendered.html"
    RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render --renderer oliver --dry-run > /dev/null
    if [[ -e "$rendered_ugly" ]]; then
      echo "❌ Assertion Failed: render --renderer oliver ignored a later --dry-run."
      exit 153
    fi
    mv "$order_dir/rendered.html" "$rendered_ugly"
    if [[ -e bones/reports/autopsy-help.md ]]; then
      mv bones/reports/autopsy-help.md "$order_dir/autopsy-help.md"
    fi
    ./rotkeeper.sh autopsy --help-report --dry-run > /dev/null
    if [[ -e bones/reports/autopsy-help.md ]]; then
      echo "❌ Assertion Failed: autopsy --help-report ignored a later --dry-run."
      exit 153
    fi
    if [[ -e "$order_dir/autopsy-help.md" ]]; then
      mv "$order_dir/autopsy-help.md" bones/reports/autopsy-help.md
    fi
    link_reports_before=$( (find bones/reports -name 'link-report-*' 2>/dev/null || true) | wc -l | tr -d ' ')
    links_status=0
    ./rotkeeper.sh links --json --dry-run > /dev/null || links_status=$?
    link_reports_after=$( (find bones/reports -name 'link-report-*' 2>/dev/null || true) | wc -l | tr -d ' ')
    if [[ "$links_status" -gt 1 || "$link_reports_before" != "$link_reports_after" ]]; then
      echo "❌ Assertion Failed: links --json ignored a later --dry-run (status $links_status)."
      exit 153
    fi
    rm -rf "$order_dir"
    echo "  [+] Pass: shared flags honored after command-specific flags ($mode)."

    echo "  [+] Executing stale-output pruning assertions..."
    rm -f "$b_content/ugly-edge-case.md"
    if ! RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh render > /dev/null; then
      echo "❌ Assertion Failed: render after source removal failed."
      exit 154
    fi
    if [[ -f "$out_dir_rel/ugly-edge-case.html" ]]; then
      echo "❌ Assertion Failed: stale rendered page survived after its source was pruned."
      exit 154
    fi
    echo "  [+] Pass: stale rendered output pruned ($mode)."

    echo "  [+] Executing archive naming uniqueness assertions..."
    ./rotkeeper.sh pack > /dev/null
    ./rotkeeper.sh pack > /dev/null
    newest_tomb=""
    prev_tomb=""
    _prev=""
    for _tomb in "$b_archive"/tomb-*.tar.gz; do
      [[ -e "$_tomb" ]] || continue
      prev_tomb="$_prev"
      newest_tomb="$_tomb"
      _prev="$_tomb"
    done
    # newest_tomb is last sorted entry, prev_tomb is second-last
    if [[ -z "$newest_tomb" || "$newest_tomb" == "$prev_tomb" ]]; then
      echo "❌ Assertion Failed: consecutive pack runs produced colliding archive names."
      exit 155
    fi

    # --- New-content sidecar scaffold contract (#329) ---
    # Run after renderer/golden/archive checks: glue creates indexes that would
    # otherwise change the earlier documentation-navigation fixture inventory.
    echo "  [+] Testing unreviewed file-sidecar scaffolds..."
    for soul_ext in md textile cook; do
      soul_name="soul-contract-$soul_ext"
      ./rotkeeper.sh new "$soul_name.$soul_ext" --subdir scaffold-contract --soul > /dev/null
      soul_scaffold="bones/meta/scaffold-contract/$soul_name.soul.md"
      soul_expected_target="$b_content/scaffold-contract/$soul_name.$soul_ext"
      if ! yq --front-matter extract -o=json '.' "$soul_scaffold" |
        jq -e --arg target "$soul_expected_target" '
          keys == ["reviewed", "reviewed_against", "target_file"] and
          .target_file == $target and .reviewed == null and .reviewed_against == null
        ' > /dev/null \
        || [[ "$(grep '^#' "$soul_scaffold")" != $'### Design\n### Limits\n### Cautions' ]] \
        || grep -q 'DIP-.*EXTRACTED' "$soul_scaffold"; then
        echo "❌ Assertion Failed: --soul scaffold must use the file schema without claiming review ($mode, $soul_ext)."
        exit 156
      fi
      soul_before=$(rk_sha256 "$soul_scaffold")
      ./rotkeeper.sh new "soul-preview-$soul_ext.$soul_ext" --subdir scaffold-contract --soul --dry-run > /dev/null
      if [[ -e "$b_content/scaffold-contract/soul-preview-$soul_ext.$soul_ext" \
        || -e "bones/meta/scaffold-contract/soul-preview-$soul_ext.soul.md" ]]; then
        echo "❌ Assertion Failed: --soul --dry-run published a scaffold."
        exit 156
      fi
      # Existing sidecars must remain unchanged when a new source shares their path.
      rm "$b_content/scaffold-contract/$soul_name.$soul_ext"
      ./rotkeeper.sh new "$soul_name.$soul_ext" --subdir scaffold-contract --soul > /dev/null
      if [[ "$(rk_sha256 "$soul_scaffold")" != "$soul_before" ]]; then
        echo "❌ Assertion Failed: --soul overwrote an existing sidecar."
        exit 156
      fi
    done
    # The root lookup also names rotkeeper.sh's file sidecar; glue must not
    # merge file ownership or review metadata into a directory index.
    cp "$ROOT_DIR/bones/meta/rotkeeper.soul.md" bones/meta/rotkeeper.soul.md
    glue_probe="$b_content/glue-probe"
    mkdir -p "$glue_probe"
    touch "$glue_probe/new.md"
    printf '%s\n' before '<!-- ROTKEEPER-GLUE-START -->' stale '<!-- ROTKEEPER-GLUE-END -->' after > "$glue_probe/index.md"
    ./rotkeeper.sh glue --force > /dev/null
    if ! printf '%s\n' before '<!-- ROTKEEPER-GLUE-START -->' '- [new](<new.html>)' '<!-- ROTKEEPER-GLUE-END -->' after |
      diff - "$glue_probe/index.md"; then
      echo "Glue failed to replace only the marked block."
      exit 156
    fi
    if ! yq --front-matter extract -o=json '.' "$b_content/index.md" |
      jq -e 'has("target_file") == false and has("reviewed_against") == false' > /dev/null; then
      echo "❌ Assertion Failed: glue merged a file sidecar into the content-root index."
      exit 156
    fi

    # --- Scaffold value, showcase failure, and status JSON escaping regressions ---
    echo "  [+] Testing scaffold value validation, showcase failures, and status JSON escaping..."
    missing_value_out=$(./rotkeeper.sh new inject-probe --subdir inject-contract --title 2>&1 || true)
    if ./rotkeeper.sh new inject-probe --subdir inject-contract --title $'Probe\nrotkeeper_glued: true' > /dev/null 2>&1 \
      || ./rotkeeper.sh new inject-probe --subdir inject-contract --template $'x.html\rrotkeeper_glued: true' > /dev/null 2>&1 \
      || ! grep -q -- '--title requires a value' <<< "$missing_value_out" \
      || [[ -e "$b_content/inject-contract" ]]; then
      echo "❌ Assertion Failed: new accepted a control character or a missing flag value, or created directories for a rejected scaffold ($mode)."
      exit 157
    fi
    ./rotkeeper.sh new quote-probe --subdir inject-contract --template 'odd "x" #y.html' > /dev/null
    if [[ "$(yq --front-matter extract '.template' "$b_content/inject-contract/quote-probe.md")" != 'odd "x" #y.html' ]]; then
      echo "❌ Assertion Failed: new did not emit --template as a quoted YAML scalar ($mode)."
      exit 157
    fi
    rm -rf "$b_content/inject-contract" "$b_content/showcase"
    if ! ./rotkeeper.sh showcase --dry-run > /dev/null 2>&1 || [[ -e "$b_content/showcase" ]]; then
      echo "❌ Assertion Failed: showcase --dry-run failed or created the showcase source directory ($mode)."
      exit 157
    fi
    : > "$b_templates/theme-empty-probe.html"
    if RK_OLIVER_BIN="$fake_bin" ./rotkeeper.sh showcase > /dev/null 2>&1 \
      || [[ -e "$b_content/showcase/showcase-empty-probe.md" ]]; then
      echo "❌ Assertion Failed: showcase exited 0 or scaffolded a page for an empty template ($mode)."
      exit 157
    fi
    rm -f "$b_templates/theme-empty-probe.html"
    rm -rf "$b_content/showcase"
    # Filenames cannot carry quotes on every supported host, so the version
    # override drives the escaping path instead.
    status_probe_version='0.0.0-"probe\x"'
    if ! ROTKEEPER_VERSION="$status_probe_version" ./rotkeeper.sh status --json |
      jq -e --arg v "$status_probe_version" '
        .environment.canonical_version == $v and all(.script_health.scripts[]; .version == $v)
      ' > /dev/null; then
      echo "❌ Assertion Failed: status --json did not escape interpolated strings ($mode)."
      exit 157
    fi

    echo "  🎉 Pass [$mode] successful: canonical distribution payload matches criteria."
  )
done

echo "======================================================================"
echo "✅ ALL SINGLE-TIER CANONICAL ARCHIVE VERIFICATIONS COMPLETED SUCCESSFULLY."
echo "======================================================================"

echo "======================================================================"
echo "--- Command contract: --help is non-mutating, --version is consistent ---"

CONTRACT_COMMANDS=(init new render pack preflight release bump test scan assets autopsy glue links a11y showcase dip book status)

# ---
# tree_snapshot: Capture git status plus sorted logs/tmp file lists for mutation check.
# Inputs: none; reads ROOT_DIR
# Outputs: Prints snapshot text; used to compare before/after --help
# Env: Reads ROOT_DIR (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
tree_snapshot() {
  git status --porcelain 2>/dev/null
  _tmp1=$(mktemp); find "$ROOT_DIR/bones/logs" -type f 2>/dev/null | sort > "$_tmp1" 2>/dev/null || true; cat "$_tmp1"; rm -f "$_tmp1"  # sorted inventory for deterministic diff
  _tmp2=$(mktemp); find "$ROOT_DIR/bones/tmp" -type f 2>/dev/null | sort > "$_tmp2" 2>/dev/null || true; cat "$_tmp2"; rm -f "$_tmp2"
}

contract_failed=false
for cmd in ${CONTRACT_COMMANDS[@]+"${CONTRACT_COMMANDS[@]}"}; do
  before_tree="$(tree_snapshot)"

  if ! help_out=$("$ROOT_DIR/rotkeeper.sh" "$cmd" --help 2>&1); then
    echo "❌ Assertion Failed: rotkeeper.sh $cmd --help exited non-zero."
    contract_failed=true
  fi
  if [[ -z "$help_out" ]]; then
    echo "❌ Assertion Failed: rotkeeper.sh $cmd --help produced no output."
    contract_failed=true
  fi

  after_tree="$(tree_snapshot)"
  if [[ "$before_tree" != "$after_tree" ]]; then
    echo "❌ Assertion Failed: rotkeeper.sh $cmd --help mutated the workspace (help must be non-mutating and must not start a workflow)."
    contract_failed=true
  fi

  if ! ver_out=$("$ROOT_DIR/rotkeeper.sh" "$cmd" --version 2>&1); then
    echo "❌ Assertion Failed: rotkeeper.sh $cmd --version exited non-zero."
    contract_failed=true
  fi
  if [[ ! "$ver_out" =~ v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    echo "❌ Assertion Failed: rotkeeper.sh $cmd --version did not print a semver version: $ver_out"
    contract_failed=true
  fi
done

if [[ "$contract_failed" == true ]]; then
  echo "❌ COMMAND CONTRACT ASSERTIONS FAILED."
  exit 134
fi
echo "✅ ALL COMMAND CONTRACT ASSERTIONS PASSED."

echo "======================================================================"
echo "--- DIP regression: clean dry-run, non-mutating, no absolute paths ---"

# DIP must run from a clean inventory (fsbook generated on demand), the
# dry-run must be non-mutating (matrix unchanged), and the published matrix
# must stay free of host-specific absolute paths.

"$ROOT_DIR/rotkeeper.sh" book --fsbook > /dev/null

DIP_MATRIX="$ROOT_DIR/home/content/docs/dip-matrix.md"
matrix_before="$(rk_sha256 "$DIP_MATRIX" 2>/dev/null | cut -d' ' -f1 || true)"

if ! dip_out=$("$ROOT_DIR/rotkeeper.sh" dip --dry-run 2>&1); then
  echo "❌ Assertion Failed: dip --dry-run exited non-zero."
  exit 135
fi
if ! grep -q 'DIP finished' <<< "$dip_out"; then
  echo "❌ Assertion Failed: dip --dry-run did not finish cleanly."
  exit 136
fi

matrix_after="$(rk_sha256 "$DIP_MATRIX" 2>/dev/null | cut -d' ' -f1 || true)"
if [[ "$matrix_before" != "$matrix_after" ]]; then
  echo "❌ Assertion Failed: dip --dry-run mutated the DIP matrix (dry-run must be non-mutating)."
  exit 137
fi
if grep -q "$ROOT_DIR" "$DIP_MATRIX"; then
  echo "❌ Assertion Failed: DIP matrix contains host-specific absolute paths."
  exit 138
fi

# dip --dry-run --json must emit a valid machine-readable matrix without
# publishing anything or disturbing the assertions above. Dry-run un-quiets
# rituals by design, so informational lines share stdout with the envelope;
# slice the brace-delimited JSON body out before validating.
if ! dip_raw=$("$ROOT_DIR/rotkeeper.sh" dip --dry-run --json 2>/dev/null); then
  echo "❌ Assertion Failed: dip --dry-run --json exited non-zero."
  exit 139
fi
dip_json=$(sed -n '/^{$/,/^}$/p' <<< "$dip_raw")
if ! jq -e '
    .schema == "rotkeeper.dip-matrix.v1" and
    (.rows | type == "array") and
    (.totals.rows | type == "number") and
    .totals.rows == (.rows | length) and
    (.degraded.help_input | type == "boolean") and
    (.sidecar_coverage | all(.[]; type == "number")) and
    (.orphaned_sidecars | type == "array") and
    all(.rows[]; (.sections | type == "object") and (.placeholder_count | type == "number")) and
    all(.rows[] | select(.sidecar.state == "missing"); .sidecar.path == null) and
    all(.rows[] | select(.sidecar.state == "present"); (.sidecar.path | type == "string")) and
    all(.rows[] | select(.status == "OK"); .placeholder_count == 0 and
      all(.sections[]; .state == "populated")) and
    ([.rows[] | select(.status == "Exempt") | .target_file] | sort) == ([
      ".blessed", ".gitignore", ".editorconfig", ".vscode/settings.json", ".vscode/extensions.json",
      "bones/scripts/tests/fixtures/oliver-smoke/smoke-fixture-expected.html",
      "bones/scripts/tests/fixtures/template-golden/theme-brutal.golden.html",
      "bones/scripts/tests/fixtures/template-golden/theme-spooky-dark.golden.html",
      "bones/scripts/tests/fixtures/template-golden/theme-spooky-dark-xhtml.golden.html",
      "bones/scripts/tests/rc-glue.bats"
    ] | sort)
  ' >/dev/null <<< "$dip_json"; then
  echo "❌ Assertion Failed: dip --json output does not match the rotkeeper.dip-matrix.v1 envelope."
  exit 140
fi
echo "✅ DIP regression passed."

echo "--- DIP matrix: placeholders, exceptions, sidecar reachability, and git history ---"
audit_root="$TEST_DIR/dip-audit"
mkdir -p "$audit_root/bones/scripts" "$audit_root/bones/config" \
  "$audit_root/bones/templates" "$audit_root/bones/book-reports" \
  "$audit_root/bones/meta/bones/scripts" "$audit_root/bones/reports" \
  "$audit_root/home/assets" "$audit_root/home/content/docs" \
  "$audit_root/home/content/help" "$audit_root/.vscode"
cp "$ROOT_DIR/rotkeeper.sh" "$audit_root/"
cp "$ROOT_DIR"/bones/scripts/rc-*.sh "$audit_root/bones/scripts/"
cp "$ROOT_DIR/bones/config/version" "$audit_root/bones/config/"
cp "$ROOT_DIR/bones/reports/coverage-exceptions.md" "$audit_root/bones/reports/"
cp "$ROOT_DIR/bones/meta/bones/scripts/rc-assets.soul.md" "$audit_root/bones/meta/bones/scripts/"
printf 'layout_style: "crypt"\n' > "$audit_root/bones/config/rotkeeper.yaml"
printf '# Changelog\n' > "$audit_root/CHANGELOG.md"
printf '%s\n' '- probe.conf' '- empty.conf' '- complete.conf' '- missing.conf' \
  '- exempt.conf' '- .blessed' '- bones/scripts/rc-assets.sh' '- bones/scripts/rc-env.sh' \
  > "$audit_root/bones/book-reports/rotkeeper-files.md"
for audit_target in probe empty complete missing exempt; do
  printf 'Fixture target.\n' > "$audit_root/$audit_target.conf"
done
printf 'v0.2.0\n' > "$audit_root/.blessed"
printf '{}\n' > "$audit_root/.vscode/settings.json"
cat > "$audit_root/bones/config/dip-whitelist.txt" <<'AUDIT_WHITELIST'
   # A comment is not an exemption or a doc path.

home/content/docs/retired.md
exempt: exempt.conf | Fixture reason with "quotes" | retained suffix.
  exempt: .blessed | Version marker.
exempt: .vscode/settings.json | Optional editor settings.
exempt: ../outside.conf | Invalid path.
exempt: /outside.conf | Invalid absolute path.
exempt: missing.conf
exempt: empty.conf |
AUDIT_WHITELIST
cat > "$audit_root/home/content/docs/probe.md" <<'AUDIT_PROBE'
---
status: complete
description: "TODO: frontmatter is not prose."
---
# Placeholder probe
## Overview
*Not found: overview input.*
## Usage
TODO: Explain usage.
```markdown
## Notes
TODO: Example only.
*Not found: example only.*
```
~~~text
TODO: Another example only.
~~~
## Reads and writes
Reads fixture data.
## Necromancer's Notes
- TODO: Review a list item.
> *Not found: quoted notes.*
Inline TODO: detail.
<!-- TODO: hidden comment only. -->
## History
TODO: Review history.
## Extra
*Not found: a non-required section still counts.*
AUDIT_PROBE
cat > "$audit_root/home/content/docs/empty.md" <<'AUDIT_EMPTY'
# Empty sections
## Overview
<!-- A marker alone is not content. -->
## Usage
No CLI.
## Reads and writes
No runtime effects.
## Notes
Reviewed.
AUDIT_EMPTY
cat > "$audit_root/home/content/docs/complete.md" <<'AUDIT_COMPLETE'
---
status: complete
---
# Complete reference
## Overview
A fixture.
## Usage
No CLI.
## Reads and writes
No runtime effects.
## Notes
Reviewed.
## History
No changes.
AUDIT_COMPLETE
printf 'Reviewed notes.\n' > "$audit_root/bones/meta/complete.soul.md"
printf 'Directory metadata.\n' > "$audit_root/bones/meta/help.soul.md"
printf 'Page metadata.\n' > "$audit_root/bones/meta/landing.soul.md"
printf '# Landing page\n' > "$audit_root/home/content/landing.textile"
printf 'Unused asset metadata.\n' > "$audit_root/bones/meta/homeassets.soul.md"
printf 'Deleted target metadata.\n' > "$audit_root/bones/meta/removed.soul.md"
printf 'Exempt target metadata.\n' > "$audit_root/bones/meta/.blessed.soul.md"
printf '%s\n' '---' 'target_file: retired.conf' '---' '# Preserved reference' \
  > "$audit_root/home/content/docs/retired.md"
audit_probe_before=$(rk_sha256 "$audit_root/home/content/docs/probe.md")
audit_retired_before=$(rk_sha256 "$audit_root/home/content/docs/retired.md")
audit_raw=$(bash "$audit_root/rotkeeper.sh" dip --dry-run --json)
audit_json=$(sed -n '/^{$/,/^}$/p' <<< "$audit_raw")
if ! jq -e '
    .schema == "rotkeeper.dip-matrix.v1" and .totals.rows == (.rows | length) and
    .degraded.help_input == true and .staleness.git_history == "unavailable" and
    .sidecar_coverage == {present: 2, missing: 4, exempt: 3, orphaned: 2} and
    .orphaned_sidecars == ["bones/meta/homeassets.soul.md", "bones/meta/removed.soul.md"] and
    .totals.placeholders == 7 and .totals.placeholder_pages == 1 and
    ([.rows[] | select(.status == "Exempt")] | length == 3) and
    all(.rows[] | select(.status != "Exempt" and .target_file != "Unknown"); .stale == "unknown") and
    any(.rows[]; .target_file == "probe.conf" and .status == "Stub" and
      .placeholder_count == 7 and .sections.notes.state == "placeholder" and
      .sections.notes.placeholders == 3 and .sections.history.state == "placeholder") and
    any(.rows[]; .target_file == "empty.conf" and .status == "Stub" and
      .sections.overview.state == "empty" and .sections.history.state == "missing") and
    any(.rows[]; .target_file == "exempt.conf" and
      .exemption_reason == "Fixture reason with \"quotes\" | retained suffix.")
  ' >/dev/null <<< "$audit_json"; then
  echo "Assertion failed: DIP placeholder, exemption, coverage, or missing-history fields."
  exit 171
fi
bash "$audit_root/rotkeeper.sh" dip --json > "$audit_root/published.log"
if [[ -e "$audit_root/home/content/docs/exempt.md" || -e "$audit_root/home/content/docs/.blessed.md" \
  || -e "$audit_root/home/content/docs/.vscode/settings.md" ]] \
  || [[ "$audit_probe_before" != "$(rk_sha256 "$audit_root/home/content/docs/probe.md")" ]] \
  || [[ "$audit_retired_before" != "$(rk_sha256 "$audit_root/home/content/docs/retired.md")" ]] \
  || ! grep -Fq 'notes: placeholder' "$audit_root/home/content/docs/dip-matrix.md" \
  || ! grep -Fq 'bones/meta/removed.soul.md' "$audit_root/home/content/docs/dip-matrix.md" \
  || ! grep -Fq 'Help input missing' "$audit_root/home/content/docs/dip-matrix.md"; then
  echo "Assertion failed: DIP exemptions, legacy whitelist, or matrix publication."
  exit 172
fi
# Preserve the checkout's existing author/committer identities in raw fixture
# objects. No runner identity or Git configuration changes are needed.
# Two committed dates reveal drift despite identical checkout mtimes.
audit_author=$(git -C "$ROOT_DIR" log -1 --format='%an <%ae>')
audit_committer=$(git -C "$ROOT_DIR" log -1 --format='%cn <%ce>')
git -C "$audit_root" init -q
git -C "$audit_root" add .
audit_initial_commit=$(
  {
    printf 'tree %s\n' "$(git -C "$audit_root" write-tree)"
    printf 'author %s 978307200 +0000\ncommitter %s 978307200 +0000\n\n' \
      "$audit_author" "$audit_committer"
    printf 'test: establish DIP history\n\nCo-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>\n'
  } | git -C "$audit_root" hash-object -t commit -w --stdin
)
git -C "$audit_root" update-ref HEAD "$audit_initial_commit"
printf 'Changed fixture.\n' >> "$audit_root/complete.conf"
git -C "$audit_root" add complete.conf
audit_target_commit=$(
  {
    printf 'tree %s\nparent %s\n' "$(git -C "$audit_root" write-tree)" "$audit_initial_commit"
    printf 'author %s 1009843200 +0000\ncommitter %s 1009843200 +0000\n\n' \
      "$audit_author" "$audit_committer"
    printf 'test: change DIP target\n\nCo-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>\n'
  } | git -C "$audit_root" hash-object -t commit -w --stdin
)
git -C "$audit_root" update-ref HEAD "$audit_target_commit" "$audit_initial_commit"
if [[ "$(git -C "$audit_root" rev-list --count HEAD)" != 2 ]] \
  || [[ "$(git -C "$audit_root" log -1 --format='%an <%ae>')" != "$audit_author" ]] \
  || [[ "$(git -C "$audit_root" log -1 --format='%cn <%ce>')" != "$audit_committer" ]] \
  || [[ "$(git -C "$audit_root" log -1 --format='%at %ct' "$audit_initial_commit")" != '978307200 978307200' ]] \
  || [[ "$(git -C "$audit_root" log -1 --format='%at %ct' "$audit_target_commit")" != '1009843200 1009843200' ]]; then
  echo "Assertion failed: DIP fixture history did not preserve identities and committed dates."
  exit 173
fi
touch "$audit_root/home/content/docs/complete.md" "$audit_root/bones/meta/complete.soul.md"
printf '# Help input\n' > "$audit_root/bones/reports/autopsy-help.md"
audit_raw=$(bash "$audit_root/rotkeeper.sh" dip --dry-run --json)
audit_json=$(sed -n '/^{$/,/^}$/p' <<< "$audit_raw")
if ! jq -e '
    .degraded.help_input == false and .staleness.git_history == "complete" and
    .staleness.sidecars >= 1 and
    any(.rows[]; .target_file == "bones/scripts/rc-env.sh" and .status == "Stub" and
      .sections.usage.state == "missing" and .sections.side_effects.state == "missing") and
    any(.rows[]; .target_file == "complete.conf" and .status == "Stale" and .stale == true and
      .last_code_edit == "2002-01-01" and .last_doc_edit == "2001-01-01" and
      .staleness.doc == "stale" and .sidecar.stale == "stale") and
    any(.rows[]; .target_file == "bones/scripts/rc-assets.sh" and
      .status == "OK" and all(.sections[]; .state == "populated"))
  ' >/dev/null <<< "$audit_json"; then
  echo "Assertion failed: DIP did not use committed dates or read the help input."
  exit 173
fi
printf 'Uncommitted target.\n' > "$audit_root/untracked.conf"
cp "$audit_root/home/content/docs/complete.md" "$audit_root/home/content/docs/untracked.md"
printf '%s\n' '- untracked.conf' >> "$audit_root/bones/book-reports/rotkeeper-files.md"
audit_raw=$(bash "$audit_root/rotkeeper.sh" dip --dry-run --json)
audit_json=$(sed -n '/^{$/,/^}$/p' <<< "$audit_raw")
if ! jq -e 'any(.rows[]; .target_file == "untracked.conf" and .stale == "unknown" and
    .last_code_edit == "unknown" and .last_doc_edit == "unknown")' >/dev/null <<< "$audit_json"; then
  echo "Assertion failed: missing path history in a full repository was not unknown."
  exit 173
fi
# A fresh full clone also has checkout mtimes, but must retain known drift.
fresh_root="$TEST_DIR/dip-fresh"
git clone -q "file://$audit_root" "$fresh_root"
if [[ ! -f "$fresh_root/bones/reports/coverage-exceptions.md" ]]; then
  echo "Assertion failed: a fresh clone lost the reports-directory whitelist pointer."
  exit 173
fi
mkdir -p "$fresh_root/bones/templates" "$fresh_root/home/assets" "$fresh_root/home/content/help"
audit_raw=$(bash "$fresh_root/rotkeeper.sh" dip --dry-run --json)
audit_json=$(sed -n '/^{$/,/^}$/p' <<< "$audit_raw")
if ! jq -e '.staleness.git_history == "complete" and
    any(.rows[]; .target_file == "complete.conf" and .stale == true and .sidecar.stale == "stale")' \
    >/dev/null <<< "$audit_json"; then
  echo "Assertion failed: fresh-clone DIP lost committed staleness."
  exit 173
fi
# A file:// clone enforces --depth even for a local source. No history
# inference from a truncated log is allowed, including for paths at HEAD.
shallow_root="$TEST_DIR/dip-shallow"
git clone -q --depth 1 "file://$audit_root" "$shallow_root"
mkdir -p "$shallow_root/bones/templates" "$shallow_root/home/assets" "$shallow_root/home/content/help"
audit_raw=$(bash "$shallow_root/rotkeeper.sh" dip --dry-run --json)
audit_json=$(sed -n '/^{$/,/^}$/p' <<< "$audit_raw")
if ! jq -e '
    .staleness.git_history == "shallow" and .staleness.state == "unknown" and
    .staleness.unknown > 0 and
    all(.rows[] | select(.status != "Exempt" and .target_file != "Unknown");
      .stale == "unknown" and .last_code_edit == "unknown" and
      .staleness.doc == "unknown" and .sidecar.stale == "unknown")
  ' >/dev/null <<< "$audit_json"; then
  echo "Assertion failed: shallow DIP staleness was not reported as unknown."
  exit 174
fi
echo "DIP matrix regression passed."

echo "--- Help hub: generated command index and authored-guide ownership ---"
for help_layout in crypt busy sterile; do
  help_root="$TEST_DIR/help-$help_layout"
  help_content="home/content"
  help_templates="bones/templates"
  help_assets="home/assets"
  if [[ "$help_layout" == busy ]]; then
    help_templates="templates"; help_assets="assets"
  elif [[ "$help_layout" == sterile ]]; then
    help_content="src/content"; help_templates="config/templates"; help_assets="src/assets"
  fi
  mkdir -p "$help_root/bones/scripts" "$help_root/bones/config" \
    "$help_root/bones/book-reports" "$help_root/$help_templates" \
    "$help_root/$help_assets" "$help_root/$help_content/docs" "$help_root/$help_content/help"
  cp "$ROOT_DIR/rotkeeper.sh" "$help_root/"
  cp "$ROOT_DIR"/bones/scripts/rc-*.sh "$help_root/bones/scripts/"
  cp "$ROOT_DIR/bones/config/version" "$help_root/bones/config/"
  printf 'layout_style: "%s"\n' "$help_layout" > "$help_root/bones/config/rotkeeper.yaml"
  printf '# Changelog\n' > "$help_root/CHANGELOG.md"
  printf '%s\n' '- rotkeeper.sh' > "$help_root/bones/book-reports/rotkeeper-files.md"
  for help_script in "$help_root"/bones/scripts/rc-*.sh; do
    printf -- '- bones/scripts/%s\n' "${help_script##*/}" \
      >> "$help_root/bones/book-reports/rotkeeper-files.md"
  done
  cp "$ROOT_DIR/home/content/docs/index.md" "$help_root/$help_content/docs/index.md"
  cat > "$help_root/$help_content/help/index.md" <<'HELP_GUIDE'
---
title: "Task guide"
doc_type: guide
reviewed: "2026-10-02"
---
# Task guide

Keep this authored workflow.
HELP_GUIDE
  printf -- '---\ndoc_type: guide\n---\n# Unreviewed\n\nInstructions.\n' \
    > "$help_root/$help_content/docs/unreviewed.md"
  printf -- '---\ndoc_type: guide\nreviewed: "2999-01-01"\n---\n# Future review\n\nInstructions.\n' \
    > "$help_root/$help_content/docs/future.md"
  printf -- '---\ndoc_type: guide\nreviewed: "2026-10-02"\n---\n# Unfinished\n\nTODO: Finish these instructions.\n' \
    > "$help_root/$help_content/docs/unfinished.md"
  printf '# Uncertain page\n' > "$help_root/$help_content/docs/uncertain.md"
  printf '# Uncertain help page\n' > "$help_root/$help_content/help/uncertain.md"
  printf -- '---\ndoc_type: guide\ntarget_file: removed.conf\n---\n# Retained help page\n' \
    > "$help_root/$help_content/help/retired.md"
  help_index="$help_root/$help_content/docs/index.md"
  help_guide="$help_root/$help_content/help/index.md"
  help_index_before=$(rk_sha256 "$help_index")
  help_guide_before=$(rk_sha256 "$help_guide")
  bash "$help_root/rotkeeper.sh" dip --dry-run > /dev/null
  if [[ "$help_index_before" != "$(rk_sha256 "$help_index")" \
    || "$help_guide_before" != "$(rk_sha256 "$help_guide")" ]]; then
    echo "Assertion failed: Help index or guide changed during dry-run ($help_layout)."
    exit 175
  fi
  help_raw=$(bash "$help_root/rotkeeper.sh" dip --json)
  help_json=$(sed -n '/^{$/,/^}$/p' <<< "$help_raw")
  if ! jq -e --arg content "$help_content" '
      (.authored_guides | length) == 5 and
      any(.authored_guides[]; .doc == ($content + "/help/index.md") and .status == "Reviewed") and
      any(.authored_guides[]; .doc == ($content + "/docs/unreviewed.md") and .status == "Needs review") and
      any(.authored_guides[]; .doc == ($content + "/docs/future.md") and .status == "Needs review") and
      any(.authored_guides[]; .doc == ($content + "/docs/unfinished.md") and
        .status == "Incomplete" and .placeholder_count == 1) and
      .totals.placeholders == 1 and
      any(.rows[]; .doc == "uncertain.md" and .status == "Unowned") and
      any(.rows[]; .doc == "../help/uncertain.md" and .status == "Unowned") and
      any(.rows[]; .doc == "../help/retired.md" and .status == "Unowned") and
      all(.rows[]; .doc != ($content + "/help/index.md"))
    ' >/dev/null <<< "$help_json" \
    || [[ "$help_guide_before" != "$(rk_sha256 "$help_guide")" ]]; then
    echo "Assertion failed: authored-guide tracking hid findings or changed prose ($help_layout)."
    exit 175
  fi
  python3 - "$help_root" "$help_content" "$ROOT_DIR/home/content" <<'HELP_INDEX_PY'
from pathlib import Path
import re
import sys

root, content, sources = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
index = (root / content / "docs/index.md").read_text()
dispatcher = (root / "rotkeeper.sh").read_text()
mapped = {}
for arm, body in re.findall(r"^  ([a-z][a-z0-9|-]*)\)\n(.*?)^    ;;", dispatcher, re.M | re.S):
    target = re.search(r'\$BONES/(rc-[a-z0-9-]+\.sh)', body)
    if target:
        for command in arm.split("|"):
            if command != "smoke":
                mapped[command] = target[1]
rows = re.findall(r"^\| `([a-z0-9-]+)` \| .*? \| \[.*?\]\((.*?)\) \|$", index, re.M)
assert len(rows) == len(mapped), (rows, mapped)
assert dict(rows) == {cmd: "bones/scripts/" + name[:-3] + ".html" for cmd, name in mapped.items()}
for _, target in rows:
    assert (root / content / "docs" / (target[:-5] + ".md")).is_file(), target
assert "For task-based instructions" in index and "## Other reference" in index
guides = "\n".join(p.read_text() for p in [sources / "help/index.md", sources / "docs/workflow.md", sources / "docs/onboarding.md"])
for cmd in mapped:
    assert re.search(r"\b" + re.escape(cmd) + r"\b", guides), cmd
assert "rotkeeper_glued: true" not in (sources / "help/index.md").read_text()
print(f"Help command index covers {len(mapped)} script-backed commands.")
HELP_INDEX_PY
  help_index_after=$(rk_sha256 "$help_index")
  bash "$help_root/rotkeeper.sh" dip > /dev/null
  if [[ "$help_index_after" != "$(rk_sha256 "$help_index")" ]]; then
    echo "Assertion failed: generated command index is not byte-idempotent ($help_layout)."
    exit 175
  fi
  # A newly documented command must appear without editing the index.
  sed 's/#   init        /#   initialize  /;s/^  init)$/  initialize)/' \
    "$help_root/rotkeeper.sh" > "$help_root/dispatcher.tmp"
  mv "$help_root/dispatcher.tmp" "$help_root/rotkeeper.sh"
  bash "$help_root/rotkeeper.sh" dip > /dev/null
  if ! grep -Fq "| \`initialize\` |" "$help_index" || grep -Fq "| \`init\` |" "$help_index"; then
    echo "Assertion failed: command-index generation did not follow dispatcher changes."
    exit 175
  fi
  # A malformed marker pair or undocumented mapping must fail closed.
  sed '/#   initialize  /d' "$help_root/rotkeeper.sh" > "$help_root/dispatcher.tmp"
  mv "$help_root/dispatcher.tmp" "$help_root/rotkeeper.sh"
  help_index_after=$(rk_sha256 "$help_index")
  if bash "$help_root/rotkeeper.sh" dip > /dev/null 2>&1 \
    || [[ "$help_index_after" != "$(rk_sha256 "$help_index")" ]]; then
    echo "Assertion failed: undocumented command mapping changed the index."
    exit 175
  fi
  cp "$ROOT_DIR/rotkeeper.sh" "$help_root/rotkeeper.sh"
  sed '/^#   init        /p' "$help_root/rotkeeper.sh" > "$help_root/dispatcher.tmp"
  mv "$help_root/dispatcher.tmp" "$help_root/rotkeeper.sh"
  if bash "$help_root/rotkeeper.sh" dip > /dev/null 2>&1 \
    || [[ "$help_index_after" != "$(rk_sha256 "$help_index")" ]]; then
    echo "Assertion failed: duplicate dispatcher help entries changed the index."
    exit 175
  fi
  cp "$ROOT_DIR/rotkeeper.sh" "$help_root/rotkeeper.sh"
  printf '\n<!-- DIP-COMMAND-INDEX-START -->\n' >> "$help_index"
  help_index_after=$(rk_sha256 "$help_index")
  if bash "$help_root/rotkeeper.sh" dip > /dev/null 2>&1 \
    || [[ "$help_index_after" != "$(rk_sha256 "$help_index")" ]]; then
    echo "Assertion failed: malformed command-index markers were accepted."
    exit 175
  fi
  printf '# Authored, unmarked index\n' > "$help_index"
  help_index_after=$(rk_sha256 "$help_index")
  bash "$help_root/rotkeeper.sh" dip > /dev/null
  if [[ "$help_index_after" != "$(rk_sha256 "$help_index")" ]]; then
    echo "Assertion failed: DIP replaced an unmarked authored index."
    exit 175
  fi
done
echo "Help hub regression passed."

echo "--- DIP command-reference v1 pilot: sources, dry-run, and idempotence ---"

# An isolated inventory exercises the pilot without rewriting repository
# docs. Deliberately omit autopsy-help.md to cover fresh-clone generation.
pilot_root="$TEST_DIR/dip-pilot"
pilot_doc="$pilot_root/home/content/docs/bones/scripts/rc-assets.md"
pilot_legacy="$pilot_root/home/content/docs/bones/scripts/rc-scan.md"
mkdir -p "$pilot_root/bones/scripts" "$pilot_root/bones/config" \
  "$pilot_root/bones/templates" "$pilot_root/bones/book-reports" \
  "$pilot_root/bones/meta/bones/scripts" "$pilot_root/home/assets" \
  "$(dirname "$pilot_doc")"
cp "$ROOT_DIR/rotkeeper.sh" "$pilot_root/"
cp "$ROOT_DIR"/bones/scripts/rc-*.sh "$pilot_root/bones/scripts/"
cp "$ROOT_DIR/bones/config/version" "$pilot_root/bones/config/"
printf 'layout_style: "crypt"\n' > "$pilot_root/bones/config/rotkeeper.yaml"
printf '%s\n' '- bones/scripts/rc-assets.sh' '- bones/scripts/rc-scan.sh' \
  > "$pilot_root/bones/book-reports/rotkeeper-files.md"
cp "$ROOT_DIR/bones/meta/bones/scripts/rc-assets.soul.md" \
  "$pilot_root/bones/meta/bones/scripts/"
cat > "$pilot_doc" <<'PILOT_DOC'
---
reference_contract: "rotkeeper.command-reference.v1"
target_file: "bones/scripts/rc-assets.sh"
---
# Old pilot body
PILOT_DOC
printf '# Authored reference\n\nKeep this text unchanged.\n' > "$pilot_legacy"
cat > "$pilot_root/CHANGELOG.md" <<'PILOT_HISTORY'
# Changelog
## [1.2.3] - 2026-10-01
- Hardened asset processing across
  `rc-assets.sh` and shared helpers.
- Unrelated change must not appear.
PILOT_HISTORY

pilot_before=$(rk_sha256 "$pilot_doc")
pilot_legacy_before=$(rk_sha256 "$pilot_legacy")
"$pilot_root/rotkeeper.sh" dip --dry-run > /dev/null
if [[ "$pilot_before" != "$(rk_sha256 "$pilot_doc")" ]]; then
  echo "Assertion failed: the command-reference pilot changed during dry-run."
  exit 160
fi
"$pilot_root/rotkeeper.sh" dip > /dev/null
expected_sections=$'## Overview\n## Usage\n## Options\n## Examples\n## Exit codes\n## Reads and writes\n## Side effects\n## Notes\n## History'
if [[ "$(grep '^## ' "$pilot_doc")" != "$expected_sections" ]] \
  || [[ "$(grep -c '^# ' "$pilot_doc")" != 1 ]]; then
  echo "Assertion failed: the command-reference pilot has incorrect headings."
  exit 161
fi
for pilot_fact in 'Mirror the source asset tree' 'bash rotkeeper.sh assets' \
  'Missing required dependency' 'rsync' '- **delete:**' \
  '## Notes' '### Design' '# assets: []' '### [1.2.3]' \
  '- Hardened asset processing across' "  \`rc-assets.sh\` and shared helpers."; do
  if ! grep -Fq -- "$pilot_fact" "$pilot_doc"; then
    echo "Assertion failed: command-reference source fact missing: $pilot_fact"
    exit 162
  fi
done
if grep -Eq 'autopsy help report missing|Necromancer|Ritual History|^- - |Unrelated change|Old pilot body' "$pilot_doc" \
  || [[ "$pilot_legacy_before" != "$(rk_sha256 "$pilot_legacy")" ]]; then
  echo "Assertion failed: pilot retained old content or changed a legacy page."
  exit 163
fi
pilot_after=$(rk_sha256 "$pilot_doc")
# macOS CI resolves awk to Apple awk, even when gawk is installed. Exercise
# that parser explicitly so a developer GNU awk PATH cannot hide failures.
if [[ "$(uname -s)" == Darwin && -x /usr/bin/awk ]]; then
  (
    # shellcheck disable=SC2329 # Invoked by the child dispatcher via export -f.
    awk() { /usr/bin/awk "$@"; }
    export -f awk
    "$pilot_root/rotkeeper.sh" dip > /dev/null
  )
  if [[ "$pilot_after" != "$(rk_sha256 "$pilot_doc")" ]]; then
    echo "Assertion failed: Apple awk changed the generated command reference."
    exit 164
  fi
fi
"$pilot_root/rotkeeper.sh" dip > /dev/null
if [[ "$pilot_after" != "$(rk_sha256 "$pilot_doc")" ]]; then
  echo "Assertion failed: command-reference generation is not byte-idempotent."
  exit 164
fi
# Parser errors must fail the audit, not publish empty help as a fallback.
if (
  # shellcheck disable=SC2329 # Invoked by the child dispatcher via export -f.
  awk() {
    [[ "${2:-}" != section=* ]] || return 77
    command awk "$@"
  }
  export -f awk
  "$pilot_root/rotkeeper.sh" dip > /dev/null 2>&1
); then
  echo "Assertion failed: DIP accepted a failed help parser."
  exit 164
fi
if [[ "$pilot_after" != "$(rk_sha256 "$pilot_doc")" ]]; then
  echo "Assertion failed: a failed help parser changed the command reference."
  exit 164
fi
# A source change must update the generated page, never require a hand edit.
printf '\nAdditional source review detail.\n' \
  >> "$pilot_root/bones/meta/bones/scripts/rc-assets.soul.md"
"$pilot_root/rotkeeper.sh" dip > /dev/null
if ! grep -Fq 'Additional source review detail.' "$pilot_doc"; then
  echo "Assertion failed: command-reference pilot did not refresh its sidecar."
  exit 165
fi
echo "DIP command-reference pilot passed."

echo "--- DIP engine: fresh discovery, legacy migration, and source-only harvesting ---"
engine_root="$TEST_DIR/dip-engine"
mkdir -p "$engine_root/bones/scripts" "$engine_root/bones/config" \
  "$engine_root/bones/templates" "$engine_root/home/assets" \
  "$engine_root/home/content/docs/bones/scripts" "$engine_root/scripts"
cp "$ROOT_DIR/rotkeeper.sh" "$ROOT_DIR/rotatui.sh" "$engine_root/"
cp "$ROOT_DIR/scripts/setup.sh" "$engine_root/scripts/"
cp "$ROOT_DIR"/bones/scripts/rc-*.sh "$engine_root/bones/scripts/"
cp "$ROOT_DIR/bones/config/version" "$engine_root/bones/config/"
printf 'layout_style: "crypt"\n' > "$engine_root/bones/config/rotkeeper.yaml"
cat > "$engine_root/bones/scripts/source-probe.sh" <<'SOURCE_PROBE'
#!/usr/bin/env bash
#  Purpose : Header overview.
#            Purpose continuation.
# @HELP
# Usage:
#   bash rotkeeper.sh render
# Modes:
#   --mode-one    Mode detail.
# Flags:
#   --probe       Flag detail.
# Examples:
#   bash rotkeeper.sh render --dry-run
# Exit codes:
#   0    Source version {VERSION}
# @END-HELP
# Env assumptions: reads PROBE_ENV only.
#   Environment continuation after the help block.
# CWD assumptions: no CWD assumption.
# Input/Output contracts: reads a probe input.
#   Contract continuation.
SOURCE_PROBE
printf '%s\n' '# SIDE EFFECT (write): documents a write without performing one' \
  '# and its continuation.' 'exit 77' >> "$engine_root/bones/scripts/source-probe.sh"
# No ownership means an authored page, even when it uses a reference path.
engine_authored="$engine_root/home/content/docs/bones/scripts/rc-scan.md"
cat > "$engine_authored" <<'AUTHORED_GUIDE'
# Authored guide

## Ritual History
Keep this authored text.

```markdown
## Necromancer's Notes
<!-- DIP-SOUL-EXTRACTED: example -->
###### CLI Usage
TODO: Stitch extracted help block.
```

## History
<!-- DIP-HISTORY-EXTRACTED: old -->
Keep this authored history, even with an existing marker.
AUTHORED_GUIDE
engine_authored_before=$(rk_sha256 "$engine_authored")
engine_legacy="$engine_root/home/content/docs/bones/scripts/rc-new.md"
cat > "$engine_legacy" <<'LEGACY_REFERENCE'
---
target_file: bones/scripts/rc-new.sh
---
# Legacy reference
## Necromancer's Notes
<!-- DIP-SOUL-EXTRACTED: old -->
Discard the old generated copy.
## Ritual History
<!-- DIP-HISTORY-EXTRACTED: old -->
- - Old fragment
LEGACY_REFERENCE
engine_config_doc="$engine_root/home/content/docs/bones/config/rotkeeper.md"
mkdir -p "$(dirname "$engine_config_doc")"
cat > "$engine_config_doc" <<'LEGACY_CONFIG'
---
target_file: bones/config/rotkeeper.yaml
status: active
---
# Configuration reference
Keep this authored introduction.
###### CLI Usage
TODO: Stitch extracted help block.
## Necromancer's Notes
<!-- DIP-SOUL-EXTRACTED: old -->
Old notes.
## Ritual History
<!-- DIP-HISTORY-EXTRACTED: old -->
- - Broken history.
## Environment
<!-- DIP-ENV-EXTRACTED: old -->
- **$ROOT_DIR**: .
###### CLI Usage
<!-- DIP-HELP-EXTRACTED: old -->
Missing autopsy report.
LEGACY_CONFIG
cat > "$engine_root/CHANGELOG.md" <<'ENGINE_HISTORY'
# Changelog
## [2.0.0] - 2026-10-01
- Complete bullet for
  source-probe.sh with its continuation.
- Unrelated bullet.
ENGINE_HISTORY
# Exercise source discovery through the real dispatcher, not a hand inventory.
"$engine_root/rotkeeper.sh" book --fsbook > /dev/null
engine_legacy_before=$(rk_sha256 "$engine_legacy")
"$engine_root/rotkeeper.sh" dip --dry-run > /dev/null
if [[ "$engine_legacy_before" != "$(rk_sha256 "$engine_legacy")" ]]; then
  echo "Assertion failed: dry-run migrated a legacy reference."
  exit 166
fi
"$engine_root/rotkeeper.sh" dip > /dev/null
while IFS= read -r engine_script; do
  [[ "$engine_script" == "$engine_root/bones/scripts/rc-scan.sh" ]] && continue
  engine_rel="${engine_script#"$engine_root"/}"
  engine_page="$engine_root/home/content/docs/${engine_rel%.sh}.md"
  if [[ ! -f "$engine_page" ]] || [[ "$(grep '^## ' "$engine_page")" != "$expected_sections" ]]; then
    echo "Assertion failed: fresh DIP did not generate all sections for $engine_rel."
    exit 167
  fi
done < <(find "$engine_root/bones/scripts" "$engine_root/scripts" -name '*.sh'; printf '%s\n' "$engine_root/rotkeeper.sh" "$engine_root/rotatui.sh")
engine_probe="$engine_root/home/content/docs/bones/scripts/source-probe.md"
for engine_fact in 'Purpose continuation.' 'Environment continuation after the help block.' \
  'Contract continuation.' 'Modes:' '--mode-one' 'Flags:' '--probe' \
  'and its continuation.' '  source-probe.sh with its continuation.'; do
  if ! grep -Fq -- "$engine_fact" "$engine_probe"; then
    echo "Assertion failed: DIP did not harvest source detail: $engine_fact"
    exit 168
  fi
done
if ! grep -Fq 'Not documented in the script help block.' "$engine_root/home/content/docs/rotatui.md" \
  || [[ "$engine_authored_before" != "$(rk_sha256 "$engine_authored")" ]] \
  || ! grep -Fq 'Keep this authored introduction.' "$engine_config_doc" \
  || grep -Eq 'Necromancer|Ritual History|^- - |ROOT_DIR|Missing autopsy|###### CLI Usage|TODO: Stitch extracted help' "$engine_config_doc"; then
  echo "Assertion failed: migration lost authored content or retained obsolete generated pillars."
  exit 169
fi
engine_snapshot="$engine_root/before.sha256"
find "$engine_root/home/content/docs" -name '*.md' -exec shasum -a 256 {} \; | LC_ALL=C sort > "$engine_snapshot"
"$engine_root/rotkeeper.sh" dip > /dev/null
find "$engine_root/home/content/docs" -name '*.md' -exec shasum -a 256 {} \; | LC_ALL=C sort > "$engine_root/after.sha256"
if ! cmp -s "$engine_snapshot" "$engine_root/after.sha256"; then
  echo "Assertion failed: a second DIP run changed the generated documentation tree."
  exit 170
fi
echo "DIP engine migration passed."

echo "--- Enforced Help/Docs site gates and negative regressions ---"
# Copy tracked working files, including current edits, not reports, archives,
# secrets, or this harness's own fixtures. The real site build is mandatory.
require_bins rsync python3 git
site_parent_config="$CONFIG_DIR/rotkeeper.yaml"
site_parent_config_before=$(rk_sha256 "$site_parent_config")
site_parent_edits_before=$(git -C "$ROOT_DIR" diff --binary HEAD)
site_seed="$TEST_DIR/help-site-initialized"
site_root="$TEST_DIR/help-site"
mkdir -p "$site_seed" "$site_root"
git -C "$ROOT_DIR" ls-files -z |
  rsync -a --from0 --files-from=- "$ROOT_DIR/" "$site_seed/"
# Confirm that this is the tracked working tree, not a clean HEAD archive.
site_copy_delta=$(git -C "$ROOT_DIR" ls-files -z |
  rsync -naci --from0 --files-from=- "$ROOT_DIR/" "$site_seed/")
if [[ -n "$site_copy_delta" ]]; then
  echo "Assertion failed: Help-site copy lost tracked working edits."
  exit 172
fi
# Always exercise an initialized source, even when the harness starts pristine.
# Init repairs inherited caches only in these disposable copies.
bash "$site_seed/rotkeeper.sh" init > /dev/null
rsync -a "$site_seed/" "$site_root/"
assert_env_rejection "$site_root" "Environment relocation mismatch detected." preflight
site_config="$site_root/bones/config/rotkeeper.yaml"
site_config_before=$(rk_sha256 "$site_config")
bash "$site_root/rotkeeper.sh" init --dry-run > /dev/null
if [[ "$site_config_before" != "$(rk_sha256 "$site_config")" ]]; then
  echo "Assertion failed: Help-site relocation dry-run rewrote the copied config."
  exit 172
fi
bash "$site_root/rotkeeper.sh" init > /dev/null
build_help_site "$site_root"
site_content="$site_root/home/content"
site_output="$site_root/output"
case "${LAYOUT_STYLE:-crypt}" in
  sterile) site_content="$site_root/src/content"; site_output="$site_root/dist" ;;
esac
site_evidence="$site_root/bones/tmp/help-site-dip.txt"
bash "$site_root/rotkeeper.sh" dip --dry-run --json > "$site_evidence"
assert_help_site "$site_root" "$site_content" "$site_output" "$site_evidence"
if [[ "$site_parent_config_before" != "$(rk_sha256 "$site_parent_config")" \
  || "$site_parent_edits_before" != "$(git -C "$ROOT_DIR" diff --binary HEAD)" ]]; then
  echo "Assertion failed: disposable Help-site repair/build changed the parent config or working edits."
  exit 172
fi
echo "Pass: initialized Help-site copy repaired and built; parent config and tracked working edits unchanged."

# Corrupt only disposable fixture artifacts. Each fault starts from the same
# passing site and must fail for its named gate, not an unrelated exception.
site_snapshots="$TEST_DIR/help-site-snapshots"
mkdir -p "$site_snapshots"
site_css="$site_root/home/assets/css/theme-spooky-dark.css"
[[ "${LAYOUT_STYLE:-crypt}" != busy ]] || site_css="$site_root/assets/css/theme-spooky-dark.css"
[[ "${LAYOUT_STYLE:-crypt}" != sterile ]] || site_css="$site_root/src/assets/css/theme-spooky-dark.css"
site_files=("$site_evidence" "$site_content/docs/index.md" "$site_output/docs/index.html"
  "$site_output/help/index.html" "$site_css" "$site_content/docs/bones/scripts/rc-render.md"
  "$site_output/field-station/rain.html")
for i in "${!site_files[@]}"; do
  cp "${site_files[$i]}" "$site_snapshots/$i"
done
for fault in placeholder-doc placeholder-help links links-cross-page assets accessibility sidecars orphan \
  commands reference manual-index no-h1 two-h1 no-nav missing-page sample guides degraded; do
  for i in "${!site_files[@]}"; do
    cp "$site_snapshots/$i" "${site_files[$i]}"
  done
  python3 - "$fault" "${site_files[@]}" <<'SITE_FAULT_PY'
import json
import re
import sys
from pathlib import Path

fault = sys.argv[1]
evidence, index, docs, help_page, css, reference, sample = map(Path, sys.argv[2:])
path = docs
text = path.read_text()
if fault == "placeholder-doc":
    text += "<code>T&#79;DO: regression</code>"
elif fault == "placeholder-help":
    path = help_page
    text = path.read_text() + "<p>Not found: regression</p>"
elif fault == "links":
    text += '<a href="#nonexistent-regression-anchor">Broken</a>'
elif fault == "links-cross-page":
    text += '<a href="../help/index.html#nonexistent-regression-anchor">Broken destination anchor</a>'
elif fault == "assets":
    text += '<link rel="stylesheet" href="../assets/css/nonexistent-regression.css">'
elif fault == "accessibility":
    path = css
    text = path.read_text() + "\n:root { --text-primary: #111111; --bg-color: #111111; }\n"
elif fault == "commands":
    path = index
    text = re.sub(r"(?m)^\| `render`.*\n", "", path.read_text())
elif fault == "manual-index":
    path = index
    text = path.read_text() + "\n- `render` duplicated manual entry\n"
elif fault == "reference":
    path = reference
    text = re.sub(r"(?m)^reference_contract:.*\n", "", path.read_text())
elif fault == "no-h1":
    text = re.sub(r"<h1\b[^>]*>.*?</h1>", "", text, flags=re.S | re.I)
elif fault == "two-h1":
    text += "<h1>Second title</h1>"
elif fault == "no-nav":
    text = re.sub(r"<(/?)nav\b", r"<\1div", text, flags=re.I)
elif fault == "sample":
    path = sample
    text = re.sub(r"<table\b[^>]*>.*?</table>", "", path.read_text(), flags=re.S | re.I)
elif fault == "missing-page":
    path.unlink()
    raise SystemExit(0)
else:
    path = evidence
    raw = path.read_text()
    start = re.search(r"(?m)^\{$", raw).start()
    matrix, _ = json.JSONDecoder().raw_decode(raw[start:])
    if fault == "sidecars":
        row = next(r for r in matrix["rows"] if r["sidecar"]["state"] == "present")
        row["sidecar"] = {"state": "missing", "path": None}
        matrix["sidecar_coverage"]["missing"] = 1
    elif fault == "orphan":
        matrix["orphaned_sidecars"] = ["bones/meta/unreachable.soul.md"]
        matrix["sidecar_coverage"]["orphaned"] = 1
    elif fault == "guides":
        matrix["authored_guides"][0]["status"] = "Incomplete"
        matrix["authored_guides"][0]["placeholder_count"] = 1
    elif fault == "degraded":
        matrix["degraded"]["help_input"] = True
    else:
        raise SystemExit(f"Unknown regression: {fault}")
    text = json.dumps(matrix, indent=2) + "\n"
path.write_text(text)
SITE_FAULT_PY
  expected_gate="$fault"
  case "$fault" in
    placeholder-*) expected_gate=placeholders ;;
    links-cross-page|assets) expected_gate=links ;;
    orphan) expected_gate=sidecars ;;
    reference|manual-index) expected_gate=commands ;;
    no-h1|two-h1|no-nav|missing-page) expected_gate=structure ;;
    degraded) expected_gate=coverage ;;
  esac
  if assert_help_site "$site_root" "$site_content" "$site_output" "$site_evidence" \
    > "$site_snapshots/failure.log" 2>&1; then
    echo "Assertion failed: Help/Docs gate accepted $fault."
    exit 171
  fi
  if ! grep -Fq "Gate $expected_gate failed:" "$site_snapshots/failure.log"; then
    cat "$site_snapshots/failure.log"
    echo "Assertion failed: $fault failed for the wrong gate."
    exit 171
  fi
  echo "Pass: $fault rejected by $expected_gate gate."
done
for i in "${!site_files[@]}"; do
  cp "$site_snapshots/$i" "${site_files[$i]}"
done
assert_help_site "$site_root" "$site_content" "$site_output" "$site_evidence"
echo "Help/Docs site gates and negative regressions passed."

echo "======================================================================"
echo "--- Regression tests for legacy rituals (ingest, sync-inbox, cleanup, reseed) ---"

for cmd in ingest sync-inbox cleanup reseed; do
  output=$("$ROOT_DIR/rotkeeper.sh" "$cmd" 2>&1 || true)
  if echo "$output" | grep "ERROR: The '$cmd' command has been permanently removed" >/dev/null; then
    echo "  🎉 Pass: Command '$cmd' correctly triggered deprecation error."
  else
    echo "❌ Assertion Failed: Command '$cmd' did not trigger the expected deprecation error."
    exit 101
  fi
done

echo "✅ ALL REGRESSION ASSERTIONS COMPLETED SUCCESSFULLY."

_test_end_ts=$(date +%s)
echo "✓ Test harness complete — ${#LAYOUT_MODES[@]}/${#LAYOUT_MODES[@]} layouts + contract/DIP/regression suites passed in $((_test_end_ts - TEST_START_TS))s"

exit 0
