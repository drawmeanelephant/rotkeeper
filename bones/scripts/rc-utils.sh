#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# ---
# rk_load_env: The canonical sequence to load the environment.
# rk_init_script loads strictly for normal commands; only init uses bootstrap
# to derive safe paths without trusting the cache it is about to replace.
# ---
rk_load_env() {
  local mode="${1:-strict}"
  local RK_ENV_MODE="$mode"

  local env_file
  env_file="$(dirname "${BASH_SOURCE[0]:-$0}")/rc-env.sh"
  if [[ -f "$env_file" ]]; then
     source "$env_file"
  else
     log "WARN" "rc-env.sh not found at $env_file"
  fi


  # Policy validation is kept separate from environment derivation.
  if [[ "$mode" == "strict" || "$mode" == "bootstrap" ]]; then
      # Ensure environment load validates that required layout-derived variables are set
      require_env_vars ROOT_DIR BONES_DIR CONTENT_DIR OUTPUT_DIR TEMPLATE_DIR ASSETS_DIR DOCS_DIR HELP_DIR META_DIR LOG_DIR TMP_DIR CONFIG_DIR ARCHIVE_DIR RELEASE_DIR REPORT_DIR BOOK_REPORT_DIR SCRIPT_DIR WEB_DIR

      local target_config="${CONFIG_DIR}/rotkeeper.yaml"
      if [[ "$mode" == "bootstrap" ]]; then
        target_config="$CONFIG_TARGET"
      fi
      if [[ -s "$target_config" ]]; then
        # A missing yq must not masquerade as malformed YAML: name the missing
        # tool with an install hint before any config parse is attempted. At
        # env-load time fd 3 is not wired yet, so report straight to stderr.
        if ! command -v yq >/dev/null 2>&1; then
          local yq_hint="install mikefarah/yq from https://github.com/mikefarah/yq"
          case "$(uname -s 2>/dev/null || echo Unknown)" in
            Darwin*) yq_hint="try: brew install yq (mikefarah/yq v4+)" ;;
            Linux*)  yq_hint="try: sudo snap install yq or brew install yq (mikefarah/yq v4+)" ;;
          esac
          log "ERROR" "Missing required dependency: yq needed to parse $target_config ($yq_hint)"
          exit 2
        fi
        if ! yq eval '.' "$target_config" >/dev/null 2>&1; then
          log "FATAL" "YAML configuration is malformed at $target_config"
          exit 1
        fi
      fi

      validate_layout_alignment "$mode"
  fi
}

# ============================================================
#  ██╗   ██╗████████╗██╗██╗     ███████╗
#  ██║   ██║╚══██╔══╝██║██║     ██╔════╝
#  ██║   ██║   ██║   ██║██║     ███████╗
#  ██║   ██║   ██║   ██║██║     ╚════██║
#  ╚██████╔╝   ██║   ██║███████╗███████║
#   ╚═════╝    ╚═╝   ╚═╝╚══════╝╚══════╝
# ============================================================
#  Project : Rotkeeper
#  Repo    : https://github.com/drawmeanelephant/rotkeeper
#  Script  : rc-utils.sh
#  Purpose : Shared Rotkeeper helper functions and runtime sanity wrappers
#  Version : 0.5.1
#  Updated : 2026-03-23
# ------------------------------------------------------------
#  Part of the Rotkeeper ritual system — bones, scripts, tombs.
# ============================================================
# Env assumptions: reads ARCHIVE_DIR, ASSETS_DIR, BONES_DIR, BOOK_REPORT_DIR, CONFIG_DIR, CONTENT_DIR, DEBUG, DOCS_DIR, DRY_RUN, HELP_DIR, INPUT_FORMAT, LOG_DIR, LOG_FILE, MARKDOWN_EXTENSIONS, META_DIR, OLIVER_BIN, OUTPUT_DIR, QUIET, RELEASE_DIR, RENDER_PROFILE, REPORT_DIR, RK_OLIVER_BIN, ROOT_DIR, ROTKEEPER_VERSION, SCRIPT_DIR, TEMPLATE_DIR, TMP_DIR, VERBOSE, VERSION, WEB_DIR (canonical via rc-env.sh / rk_load_env); overrides RK_OLIVER_BIN, RK_RENDERER, ROTKEEPER_VERSION when set.
# CWD assumptions: No CWD assumption — all paths are root-relative via ROOT_DIR/BONES_DIR/CONTENT_DIR/etc. derived from rc-env.sh; helpers rk_canonical_path/rk_canonical_or_raw resolve symlinks/portably.
# Input/Output contracts: shared helper library, not a dispatcher command. Sourcing defines helpers and loads the version but does not load the layout; scripts call `rk_init_script`, which parses common flags, installs traps, loads/validates the environment, opens a run log, and saves stdout on fd 3.
#   Provides flag/help handling, log/run wrappers, dependency gates, strict/bootstrap layout validation, source/frontmatter/sidecar helpers, version loading, portable SHA-256/mtime/find helpers, Oliver preflight, and output-ownership markers.
#   Canonical-path and delete guards reject empty/root/escaping destructive targets; callers must not delete after a failed guard. Strict validation exits on relocation/cache/layout/readiness failures. Oliver preflight writes and deletes only its own scratch files; other helper effects depend on callers.
#   Reads `ROT_SKIP_ENV`, `ROTKEEPER_VERSION`, `VERSION_FILE`, common RK_* flag defaults, `NO_COLOR`, and `TERM`; rendered navigation reads configuration. Direct execution has a no-op placeholder main.


# --- Global Flags ---
DRY_RUN=false
VERBOSE=false
QUIET=true
DEBUG=false
HELP=false
# fd 3 is only valid after rk_init_script wires it (`exec 3>&1`). Before that,
# log() must route console output to stderr or any error raised during
# environment load would die with "Bad file descriptor" instead of reporting.
RK_FD3_WIRED=false

# Parse common flags: --dry-run, --verbose, --help
# ---
# parse_flags: Interprets the whispered command-line flags (--dry-run, --verbose, --help)
# Inputs: $@ (all arguments)
# Outputs: Modifies global DRY_RUN, VERBOSE, HELP flags
# Env: Reads DEBUG, DRY_RUN, LOG_FILE, NO_COLOR, QUIET, TERM ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Interprets the whispered command-line flags (--dry-run, --verbose, --help)
# anywhere in the argument list. Command-specific arguments are skipped, not
# treated as the end of options, so a safety flag such as --dry-run is honored
# after them; callers still parse their own arguments from the full list.
parse_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version|-v) echo "$(basename "$0") v${VERSION:-unknown}"; exit 0 ;;
      --dry-run)   DRY_RUN=true; shift ;;
      --verbose)   VERBOSE=true; QUIET=false; shift ;;
      --quiet)     QUIET=true; shift ;;
      --debug)     DEBUG=true; VERBOSE=true; QUIET=false; shift ;;
      --help|-h)   HELP=true; shift ;;
      *) shift ;;
    esac
  done
}

# ---
# rk_show_help: Emit a script's canonical help text from its # @HELP ... # @END-HELP
# header block (the single sourced help source per ritual). Strips the comment
# prefix, substitutes the {VERSION} token with the loaded version, and prints to
# stdout. Never writes and does not require the environment to be loaded: help
# must stay non-mutating and must not start a workflow (enforced by the
# command-contract harness). Prints the eternal-void message when the script
# has no help block.
# Inputs: $1 (script file path, typically $0)
# Outputs: Prints the help text (or the void message) to stdout
# Env: Reads VERSION (via rk_load_version); no layout env required
# CWD: No assumption — the script path comes from the caller
# ---
rk_show_help() {
  local script_file="${1:-}"
  if [[ -z "$script_file" || ! -f "$script_file" ]]; then
    log "INFO" "No help available for this command."
    return 0
  fi
  # awk: emit only the @HELP..@END-HELP block, stripping the "# " comment prefix;
  # the {VERSION} token is filled from the loaded version so the block stays a
  # literal, non-interpolated source. Exit 1 (no block) falls through to the void.
  if awk -v version="${VERSION:-unknown}" '
    BEGIN { in_block = 0; found = 0 }
    /^[[:space:]]*# @HELP[[:space:]]*$/ { in_block = 1; found = 1; next }
    /^[[:space:]]*# @END-HELP[[:space:]]*$/ { in_block = 0; next }
    in_block == 1 {
      line = $0
      sub(/^[[:space:]]*#[[:space:]]?/, "", line)
      gsub(/\{VERSION\}/, version, line)
      print line
    }
    END { exit (found ? 0 : 1) }
  ' "$script_file"; then
    return 0
  fi
  log "INFO" "No help available for this command."
  return 0
}

# ---
# rk_render_navigation: Render the config-driven site navigation (shared
# template contract #244). Reads the `navigation` block from
# `CONFIG_DIR/rotkeeper.yaml` (label + items, each `label`/`target` with targets
# site-root-relative and an optional per-item `class`) and emits a
# `<nav aria-label="…"><ul>…</ul></nav>` fragment. The link prefix derives from
# the current page's `$assets_root` so nav hrefs resolve from any depth:
# `./assets/` → `./`, `../assets/` → `../`.
# Returns the fragment on stdout (never a partial), or empty when the block/items
# are absent so the caller (rc-oliver-adapter) leaves a `<site-nav></site-nav>`
# placeholder untouched. Navigation is raw HTML injected post-wrap, NOT an
# escaped `wrap` token — every non-literal token html-escapes, and a nav is markup.
# Inputs: $1 (assets_root — the wrap `--assets-root` value for this page)
# Env: Reads CONFIG_DIR (via rk_load_env); requires yq + jq + base64
# CWD: No assumption — config path via CONFIG_DIR
# ---
rk_render_navigation() {
  local assets_root="${1:-}"
  local cfg="$CONFIG_DIR/rotkeeper.yaml"
  [[ -f "$cfg" ]] || return 0

  local has_nav
  has_nav=$(yq e 'has("navigation")' "$cfg" 2>/dev/null || echo "false")
  [[ "$has_nav" != "true" ]] && return 0

  local label
  label=$(yq e '.navigation.label // "Site Navigation"' "$cfg" 2>/dev/null || echo "Site Navigation")
  local items_count
  items_count=$(yq e '.navigation.items | length' "$cfg" 2>/dev/null || echo "0")
  [[ "${items_count:-0}" -gt 0 ]] || return 0

  # Derive the site-relative back-prefix from this page's assets root.
  # `./assets/` → `./`; `../assets/` → `../`; unknown → `` (root-relative link).
  local prefix=""
  case "$assets_root" in
    *assets/) prefix="${assets_root%assets/}" ;;
    *)       prefix="" ;;
  esac

  # Build the fragment with real newlines (readable rendered HTML, and the
  # `$if(navigation)$` gate removes it cleanly when there are no items).
  printf '<nav aria-label="%s">\n  <ul>\n' "$label"
  local items_json
  items_json=$(yq -o=json '.navigation.items' "$cfg" 2>/dev/null || echo "[]")
  local lines nl label2 target2 cls2
  lines=$(printf '%s' "$items_json" | "$RK_JQ" -r '.[] | @base64' 2>/dev/null || echo "")
  [[ -z "$lines" ]] && return 0
  while IFS= read -r nl; do
    [[ -n "$nl" ]] || continue
    label2=$(printf '%s' "$nl" | base64 --decode 2>/dev/null | "$RK_JQ" -er '.label // ""' 2>/dev/null || echo "")
    target2=$(printf '%s' "$nl" | base64 --decode 2>/dev/null | "$RK_JQ" -er '.target // ""' 2>/dev/null || echo "")
    cls2=$(printf '%s' "$nl" | base64 --decode 2>/dev/null | "$RK_JQ" -er '.class // ""' 2>/dev/null || echo "")
    [[ -n "$label2" && -n "$target2" ]] || continue
    if [[ -n "$cls2" ]]; then
      printf '    <li><a href="%s%s" class="%s">%s</a></li>\n' "$prefix" "$target2" "$cls2" "$label2"
    else
      printf '    <li><a href="%s%s">%s</a></li>\n' "$prefix" "$target2" "$label2"
    fi
  done <<< "$lines"
  printf '  </ul>\n</nav>'
}

# Documentation chrome uses only pages in the current render plan, not the
# on-disk output tree (which may contain stale pages). Labels are escaped and
# each path segment is URL-encoded before insertion into the trusted body slot.
# Inputs: $1 (JSON page inventory), $2 (output-relative page), $3 (page title)
# Outputs: JSON with before/after HTML fragments; requires jq
rk_render_doc_navigation() {
  local inventory="$1" page="$2" title="$3"
  # shellcheck disable=SC2016  # Literal jq program.
  printf '%s' "$inventory" | "$RK_JQ" -c --arg page "$page" --arg title "$title" '
    def escaped: @html;
    def url: split("/") | map(@uri) | join("/");
    ($page | split("/")) as $parts |
    ("../" * (($parts | length) - 1)) as $prefix |
    $parts[0] as $section |
    (if $section == "help" then "Help" else "Docs" end) as $section_label |
    (map(select(.path | startswith($section + "/"))) |
      sort_by([if .path == ($section + "/index.html") then 0 else 1 end, .path])) as $pages |
    ($pages | map(.path) | index($page)) as $pos |
    def link($path; $text; $attrs):
      "<a href=\"" + $prefix + ($path | url | escaped) + "\"" + $attrs + ">" + ($text | escaped) + "</a>";
    def crumb($path; $text):
      "<li>" + (if any(.[]; .path == $path) and $path != $page
        then link($path; $text; "") else ($text | escaped) end) + "</li>";
    {
      before: ("<nav class=\"rk-doc-breadcrumbs\" aria-label=\"Breadcrumb\">\n<ol>\n" +
        (if any(.[]; .path == "index.html") then crumb("index.html"; "Home") + "\n" else "" end) +
        (if $page != ($section + "/index.html") then crumb($section + "/index.html"; $section_label) + "\n" else "" end) +
        ([range(1; ($parts | length) - 1) as $i |
          crumb(($parts[0:$i + 1] | join("/")) + "/index.html"; $parts[$i])] | join("\n")) +
        "\n<li aria-current=\"page\">" + ($title | escaped) + "</li>\n</ol>\n</nav>\n" +
        "<details class=\"rk-doc-pages\">\n<summary>Browse " + $section_label + " pages</summary>\n" +
        "<nav aria-label=\"" + $section_label + " pages\">\n<ul>\n" +
        ([$pages[] | "<li>" + link(.path; .title; if .path == $page then " aria-current=\"page\"" else "" end) + "</li>"] | join("\n")) +
        "\n</ul>\n</nav>\n</details>\n"),
      after: ("<nav class=\"rk-doc-pagination\" aria-label=\"Previous and next pages\">\n<ul>\n" +
        (if ($pages | length) > 1 then
          $pages[($pos - 1) % ($pages | length)] as $prev |
          $pages[($pos + 1) % ($pages | length)] as $next |
          "<li>" + link($prev.path; "Previous: " + $prev.title; " rel=\"prev\"") + "</li>\n" +
          "<li>" + link($next.path; "Next: " + $next.title; " rel=\"next\"") + "</li>"
        else "<li><span aria-disabled=\"true\">Previous</span></li>\n<li><span aria-disabled=\"true\">Next</span></li>" end) +
        "\n</ul>\n</nav>\n")
    }
  '
}

# The wrapper owns the document H1. Remove repeated body titles (retaining
# their attributes as an empty span, so existing fragment links still work)
# and demote other body H1s to H2. Escaped code examples are untouched.
# Inputs: $1 (rendered body), $2 (effective title)
# Outputs: normalized HTML on stdout; uses the selected Awk and JSON tools
rk_prepare_doc_body() {
  local body="$1" title="$2"
  local escaped
  escaped=$(printf '%s' "$title" | "$RK_JQ" -Rs -r '@html') || return
  # shellcheck disable=SC2016  # Literal Awk program.
  RK_DOC_TITLE="$escaped" "$RK_AWK" '
    BEGIN { RS = "\0"; ORS = ""; title = ENVIRON["RK_DOC_TITLE"] }
    function plain(s) {
      gsub(/<[^>]*>/, "", s)
      gsub(/[[:space:]]+/, " ", s)
      sub(/^ /, "", s); sub(/ $/, "", s)
      return s
    }
    {
      rest = $0; out = ""
      while (match(rest, /<[hH]1([[:space:]][^>]*)?>/)) {
        out = out substr(rest, 1, RSTART - 1)
        opening = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        if (!match(rest, /<\/[hH]1[[:space:]]*>/)) { out = out opening; break }
        text = substr(rest, 1, RSTART - 1)
        rest = substr(rest, RSTART + RLENGTH)
        if (tolower(plain(text)) == tolower(plain(title))) {
          if (tolower(opening) != "<h1>") {
            sub(/^<[hH]1/, "<span", opening)
            out = out opening "</span>"
          }
        } else {
          sub(/^<[hH]1/, "<h2", opening)
          out = out opening text "</h2>"
        }
      }
      printf "%s", out rest
    }
  ' "$body"
}

# ---
# rk_resolve_default_template: Resolve the per-site default template from the
# config-driven theme registry (#252). `theme_registry` in
# `CONFIG_DIR/rotkeeper.yaml` maps mode names → template files; the `default`
# entry selects the site-wide theme and wins over the legacy `default_template`
# key. Registered entries are validated at resolution (each value must exist
# under `$TEMPLATE_DIR`, WARN on a dangling entry), and a missing or
# unresolvable default falls back to the first available template in
# `$TEMPLATE_DIR`. Per-page `template:` frontmatter is resolved separately by
# the render adapter and still wins over this default.
# Returns the resolved template file name on stdout (never empty when
# TEMPLATE_DIR holds templates).
# Inputs: none
# Env: Reads CONFIG_DIR + TEMPLATE_DIR (via rk_load_env); requires yq
# CWD: No assumption — config path via CONFIG_DIR
# ---
rk_resolve_default_template() {
  local tpl_dir="${TEMPLATE_DIR:-}"
  if [[ -z "$tpl_dir" ]]; then
    log "WARN" "TEMPLATE_DIR unset; cannot resolve a default template"
    return 0
  fi

  local cfg="$CONFIG_DIR/rotkeeper.yaml"
  local tpl=""

  if [[ -f "$cfg" ]]; then
    # Validate registered entries: every theme_registry value must exist.
    local name value
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      value=$(yq e ".theme_registry[\"$name\"] // \"\"" "$cfg" 2>/dev/null || echo "")
      if [[ -n "$value" && ! -f "$tpl_dir/$value" ]]; then
        log "WARN" "theme_registry entry '$name' -> '$value' missing in $tpl_dir; ignoring"
      fi
    done < <(yq e '.theme_registry | keys[]' "$cfg" 2>/dev/null || true)

    # Registry default wins; the legacy key is the fallback.
    tpl=$(yq e '.theme_registry.default // .default_template // ""' "$cfg" 2>/dev/null || echo "")
  fi

  if [[ -z "$tpl" || ! -f "$tpl_dir/$tpl" ]]; then
    [[ -n "$tpl" ]] && log "WARN" "Default template '$tpl' missing in $tpl_dir; falling back to first available"
    local choices=()
    local f
    while IFS= read -r f; do
      [[ -f "$f" ]] && choices+=("$(basename "$f")")
    done < <(find "$tpl_dir" -maxdepth 1 -name '*.html' 2>/dev/null | sort)
    if [[ ${#choices[@]} -gt 0 ]]; then
      tpl="${choices[0]}"
    else
      log "ERROR" "No templates found in $tpl_dir; cannot resolve a default"
      tpl=""
    fi
  fi

  log "INFO" "Resolved default template: $tpl"
  printf '%s' "$tpl"
}

# Default help handler (can be overridden by scripts)
# ---
# show_help: Emit the script's canonical help block via rk_show_help, or the
# eternal void when the script has no manual. Returns so callers keep control
# of their own exit status (rk_init_script's --help path exits 0; rc-bump's
# error paths do `show_help; exit 1`). Scripts that need an exit code from
# show_help itself (rc-scan's `show_help 2`) define a thin wrapper.
# ---
if ! declare -f show_help > /dev/null; then
  show_help() {
    rk_show_help "$0"
  }
fi

# Terminal color helper: true when stdout is a TTY and NO_COLOR is unset.
# Respects NO_COLOR (https://no-color.org) and TERM=dumb; checks fd 3 (saved stdout) and fd 1.
rk_has_color() {
  if [[ -n "${NO_COLOR:-}" ]]; then return 1; fi
  if [[ "${TERM:-}" == "dumb" ]]; then return 1; fi
  if [[ -t 3 ]] || [[ -t 1 ]]; then return 0; fi
  return 1
}

# Logging function: prints timestamped messages and writes to $LOG_FILE if set
# ---
# log: Writes timestamped missives to the console and to the sacred $LOG_FILE
# Inputs: $1 (Level: INFO, ERROR, WARN), $2+ (Message)
# ---
log() {
  local level="$1"; shift
  local ts
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  local msg="[$ts] [$level] $*"

  # Three-tier verbosity filter for standard stdout
  # Console target: fd 3 once rk_init_script wires it, stderr before that.
  if [[ "$level" == "MARKER" ]]; then
    local marker_out="$*"
    if rk_has_color; then
      if [[ "$marker_out" == "✓"* ]]; then
        marker_out=$'\033[32m'"$marker_out"$'\033[0m'
      elif [[ "$marker_out" == "⚠️"* || "$marker_out" == *"warning"* || "$marker_out" == *"WARN"* ]]; then
        marker_out=$'\033[33m'"$marker_out"$'\033[0m'
      elif [[ "$marker_out" == "📄"* ]]; then
        marker_out=$'\033[36m'"$marker_out"$'\033[0m'
      elif [[ "$marker_out" == "✗"* || "$marker_out" == "❌"* ]]; then
        marker_out=$'\033[31m'"$marker_out"$'\033[0m'
      fi
    fi
    if [[ "${RK_FD3_WIRED:-false}" == true ]]; then echo "$marker_out" >&3; else echo "$marker_out" >&2; fi
  elif [[ "$level" == "WARN" ]]; then
    # Warnings are user-facing diagnostics: never suppressed by --quiet, and
    # always on stderr so stdout stays reserved for progress/success markers.
    echo "$msg" >&2
  elif [[ "$QUIET" == true && ( "$level" == "INFO" || "$level" == "DEBUG" || "$level" == "DRY-RUN" ) ]]; then
    : # Skip stdout
  elif [[ "$level" == "DEBUG" && "$DEBUG" != true ]]; then
    : # Skip stdout
  else
    if [[ "${RK_FD3_WIRED:-false}" == true ]]; then echo "$msg" >&3; else echo "$msg" >&2; fi
  fi

  # Always write standard logs to file if present (plain, no ANSI)
  # SIDE EFFECT (write): appends each message to bones/logs/<ritual>-<ts>.log
  if [[ -n "${LOG_FILE:-}" ]]; then
    if [[ "$level" == "MARKER" ]]; then
      echo "[$ts] [MARKER] $*" >> "$LOG_FILE"
    else
      echo "$msg" >> "$LOG_FILE"
    fi
  fi
}

# ---
# run: Dry-run/verbose wrapper for commands.
# Inputs: $@ (command and args)
# Outputs: Logs DRY-RUN when enabled; otherwise executes command via `command`
# Env: Reads BONES_DIR, DRY_RUN, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Runner: dry-run and verbose wrapper for commands
run() {
  if [[ "${DRY_RUN:-false}" == true ]]; then
    log "DRY-RUN" "$*"
  else
    [[ "$VERBOSE" == true ]] && log "INFO" "$*"
    command "$@"
  fi
}

# Require explicitly listed command-line tools (use in main scripts)
# ---
# require_bins: Checks if the required earthly binaries exist in the PATH
# Inputs: $@ (List of binary names like 'jq' or 'gawk')
# Outputs: Exits with code 2 if a tool is missing
# Env: No env vars (pure args/stdin)
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Checks if the required earthly binaries exist in the PATH
require_bins() {
  for cmd in "$@"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      local hint=""
      case "$(uname -s 2>/dev/null || echo Unknown)" in
        Darwin*) hint=" (try: brew install $cmd)" ;;
        Linux*)  hint=" (try: sudo apt-get install $cmd)" ;;
      esac
      # Tailor known names
      if [[ "$cmd" == "yq" ]]; then
        case "$(uname -s 2>/dev/null || echo Unknown)" in
          Darwin*) hint=" (try: brew install yq — mikefarah/yq v4+)" ;;
          Linux*)  hint=" (try: sudo snap install yq or brew install yq — https://github.com/mikefarah/yq)" ;;
        esac
      elif [[ "$cmd" == "gawk" ]]; then
        case "$(uname -s 2>/dev/null || echo Unknown)" in
          Darwin*) hint=" (try: brew install gawk)" ;;
          Linux*)  hint=" (try: sudo apt-get install gawk)" ;;
        esac
      fi
      log "ERROR" "Missing required dependency: $cmd$hint"
      {
        echo "ERROR: Missing required dependency: $cmd$hint" >&3
      } 2>/dev/null || echo "ERROR: Missing required dependency: $cmd$hint" >&2
      exit 2
    fi
  done
}

# Portable SHA-256 checksum: prefer sha256sum (Linux), fall back to
# shasum -a 256 (macOS) so scripts run on either without coreutils.
rk_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$@"
  else
    log "ERROR" "Missing SHA-256 tool: need sha256sum or shasum"
    return 1
  fi
}

# Preflight that a SHA-256 tool exists before checksum-using code runs.
require_sha256() {
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    log "ERROR" "Missing SHA-256 tool: need sha256sum or shasum (e.g. brew install coreutils)"
    exit 2
  fi
}

# Portable file modification time in epoch seconds: GNU `stat -c %Y` (Linux)
# falls back to BSD `stat -f %m` (macOS). Prints nothing when stat is missing.
rk_mtime() {
  local path="$1"
  stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null
}

# Build N levels of "../" using only Bash (replaces hidden `seq` usage).
rk_up_dirs() {
  local n="${1:-0}" i=0 out=""
  for ((i = 0; i < n; i++)); do
    out+="../"
  done
  printf '%s' "$out"
}

# Require yq version 4.x or higher (Go-based CLI)
require_yq_version() {
  if ! yq eval '.foo' <<< 'foo: bar' >/dev/null 2>&1; then
    local hint="Install from https://github.com/mikefarah/yq"
    case "$(uname -s 2>/dev/null || echo Unknown)" in
      Darwin*) hint="try: brew install yq — $hint" ;;
      Linux*)  hint="try: sudo snap install yq or brew install yq — $hint" ;;
    esac
    log "ERROR" "yq version 4.x required. $hint"
    {
      echo "ERROR: yq version 4.x required. $hint" >&3
    } 2>/dev/null || echo "ERROR: yq version 4.x required. $hint" >&2
    exit 2
  fi
}

# Select both tools before loading the layout. Plain POSIX awk stays on PATH.
rk_select_tools() {
  RK_AWK=gawk
  RK_JQ=jq
  case "${RK_BLOOD:-0}" in
    0) return 0 ;;
    1) RK_AWK=bawk; RK_JQ=bjq ;;
    *) echo "ERROR: RK_BLOOD must be 0 or 1." >&2; return 2 ;;
  esac

  local tool version probe
  for tool in "$RK_AWK" "$RK_JQ"; do
    if ! version=$("$tool" --version 2>/dev/null) || [[ "$version" != "$tool "[0-9]* ]]; then
      echo "ERROR: RK_BLOOD=1 requires $tool on PATH. Install bawk 0.1.3 and bjq 0.1.2 or unset RK_BLOOD." >&2
      return 2
    fi
  done
  if ! probe=$(RK_VALUE=ABC "$RK_AWK" 'BEGIN { print tolower(ENVIRON["RK_VALUE"]) }') || [[ "$probe" != abc ]]; then
    echo "ERROR: bawk failed the ENVIRON and tolower check. Use bawk 0.1.3 or unset RK_BLOOD." >&2
    return 2
  fi
  if ! probe=$(printf '<&' | "$RK_JQ" -Rs -r '@html') || [[ "$probe" != '&lt;&amp;' ]]; then
    echo "ERROR: bjq failed HTML escaping. Use bjq 0.1.2 or unset RK_BLOOD." >&2
    return 2
  fi
}

require_site_awk() {
  [[ "$RK_AWK" == bawk ]] && return 0
  if ! command -v gawk >/dev/null 2>&1 || ! gawk --version 2>&1 | grep -i 'GNU Awk' >/dev/null; then
    local hint="Install it via: brew install gawk"
    case "$(uname -s 2>/dev/null || echo Unknown)" in
      Darwin*) hint="Install it via: brew install gawk" ;;
      Linux*)  hint="Install it via: sudo apt-get install gawk" ;;
    esac
    log "ERROR" "GNU Awk required. $hint"
    {
      echo "ERROR: GNU Awk required. $hint" >&3
    } 2>/dev/null || echo "ERROR: GNU Awk required. $hint" >&2
    exit 2
  fi
}

# Private scratch directory of the in-flight preflight smoke render; the EXIT
# teardown removes it when a run is interrupted mid-render.
RK_OLIVER_PREFLIGHT_SCRATCH=""

# ---
# rk_markdown_extension_flags: Map the markdown_extensions names loaded from
# rotkeeper.yaml (MARKDOWN_EXTENSIONS, space-separated) to Oliver
# `render --from markdown` extension flags. Each accepted name maps to its
# same-named --flag. The --obsidian preset is rejected by policy: it bundles
# task-lists and footnotes, which contradict the documented literal-render
# boundary (see oliver-contract.md and rc-test.sh contract-table checks).
# Inputs: reads MARKDOWN_EXTENSIONS
# Outputs: prints one --flag per line on stdout
# Returns: 0 when every name maps; 1 with the invalid names on stderr so
#   preflight and the adapter fail instead of silently dropping the config
# ---
rk_markdown_extension_flags() {
  local IFS=' '
  local name
  local -a flags=() invalid=()
  for name in ${MARKDOWN_EXTENSIONS:-}; do
    case "$name" in
      wikilinks|callouts|smartypants|footnotes|definition-lists|heading-attributes|strikethrough|heading-ids|task-lists|highlights|math|comments|embeds)
        flags+=("--$name")
        ;;
      obsidian)
        invalid+=("obsidian (preset rejected: list individual extension names)")
        ;;
      *)
        invalid+=("$name")
        ;;
    esac
  done
  if (( ${#invalid[@]} > 0 )); then
    printf 'unknown markdown_extensions name(s): %s\n' "${invalid[*]}" >&2
    return 1
  fi
  if (( ${#flags[@]} > 0 )); then
    printf '%s\n' "${flags[@]}"
  fi
  return 0
}

# ---
# rk_oliver_preflight: The single Oliver availability check (Slice 1B). Resolves
# the binary (RK_OLIVER_BIN override, then PATH discovery), asserts
# executability, and smoke-renders a one-heading document through the real
# Oliver CLI (oliver render --from markdown, plus --to xhtml when render_profile
# in rotkeeper.yaml selects it, plus any markdown_extensions flags when the
# input format is markdown — an unknown name or a binary that predates a flag
# fails here) to prove the binary actually runs and emits HTML.
# Oliver's CLI is provisional and has no stable release yet, so the live smoke
# render is the compatibility gate (see oliver-contract.md). Prints one
# actionable setup message on failure.
# Inputs: reads RK_OLIVER_BIN and RENDER_PROFILE; uses a private mktemp dir under TMP_DIR for the smoke document
# Outputs: sets OLIVER_BIN to the resolved executable on success
# Env: Reads BONES_DIR, DRY_RUN, INPUT_FORMAT, OLIVER_BIN, OUTPUT_DIR, QUIET ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# Returns: 0 on pass; 1 on failure
# ---
rk_oliver_preflight() {
  local candidate="" reason="" smoke_status=0
  local smoke_dir="" smoke_doc="" smoke_out="" smoke_err="" smoke_head=""
  local smoke_ext_err="" smoke_ext_flag=""
  local -a smoke_cmd=()
  local profile="${RENDER_PROFILE:-html}"
  local path_oliver=""
  OLIVER_BIN=""

  candidate="${RK_OLIVER_BIN:-}"
  if [[ -n "$candidate" ]]; then
    if [[ ! -x "$candidate" ]]; then
      reason="RK_OLIVER_BIN is set but not executable: $candidate"
    fi
  else
    candidate="$(command -v oliver 2>/dev/null || true)"
    if [[ -z "$candidate" ]]; then
      reason="no Oliver binary found: RK_OLIVER_BIN is unset and 'oliver' is not on PATH"
    elif [[ ! -x "$candidate" ]]; then
      reason="found 'oliver' on PATH but it is not executable: $candidate"
    fi
  fi

  if [[ -z "$reason" ]]; then
    # SIDE EFFECT (write): creates bones/tmp and a private per-run scratch dir, so concurrent runs never share smoke files
    if ! mkdir -p "$TMP_DIR" || ! smoke_dir="$(mktemp -d "$TMP_DIR/oliver-preflight.XXXXXX")"; then
      reason="cannot create a preflight scratch directory under $TMP_DIR"
    fi
  fi

  if [[ -z "$reason" ]]; then
    RK_OLIVER_PREFLIGHT_SCRATCH="$smoke_dir"
    smoke_doc="$smoke_dir/smoke.md"
    smoke_out="$smoke_dir/smoke.html"
    smoke_err="$smoke_dir/smoke.log"
    printf '# preflight smoke\n' > "$smoke_doc"
    smoke_cmd=("$candidate" render --from "${INPUT_FORMAT:-markdown}")
    if [[ "$profile" == "xhtml" ]]; then
      smoke_cmd+=(--to xhtml)
    fi
    # markdown_extensions (#402): the smoke render carries the configured
    # flags, so an unknown name or a binary that predates a flag fails here
    # instead of silently rendering without it. Markdown-only per Oliver's CLI.
    if [[ -z "$reason" && "${INPUT_FORMAT:-markdown}" == "markdown" && -n "${MARKDOWN_EXTENSIONS:-}" ]]; then
      smoke_ext_err=""
      if ! smoke_ext_err="$(rk_markdown_extension_flags 2>&1)"; then
        reason="invalid markdown_extensions in config: $smoke_ext_err"
      else
        while IFS= read -r smoke_ext_flag; do
          [[ -n "$smoke_ext_flag" ]] && smoke_cmd+=("$smoke_ext_flag")
        done <<< "$smoke_ext_err"
      fi
    fi
    if [[ -z "$reason" ]]; then
      "${smoke_cmd[@]}" < "$smoke_doc" > "$smoke_out" 2> "$smoke_err" || smoke_status=$?
    fi
    if [[ -n "$reason" ]]; then
      : # config-level failure already recorded; smoke never ran
    elif [[ "$smoke_status" -ne 0 ]]; then
      reason="Oliver binary runs but failed its smoke render (exit $smoke_status)"
      if [[ -s "$smoke_err" ]]; then
        reason="$reason: $(head -n 1 "$smoke_err")"
      fi
    elif [[ ! -s "$smoke_out" ]]; then
      reason="Oliver binary produced empty output on its smoke render"
    elif ! grep -Eq '<[A-Za-z][A-Za-z0-9]*[[:space:]/>]' "$smoke_out"; then
      # Oliver emits HTML elements for the smoke document in every input format
      # and profile; plain text means an impostor such as /bin/echo.
      smoke_head="$(head -n 1 "$smoke_out")"
      reason="smoke render produced no HTML, so '$candidate' does not look like Oliver (stdout began: ${smoke_head:0:80})"
    fi
    rk_oliver_preflight_cleanup
  fi

  if [[ -z "$reason" ]]; then
    OLIVER_BIN="$candidate"
    log "INFO" "Oliver preflight passed: $OLIVER_BIN"
    return 0
  fi

  log "ERROR" "Oliver preflight failed: $reason"
  {
    echo "ERROR: Oliver preflight failed: $reason"
    # One-line tried candidates for copy-paste diagnosis
    path_oliver="$(command -v oliver 2>/dev/null || echo none)"
    echo "Tried: RK_OLIVER_BIN=${RK_OLIVER_BIN:-unset}, PATH oliver=$path_oliver"
    cat <<'OLIVER_GUIDE_EOF'
Fix: install the Oliver renderer, then either:
  export RK_OLIVER_BIN=/path/to/oliver
  # or ensure 'oliver' is on PATH
Full install steps (macOS/Linux): see home/content/docs/oliver-contract.md (Install paths)
OLIVER_GUIDE_EOF
  } >&3
  return 1
}

# ---
# rk_oliver_preflight_cleanup: Removes the in-flight preflight scratch directory.
# Inputs: reads RK_OLIVER_PREFLIGHT_SCRATCH
# Outputs: clears RK_OLIVER_PREFLIGHT_SCRATCH; idempotent
# ---
rk_oliver_preflight_cleanup() {
  local dir="${RK_OLIVER_PREFLIGHT_SCRATCH:-}"
  RK_OLIVER_PREFLIGHT_SCRATCH=""
  [[ -n "$dir" ]] || return 0
  # SIDE EFFECT (delete): removes this run's smoke doc/output/stderr and its private dir under bones/tmp
  rm -f "$dir/smoke.md" "$dir/smoke.html" "$dir/smoke.log"
  rmdir "$dir" 2>/dev/null || true
}

# Output tree ownership marker. Stale-output deletion is only permitted when
# the output tree carries this marker, proving a generator produced it.
OUTPUT_MARKER_NAME=".rotkeeper-generated"

# ---
# mark_output_generated: Claim an output directory as generated.
# Inputs: $1 (output dir, defaults to OUTPUT_DIR)
# Outputs: Creates $out_dir/$OUTPUT_MARKER_NAME; respects DRY_RUN
# Env: Reads BONES_DIR, CONFIG_DIR, DRY_RUN, OUTPUT_DIR, QUIET, ROOT_DIR ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
mark_output_generated() {
  local out_dir="${1:-${OUTPUT_DIR:-}}"
  if [[ -z "$out_dir" ]]; then
    log "ERROR" "Cannot mark output tree: OUTPUT_DIR is not set"
    return 1
  fi
  if [[ "${DRY_RUN:-false}" == true ]]; then
    log "DRY-RUN" "Would mark output tree as generated: $out_dir/$OUTPUT_MARKER_NAME"
    return 0
  fi
  # SIDE EFFECT (write): creates the output tree if missing and drops/truncates its .rotkeeper-generated marker
  mkdir -p "$out_dir"
  : > "$out_dir/$OUTPUT_MARKER_NAME"
  log "INFO" "Output tree marked as generated: $out_dir/$OUTPUT_MARKER_NAME"
}

# ---
# output_is_generated: Test whether an output tree is marked as generated.
# Inputs: $1 (output dir, defaults to OUTPUT_DIR)
# Outputs: Returns 0 if marker file exists, 1 otherwise
# Env: Reads ASSETS_DIR, BONES_DIR, CONFIG_DIR, CONTENT_DIR, DOCS_DIR, META_DIR ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
output_is_generated() {
  local out_dir="${1:-${OUTPUT_DIR:-}}"
  [[ -n "$out_dir" && -f "$out_dir/$OUTPUT_MARKER_NAME" ]]
}




# ---
# rk_is_path_cache_key: Allowlist of the keys init serializes into the paths
# cache. rc-env.sh exports only these from the cache and strict validation
# rejects any other key, so a crafted cache cannot inject variables such as
# PATH, IFS, or RK_OLIVER_BIN into every command.
# Inputs: $1 (key)
# Outputs: Returns 0 for a known path key, 1 otherwise
# Env: No env vars (pure args)
# CWD: No assumption
# ---
rk_is_path_cache_key() {
  case "${1:-}" in
    ROOT_DIR|BONES_DIR|SCRIPT_DIR|CONFIG_DIR|LOG_DIR|TMP_DIR|ARCHIVE_DIR|RELEASE_DIR|REPORT_DIR|BOOK_REPORT_DIR|META_DIR|TEMPLATE_DIR|ASSETS_DIR|CONTENT_DIR|OUTPUT_DIR|DOCS_DIR|HELP_DIR|WEB_DIR) return 0 ;;
    *) return 1 ;;
  esac
}

# ---
# validate_layout_alignment: Validates configured path cache against current runtime context.
# Ensures the repository has not been broken, moved, or corrupted since initialization.
# Inputs: $1 (mode: strict | bootstrap)
# Outputs: Exits 1 on relocation/coherence/layout mismatch or unexpected cache entries
# Env: Reads ARCHIVE_DIR, ASSETS_DIR, BONES_DIR, BOOK_REPORT_DIR, CONFIG_DIR, CONTENT_DIR, DOCS_DIR, HELP_DIR, LOG_DIR, META_DIR, OUTPUT_DIR, RELEASE_DIR, REPORT_DIR, ROOT_DIR, SCRIPT_DIR, TEMPLATE_DIR, TMP_DIR, WEB_DIR (via rc-env.sh / rk_load_env); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — config discovery and the boundary root anchor on the rc-env.sh cached ROOT_DIR only; never consults PWD
# ---
validate_layout_alignment() {
  local mode="${1:-strict}"

  # Root-relative anchor: derivation must come from the rc-env.sh cached
  # ROOT_DIR. A missing ROOT_DIR is a bootstrap ordering bug, so fail closed
  # instead of silently validating the caller's CWD.
  local root_fallback="${ROOT_DIR:?ROOT_DIR is unset; load rc-env.sh via rk_load_env before validating layout alignment}"
  if [[ "$mode" == "bootstrap" ]]; then
      # Init may replace an invalid cache, never use it to select write targets.
      # Check every derived destination before logs, chmod, mkdir, or yq writes.
      local canon_root canon_val p_name
      # Portable canonicalization: realpath/readlink -m are GNU-only, so fall
      # back through rk_canonical_path (and finally the raw path, as the
      # strict branch does) instead of hard-requiring GNU coreutils.
      canon_root=$(rk_canonical_or_raw "$root_fallback")
      for p_name in BONES_DIR SCRIPT_DIR CONFIG_DIR LOG_DIR TMP_DIR ARCHIVE_DIR RELEASE_DIR REPORT_DIR BOOK_REPORT_DIR META_DIR TEMPLATE_DIR ASSETS_DIR CONTENT_DIR OUTPUT_DIR DOCS_DIR HELP_DIR WEB_DIR CONFIG_TARGET; do
          canon_val="${!p_name}"
          # Resolve leaf symlinks first, including dangling ones: plain
          # readlink works on BSD, while readlink -f needs the target to
          # exist and rk_canonical_path keeps a non-directory leaf literal.
          local link_depth=0
          while [[ -L "$canon_val" && $link_depth -lt 40 ]]; do
              local link_target
              link_target=$(readlink "$canon_val" 2>/dev/null) || break
              [[ "$link_target" == /* ]] || link_target="$(dirname "$canon_val")/$link_target"
              canon_val="$link_target"
              link_depth=$((link_depth + 1))
          done
          canon_val=$(rk_canonical_or_raw "$canon_val")
          if [[ "$canon_val" != "$canon_root/"* ]]; then
              echo "[ERROR] Structural coherence violation." >&2
              echo "  -> $p_name ($canon_val) escapes Root Dir ($canon_root)." >&2
              exit 1
          fi
      done
      return 0
  fi
  local target_config="${CONFIG_DIR:-${root_fallback}/bones/config}/rotkeeper.yaml"
  if [[ ! -f "$target_config" ]]; then
    target_config="${root_fallback}/config/rotkeeper.yaml"
  fi

  local style="crypt"
  local config_source="layout default"

  local expected_content
  local expected_output
  local expected_bones
  local expected_templates
  local expected_assets
  local expected_docs
  local expected_meta

  if [[ -f "$target_config" ]]; then
      style=$(yq eval '.layout_style // "crypt"' "$target_config" 2>/dev/null || echo "crypt")

      local has_paths
      has_paths=$(yq eval 'has("paths")' "$target_config" 2>/dev/null || echo "false")

      if [[ "$has_paths" == "true" ]]; then
          config_source="config paths"
          local saved_root
          saved_root=$(yq eval '.paths.ROOT_DIR // ""' "$target_config" 2>/dev/null)

          if [[ -n "$saved_root" && "$saved_root" != "$root_fallback" ]]; then
              if [[ "$mode" != "bootstrap" ]]; then
                  echo "[ERROR] Environment relocation mismatch detected." >&2
                  echo "  -> Expected Root (from config) : $saved_root" >&2
                  echo "  -> Actual Root (runtime)       : $root_fallback" >&2
                  echo "  -> Fix: Reinitialize environment using './rotkeeper.sh init' to repair paths." >&2
                  exit 1
              fi
          fi

          # Every cache entry must be an allowlisted key with a one-line string
          # value. Keys are JSON-encoded so a key containing a newline or quote
          # cannot pass as one or more allowlisted names.
          if [[ "$mode" != "bootstrap" ]]; then
              local cache_ok cache_key
              while IFS=' ' read -r cache_ok cache_key; do
                  [[ -z "$cache_ok" && -z "$cache_key" ]] && continue
                  cache_key="${cache_key#\"}"
                  cache_key="${cache_key%\"}"
                  if [[ "$cache_ok" != "true" ]] || ! rk_is_path_cache_key "$cache_key"; then
                      echo "[ERROR] Corrupted path cache." >&2
                      echo "  -> Unexpected key or non-path value in config paths: $cache_key" >&2
                      echo "  -> Fix: Configuration state is corrupted. Run './rotkeeper.sh init' to heal." >&2
                      exit 1
                  fi
              done < <(yq eval '.paths | to_entries | .[] | (((.value | tag) == "!!str" and (.value | test("[\r\n]") | not)) | @json) + " " + (.key | @json)' "$target_config" 2>/dev/null || true)
          fi

          expected_content=$(yq eval '.paths.CONTENT_DIR // ""' "$target_config" 2>/dev/null)
          expected_output=$(yq eval '.paths.OUTPUT_DIR // ""' "$target_config" 2>/dev/null)
          expected_bones=$(yq eval '.paths.BONES_DIR // ""' "$target_config" 2>/dev/null)
          expected_templates=$(yq eval '.paths.TEMPLATE_DIR // ""' "$target_config" 2>/dev/null)
          expected_assets=$(yq eval '.paths.ASSETS_DIR // ""' "$target_config" 2>/dev/null)
          expected_docs=$(yq eval '.paths.DOCS_DIR // ""' "$target_config" 2>/dev/null)
          expected_meta=$(yq eval '.paths.META_DIR // ""' "$target_config" 2>/dev/null)

          # Validate internal path coherency: ensure paths are within ROOT_DIR.
          # Keys without a layout expectation below are checked as loaded.
          if [[ "$mode" != "bootstrap" ]]; then
              for p_name in CONTENT_DIR OUTPUT_DIR BONES_DIR TEMPLATE_DIR ASSETS_DIR DOCS_DIR META_DIR SCRIPT_DIR CONFIG_DIR LOG_DIR TMP_DIR ARCHIVE_DIR RELEASE_DIR REPORT_DIR BOOK_REPORT_DIR HELP_DIR WEB_DIR; do
                  local p_val="${!p_name:-}"
                  if [[ "$p_name" == "CONTENT_DIR" ]]; then p_val="$expected_content"; fi
                  if [[ "$p_name" == "OUTPUT_DIR" ]]; then p_val="$expected_output"; fi
                  if [[ "$p_name" == "BONES_DIR" ]]; then p_val="$expected_bones"; fi
                  if [[ "$p_name" == "TEMPLATE_DIR" ]]; then p_val="$expected_templates"; fi
                  if [[ "$p_name" == "ASSETS_DIR" ]]; then p_val="$expected_assets"; fi
                  if [[ "$p_name" == "DOCS_DIR" ]]; then p_val="$expected_docs"; fi
                  if [[ "$p_name" == "META_DIR" ]]; then p_val="$expected_meta"; fi

                  if [[ -z "$p_val" || "$p_val" == "null" ]]; then
                      echo "[ERROR] Corrupted path cache." >&2
                      echo "  -> Expected value for $p_name is empty or missing in config paths." >&2
                      echo "  -> Fix: Configuration state is corrupted. Run './rotkeeper.sh init' to heal." >&2
                      exit 1
                  fi

                  # Init writes absolute paths; a relative value would resolve
                  # against the caller's CWD rather than the repository root.
                  if [[ "$p_val" != /* ]]; then
                      echo "[ERROR] Corrupted path cache." >&2
                      echo "  -> $p_name is not an absolute path: $p_val" >&2
                      echo "  -> Fix: Configuration state is corrupted. Run './rotkeeper.sh init' to heal." >&2
                      exit 1
                  fi

                  local canon_val
                  canon_val=$(realpath -m "$p_val" 2>/dev/null || readlink -m "$p_val" 2>/dev/null || echo "$p_val")
                  local canon_root
                  canon_root=$(realpath -m "$root_fallback" 2>/dev/null || readlink -m "$root_fallback" 2>/dev/null || echo "$root_fallback")

                  # Boundary check using strict path suffix to prevent "repo-malicious" substring matching "repo"
                  if [[ -n "$canon_val" && "$canon_val" != "$canon_root" && "$canon_val" != "$canon_root/"* ]]; then
                      echo "[ERROR] Structural coherence violation." >&2
                      echo "  -> $p_name ($canon_val) escapes Root Dir ($canon_root)." >&2
                      echo "  -> Fix: Ensure paths remain inside the repository boundary." >&2
                      exit 1
                  fi
              done
          fi
      fi
  fi

  # Fallback BHO baseline checks if paths aren't explicitly serialized
  if [[ "$config_source" == "layout default" ]]; then
      case "${style,,}" in
        "busy")
          expected_bones="$root_fallback/bones"
          expected_content="$root_fallback/home/content"
          expected_output="$root_fallback/output"
          expected_templates="$root_fallback/templates"
          expected_assets="$root_fallback/assets"
          expected_docs="$expected_content/docs"
          expected_meta="$expected_bones/meta"
          ;;
        "sterile")
          expected_bones="$root_fallback/bones"
          expected_content="$root_fallback/src/content"
          expected_output="$root_fallback/dist"
          expected_templates="$root_fallback/config/templates"
          expected_assets="$root_fallback/src/assets"
          expected_docs="$expected_content/docs"
          expected_meta="$expected_bones/meta"
          ;;
        "crypt"|*)
          expected_bones="$root_fallback/bones"
          expected_content="$root_fallback/home/content"
          expected_output="$root_fallback/output"
          expected_templates="$expected_bones/templates"
          expected_assets="$root_fallback/home/assets"
          expected_docs="$expected_content/docs"
          expected_meta="$expected_bones/meta"
          ;;
      esac
  fi

  # Validate runtime BHO values against expectations
  if [[ "$mode" != "bootstrap" ]]; then
      for p_name in CONTENT_DIR OUTPUT_DIR BONES_DIR TEMPLATE_DIR ASSETS_DIR DOCS_DIR META_DIR; do
          local runtime_val="${!p_name:-}"
          local expected_val=""
          if [[ "$p_name" == "CONTENT_DIR" ]]; then expected_val="$expected_content"; fi
          if [[ "$p_name" == "OUTPUT_DIR" ]]; then expected_val="$expected_output"; fi
          if [[ "$p_name" == "BONES_DIR" ]]; then expected_val="$expected_bones"; fi
          if [[ "$p_name" == "TEMPLATE_DIR" ]]; then expected_val="$expected_templates"; fi
          if [[ "$p_name" == "ASSETS_DIR" ]]; then expected_val="$expected_assets"; fi
          if [[ "$p_name" == "DOCS_DIR" ]]; then expected_val="$expected_docs"; fi
          if [[ "$p_name" == "META_DIR" ]]; then expected_val="$expected_meta"; fi

          # Use canonical paths for validation to avoid symlink/relative path false mismatches
          local c_runtime c_expected
          c_runtime=$(realpath -m "$runtime_val" 2>/dev/null || readlink -m "$runtime_val" 2>/dev/null || echo "$runtime_val")
          c_expected=$(realpath -m "$expected_val" 2>/dev/null || readlink -m "$expected_val" 2>/dev/null || echo "$expected_val")

          if [[ -n "$c_runtime" && -n "${c_expected:-}" && "$c_runtime" != "$c_expected" ]]; then
              echo "[ERROR] Environment layout mismatch detected for $p_name." >&2
              echo "  -> Expected (from $config_source) : $c_expected" >&2
              echo "  -> Actual (runtime)       : $c_runtime" >&2
              echo "  -> Fix: Configuration state is corrupted. Run './rotkeeper.sh init' to heal." >&2
              exit 1
          fi
      done

      # Strict Mid-flight layout change check (when paths exist but layout differs)
      if [[ "$config_source" == "config paths" ]]; then
          local layout_expected_content layout_expected_output layout_expected_templates layout_expected_assets layout_expected_docs layout_expected_meta layout_expected_bones
          case "${style,,}" in
            "busy")
              layout_expected_content="$root_fallback/home/content"
              layout_expected_output="$root_fallback/output"
              layout_expected_templates="$root_fallback/templates"
              layout_expected_assets="$root_fallback/assets"
              layout_expected_docs="$layout_expected_content/docs"
              layout_expected_bones="$root_fallback/bones"
              layout_expected_meta="$layout_expected_bones/meta"
              ;;
            "sterile")
              layout_expected_content="$root_fallback/src/content"
              layout_expected_output="$root_fallback/dist"
              layout_expected_templates="$root_fallback/config/templates"
              layout_expected_assets="$root_fallback/src/assets"
              layout_expected_docs="$layout_expected_content/docs"
              layout_expected_bones="$root_fallback/bones"
              layout_expected_meta="$layout_expected_bones/meta"
              ;;
            "crypt"|*)
              layout_expected_content="$root_fallback/home/content"
              layout_expected_output="$root_fallback/output"
              layout_expected_templates="$root_fallback/bones/templates"
              layout_expected_assets="$root_fallback/home/assets"
              layout_expected_docs="$layout_expected_content/docs"
              layout_expected_bones="$root_fallback/bones"
              layout_expected_meta="$layout_expected_bones/meta"
              ;;
          esac

          local layout_mismatch=false
          local changed_prop=""
          local c_cached c_layout

          for chk in "CONTENT_DIR:$layout_expected_content:$expected_content" "OUTPUT_DIR:$layout_expected_output:$expected_output" "TEMPLATE_DIR:$layout_expected_templates:$expected_templates" "ASSETS_DIR:$layout_expected_assets:$expected_assets" "DOCS_DIR:$layout_expected_docs:$expected_docs" "META_DIR:$layout_expected_meta:$expected_meta"; do
              local p_name="${chk%%:*}"
              local rest="${chk#*:}"
              local l_exp="${rest%%:*}"
              local c_exp="${rest#*:}"

              c_layout=$(realpath -m "$l_exp" 2>/dev/null || echo "$l_exp")
              c_cached=$(realpath -m "$c_exp" 2>/dev/null || echo "$c_exp")

              if [[ "$c_layout" != "$c_cached" ]]; then
                  layout_mismatch=true
                  changed_prop="$p_name"
                  break
              fi
          done

          if [[ "$layout_mismatch" == "true" ]]; then
              echo "[ERROR] Mid-flight layout change detected." >&2
              echo "  -> Layout Style   : $style" >&2
              echo "  -> Conflict found in $changed_prop" >&2
              echo "  -> Cached : $c_cached" >&2
              echo "  -> Layout : $c_layout" >&2
              echo "  -> Fix: Reinitialize environment using './rotkeeper.sh init' to rebuild paths." >&2
              exit 1
          fi
      fi
  fi

  if [[ "$mode" == "strict" ]]; then
      # don't strictly require outputs/archives before we run, only core things if they exist
      for p_name in CONTENT_DIR BONES_DIR TEMPLATE_DIR ASSETS_DIR; do
          local p_val="${!p_name:-}"
          if [[ -n "$p_val" && ! -d "$p_val" ]]; then
              # Allow first-run to succeed by skipping strict directory checks if we're clearly not initialized at all yet.
              if [[ ! -d "${BONES_DIR:-}" || ! -d "${CONFIG_DIR:-}" ]]; then
                  continue
              fi
              echo "[ERROR] Runtime readiness failure: Directory for $p_name not found." >&2
              echo "  -> Missing: $p_val" >&2
              echo "  -> Fix: Initialize directories using './rotkeeper.sh init'." >&2
              exit 1
          fi
      done
  fi
}




# ---
# trap_err: ERR trap handler that reports the failing command.
# Inputs: $1 (optional line override); reads BASH_LINENO, BASH_SOURCE, FUNCNAME, BASH_COMMAND
# Outputs: Logs ERROR with status, file, line, function; exits with original status
# Env: Reads BONES_DIR, DEBUG, DRY_RUN, LOG_DIR, LOG_FILE, QUIET ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Error trap: report error line and exit
trap_err() {
  local status=$?
  local line=${BASH_LINENO[0]:-${1:-unknown}}
  local file=${BASH_SOURCE[1]:-${BASH_SOURCE[0]:-unknown}}
  local func=${FUNCNAME[1]:-${FUNCNAME[0]:-MAIN}}
  local cmd=${BASH_COMMAND:-unknown}
  log "ERROR" "Command '$cmd' failed with status $status in function '$func' at $file:$line"
  exit "$status"
}

# Cleanup hook: override in scripts to perform teardown
cleanup_ran=false
# ---
# cleanup: Idempotent EXIT handler (no-op by default).
# Inputs: none; reads cleanup_ran guard
# Outputs: Sets cleanup_ran=true; scripts override for temp-file removal
# Env: Reads BONES_DIR, DEBUG, DRY_RUN, LOG_DIR, LOG_FILE, QUIET ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
cleanup() {
  if [[ "${cleanup_ran:-false}" == true ]]; then return 0; fi
  cleanup_ran=true
  :
}

# ---
# set_traps: Binds the err and exit hooks to ensure graceful demise upon failure
# ---
# ---
# rk_exit_teardown: EXIT trap body that runs cleanup without masking the real exit code.
# Inputs: none; reads pending $? set by the EXIT trap
# Outputs: Exits with the pre-trap status after teardown
# Env: Removes any in-flight Oliver preflight scratch dir, then runs cleanup() override when present; disables errexit/ERR relay for teardown only
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
rk_exit_teardown() {
  __rk_exit_status=$?
  # Disarm the ERR relay and errexit so a failing command inside cleanup
  # cannot abort the trap and replace the original status with its own.
  trap - ERR EXIT
  set +e
  # Called here rather than from cleanup(), which scripts may override.
  rk_oliver_preflight_cleanup
  cleanup
  exit "$__rk_exit_status"
}

# Binds the err and exit hooks plus signal relays to ensure graceful demise
# upon failure. The EXIT wrapper snapshots the pending exit status before
# cleanup runs; disabling ERR and errexit first guarantees that a failing
# command inside cleanup cannot abort the trap and mask the real exit code.
set_traps() {
  trap 'trap_err $LINENO' ERR
  trap rk_exit_teardown EXIT
  # Signals relay into the EXIT wrapper so cleanup fires on interruption with
  # conventional statuses (130=SIGINT, 143=SIGTERM).
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# Load rc-env.sh from script root


# ---
# init_log: Initialize the per-run log file for the current ritual.
# Inputs: $1 (log name, defaults to basename of $0)
# Outputs: Sets LOG_FILE and creates its parent directory
# Env: Reads BONES_DIR, DEBUG, DRY_RUN, LOG_DIR, LOG_FILE, QUIET ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Initialize log file with script name
init_log() {
  local name="${1:-$(basename "$0" .sh)}"
  # SIDE EFFECT (write): creates bones/logs and a new per-run log file (one per invocation)
  LOG_FILE="$LOG_DIR/${name}-$(date +%Y-%m-%d_%H%M%S)-$$.log"
  mkdir -p "$(dirname "$LOG_FILE")"
}

# Canonical version source: one plain semver line in bones/config/version.
# ROTKEEPER_VERSION overrides it. Every dispatcher script reads the version
# through this loader, so version stamps are never duplicated across the
# codebase, release names, or tests.
rk_load_version() {
  if [[ -n "${ROTKEEPER_VERSION:-}" ]]; then
    VERSION="$ROTKEEPER_VERSION"
    return 0
  fi
  local version_file="${VERSION_FILE:-$(dirname "${BASH_SOURCE[0]:-$0}")/../config/version}"
  VERSION="unknown"
  if [[ -f "$version_file" ]]; then
    VERSION="$(tr -d '[:space:]' < "$version_file")"
    VERSION="${VERSION#v}"
    [[ -n "$VERSION" ]] || VERSION="unknown"
  fi
}

VERSION=""
rk_load_version

# ---
# rk_init_script: Canonical dispatcher bootstrap for all rituals.
# Inputs: $1 (script name), $@ (passthrough flags for parse_flags)
# Outputs: Sets SCRIPTNAME/DRY_RUN/VERBOSE/QUIET/DEBUG/HELP, installs traps, loads env, inits log, wires fd 3
# Env: Reads BONES_DIR, DEBUG, DRY_RUN, LOG_DIR, LOG_FILE, QUIET ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Standardize script initialization: sets name, logs, traps, and parses common flags

rk_init_script() {
  SCRIPTNAME="${1:-$(basename "$0" .sh)}"
  shift

  : "${DRY_RUN:=${RK_DRY:-false}}"
  : "${VERBOSE:=${RK_VERBOSE:-false}}"
  : "${QUIET:=${RK_QUIET:-true}}"
  : "${DEBUG:=${RK_DEBUG:-false}}"
  : "${HELP:=false}"

  parse_flags "$@"
  if [[ "$DRY_RUN" == true ]]; then
    QUIET=false
  fi
  if [[ "$HELP" == true ]]; then
    show_help
    exit 0
  fi

  rk_select_tools || exit 2
  set_traps

  # Ensure the environment is canonically loaded before continuing so logs can write to LOG_DIR
  if [[ "${ROT_SKIP_ENV:-false}" != true ]]; then
    if [[ "$SCRIPTNAME" == "rc-init" ]]; then
      rk_load_env bootstrap
    else
      rk_load_env strict
    fi
  fi

  init_log "$SCRIPTNAME"

  # Save original stdout to fd 3 for MARKER bypass
  exec 3>&1
  RK_FD3_WIRED=true

  # Redirect output to log file as well
  # SIDE EFFECT (write): rebinds stdout/stderr so everything also lands in $LOG_FILE
  if [[ "$QUIET" == true ]]; then
    exec > "$LOG_FILE" 2>&1
  else
    # Keep stdout attached to the caller. Process-substitution tees are not
    # portable across restricted macOS/BSD shells and can fail before a ritual
    # starts; log() still records structured messages to LOG_FILE.
    exec >> "$LOG_FILE" 2>&1
  fi

  # If debug is enabled, dump env and turn on tracing
  if [[ "$DEBUG" == true ]]; then
    env
    set -x
  fi
}

# ---
# get_base_no_ext: Strip the final extension while preserving directory and dotfile semantics.
# Inputs: $1 (path like "a/b.md" or ".hidden.md")
# Outputs: Prints path without its last extension
# Env: Reads BONES_DIR, DRY_RUN, META_DIR, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
get_base_no_ext() {
    local file="$1"
    local dir_part="."
    if [[ "$file" == */* ]]; then
        dir_part="${file%/*}"
    fi
    local file_part="${file##*/}"
    local base_name
    if [[ "$file_part" =~ ^\.[^.]+\. ]]; then
        base_name="${file_part%.*}"
    elif [[ "$file_part" =~ ^\.[^.]+$ ]]; then
        base_name="$file_part"
    else
        base_name="${file_part%.*}"
    fi
    if [ "$dir_part" = "." ]; then
        echo "$base_name"
    else
        echo "${dir_part}/${base_name}"
    fi
}

# Canonicalize a path even when its leaf or intermediate directories do not
# exist yet. This keeps safety checks portable on macOS, where realpath -m and
# readlink -m are not consistently available.
rk_canonical_path() {
    local path="$1"
    local current suffix name current_abs
    current="$path"
    suffix=""

    while [[ ! -d "$current" ]]; do
        name=$(basename -- "$current")
        suffix="/$name$suffix"
        current=$(dirname -- "$current")
        [[ "$current" == "/" || "$current" == "." ]] && return 1
    done

    current_abs=$(cd "$current" 2>/dev/null && pwd -P) || return 1
    printf '%s%s\n' "$current_abs" "$suffix"
}

# ---
# get_sidecar_path: Derive the soul sidecar path for a content target.
# Inputs: $1 (content-relative target like "posts/foo.md" or a directory)
# Outputs: Prints canonical META_DIR path to the .soul.md; falls back to null.soul.md on traversal
# Env: Reads BONES_DIR, DRY_RUN, META_DIR, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
get_sidecar_path() {
    local target="$1"
    local base_no_ext
    base_no_ext=$(get_base_no_ext "$target")

    local derived_path
    if [[ -d "$ROOT_DIR/$target" ]]; then
        derived_path="${META_DIR}/${target}.soul.md"
    else
        derived_path="${META_DIR}/${base_no_ext}.soul.md"
    fi

    # Flatten out-of-bounds traversal mappings cleanly
    local canonical_soul
    canonical_soul=$(rk_canonical_path "$derived_path" 2>/dev/null || true)

    if [[ -z "$canonical_soul" || ( "$canonical_soul" != "$META_DIR" && "$canonical_soul" != "$META_DIR/"* ) ]]; then
        log "ERROR" "Path traversal attempted via sidecar metadata mapping: $target"
        echo "${META_DIR}/null.soul.md"
    else
        echo "$canonical_soul"
    fi
}

# ---
# read_meta_sidecar_body: Print the body of a sidecar soul file without frontmatter.
# Inputs: $1 (content-relative target file)
# Outputs: Prints stripped sidecar body if it exists; otherwise prints nothing
# Env: No env vars (pure args/stdin)
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
read_meta_sidecar_body() {
    local target_file="$1"
    local sidecar
    sidecar=$(get_sidecar_path "$target_file")
    if [[ -f "$sidecar" ]]; then
        rk_strip_frontmatter "$sidecar"
    fi
}

# Canonicalize a path, falling back to the raw input when it cannot be
# resolved (missing realpath/readlink and unresolvable parents). This is the
# lenient variant used for boundary checks on not-yet-existing targets.
rk_canonical_or_raw() {
    local path="$1"
    local canonical
    if canonical=$(realpath -m "$path" 2>/dev/null); then
        printf '%s\n' "$canonical"
        return 0
    fi
    if command -v readlink >/dev/null 2>&1 && canonical=$(readlink -f "$path" 2>/dev/null); then
        printf '%s\n' "$canonical"
        return 0
    fi
    rk_canonical_path "$path" 2>/dev/null || printf '%s\n' "$path"
}

# Fail-closed preflight guard for rm -rf targets. Canonicalizes both the
# candidate and the boundary (symlink-safe), then requires the candidate to
# resolve strictly inside the boundary: never empty, never "/", never the
# boundary itself. Prints the canonical candidate path on success; logs an
# error and returns 1 otherwise. Callers must not delete unless this returns 0.
rk_guard_delete() {
    local candidate="$1"
    local boundary="$2"
    local canonical boundary_canonical

    if [[ -z "$candidate" || -z "$boundary" ]]; then
        log "ERROR" "Deletion refused: empty candidate or boundary path"
        return 1
    fi

    canonical=$(rk_canonical_or_raw "$candidate")
    boundary_canonical=$(rk_canonical_or_raw "$boundary")

    if [[ -z "$canonical" || -z "$boundary_canonical" ]]; then
        log "ERROR" "Deletion refused: cannot canonicalize '$candidate' against boundary '$boundary'"
        return 1
    fi

    if [[ "$canonical" == "/" ]]; then
        log "ERROR" "Deletion refused: '$candidate' canonicalized to filesystem root"
        return 1
    fi

    if [[ "$canonical" != "$boundary_canonical" && "$canonical" == "$boundary_canonical/"* ]]; then
        printf '%s\n' "$canonical"
        return 0
    fi

    log "ERROR" "Deletion refused: '$candidate' resolved to '$canonical', outside boundary '$boundary_canonical'. Verify the path derivation for this delete target."
    return 1
}

# Print the file with a leading YAML frontmatter block removed. Only a "---"
# on line 1 opens a frontmatter block; files without one pass through intact,
# and horizontal rules later in the body are never mistaken for delimiters.
rk_strip_frontmatter() {
    awk '
        BEGIN { in_fm = 0; past_fm = 0 }
        NR == 1 && /^---[[:space:]]*$/ { in_fm = 1; next }
        in_fm == 1 && /^---[[:space:]]*$/ { in_fm = 0; past_fm = 1; next }
        in_fm == 1 { next }
        { print }
    ' "$1"
}

# Print the value of KEY from a leading YAML frontmatter block, with surrounding
# quotes and trailing whitespace stripped. Prints nothing when absent. Keys are
# matched at line start inside the block only.
rk_frontmatter_field() {
    local key="$1" file="$2"
    awk -v key="$key" '
        BEGIN { in_fm = 0 }
        NR == 1 && /^---[[:space:]]*$/ { in_fm = 1; next }
        in_fm == 1 && /^---[[:space:]]*$/ { exit }
        in_fm == 1 && $0 ~ "^"key":[[:space:]]*" {
            sub("^"key":[[:space:]]*", "")
            gsub(/^["\x27]|["\x27]$/, "")
            gsub(/[[:space:]]+$/, "")
            print
            exit
        }
    ' "$file"
}

# ---
# resolve_script_dir: Return the absolute directory of this script.
# Inputs: none (uses BASH_SOURCE[0])
# Outputs: Prints canonical script dir
# Env: Reads BONES_DIR, DRY_RUN, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Return script directory
resolve_script_dir() {
  cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
}

# ---
# has_frontmatter: Test whether a file starts with a YAML frontmatter delimiter.
# Inputs: $1 (file path)
# Outputs: Returns 0 if "---" is found, 1 otherwise
# Env: Reads BONES_DIR, DRY_RUN, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Check if file has YAML frontmatter
has_frontmatter() {
  local file="$1"
  grep -q '^---' "$file"
}

# ---
# get_yaml_key: Extract a primitive frontmatter value for a key.
# Inputs: $1 (key), $2 (file)
# Outputs: Prints the raw second field; exits if not found
# Env: Reads BONES_DIR, DRY_RUN, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Extract value from YAML frontmatter key (primitive)
get_yaml_key() {
  local key="$1"
  local file="$2"
  awk -v k="$key" '$0 ~ "^"k":" {print $2; exit}' "$file"
}

# ---
# list_md_files: List *.md files under a directory.
# Inputs: $1 (directory)
# Outputs: Prints matching paths via find
# Env: Reads BONES_DIR, DRY_RUN, QUIET, ROOT_DIR, VERBOSE (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# List markdown files in a directory
list_md_files() {
  find "$1" -type f -name '*.md'
}

# Print the best available find binary. GNU find is preferred when present:
# on macOS, BSD find can segfault when forked after yq (CoreFoundation
# fork-without-exec), so scripts that mix the two must use gfind.
rk_find_command() {
  if command -v gfind >/dev/null 2>&1; then
    command -v gfind
  elif [[ -x /opt/homebrew/opt/findutils/libexec/gnubin/find ]]; then
    printf '%s' /opt/homebrew/opt/findutils/libexec/gnubin/find
  else
    command -v find
  fi
}

# NUL-delimited discovery of content sources under DIR, safe for arbitrary
# filenames. Pass extensions as bare words: rk_find_content "$dir" md textile cook
rk_find_content() {
  local dir="$1"; shift
  local name_args=() ext
  for ext in "$@"; do
    name_args+=(-name "*.$ext" -o)
  done
  unset "name_args[${#name_args[@]}-1]"
  local find_bin
  find_bin="$(rk_find_command)"
  "$find_bin" "$dir" -type f \( "${name_args[@]}" \) -print0 2>/dev/null || true
}

# ---
# require_env_vars: Assert that listed environment variables are set.
# Inputs: $@ (variable names)
# Outputs: Exits 1 via log ERROR if any is empty
# Env: No env vars (pure args/stdin)
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Require env vars to be set
require_env_vars() {
  for var in "$@"; do
    if [[ -z "${!var:-}" ]]; then
      log "ERROR" "Required env var not set: $var"
      exit 1
    fi
  done
}


# Run main only if script is executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main() {
        # placeholder main logic for rc-utils.sh
        :
    }
    main "$@"
fi
