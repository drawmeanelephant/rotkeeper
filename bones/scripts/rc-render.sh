#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# ============================================================
#  ██████╗ ███████╗███╗   ██╗██████╗ ███████╗██████╗
#  ██╔══██╗██╔════╝████╗  ██║██╔══██╗██╔════╝██╔══██╗
#  ██████╔╝█████╗  ██╔██╗ ██║██║  ██║█████╗  ██████╔╝
#  ██╔══██╗██╔══╝  ██║╚██╗██║██║  ██║██╔══╝  ██╔══██╗
#  ██║  ██║███████╗██║ ╚████║██████╔╝███████╗██║  ██║
#  ╚═╝  ╚═╝╚══════╝╚═╝  ╚═══╝╚═════╝ ╚══════╝╚═╝  ╚═╝
# ============================================================
# Env assumptions: reads BONES_DIR, CONFIG_DIR, CONTENT_DIR, DOCS_DIR, DRY_RUN, INPUT_FORMAT, LOG_DIR, LOG_FILE, META_DIR, OLIVER_BIN, OUTPUT_DIR, QUIET, RK_OLIVER_BIN, RK_RENDERER, ROOT_DIR, SCRIPT_DIR, TEMPLATE_DIR, TMP_DIR, VERBOSE, VERSION (canonical via rc-env.sh / rk_load_env); overrides RK_OLIVER_BIN, RK_RENDERER, ROTKEEPER_VERSION when set.
# CWD assumptions: No CWD assumption — all paths are root-relative via ROOT_DIR/BONES_DIR/CONTENT_DIR/etc. derived from rc-env.sh; helpers rk_canonical_path/rk_canonical_or_raw resolve symlinks/portably.
# Input/Output contracts: discovers `.md`, `.textile`, and `.cook` sources under `CONTENT_DIR` with NUL-delimited paths, plans a TSV batch with Oliver, and executes the adapter to write mirrored HTML under `OUTPUT_DIR`.
#   Oliver discovery uses `RK_OLIVER_BIN` then `PATH` and the shared live preflight. Theme registry/default-template resolution chooses the site template; per-page metadata can override it. Missing templates and source-basename collisions abort the render.
#   With `render_system_docs: false`, discovery excludes `docs`, `messages`, and `help` directories. A discovery `find` failure aborts the render, and source filenames containing a newline or tab are rejected by name (the plan/adapter handoff is a line-based TSV). Stale pages are collected from an output tree marked `.rotkeeper-generated` but deleted only after the batch render succeeds; real runs delegate asset synchronization.
#   Each output is recorded through `oliver manifest --add` in `bones/manifest.txt`. Failures abort rather than desynchronize the ledger. Scratch files and warning accumulators live under `TMP_DIR`; logs summarize duration and warnings. Dry-run does not execute the adapter or publish output.
#  Project : Rotkeeper
#  Repo    : https://github.com/drawmeanelephant/rotkeeper
#  Script  : rc-render.sh
#  Purpose : Render Markdown, Textile, and Cooklang sources into themed HTML using Oliver.
#  Version : 0.7.0
#  Updated : 2026-08-21
# ------------------------------------------------------------
#  Part of the Rotkeeper ritual system — bones, scripts, tombs.
# ============================================================
# @HELP
# rc-render.sh — Render Markdown tombs into HTML (v{VERSION})
#
# Usage:
#   rotkeeper.sh render [options]
#
# Description:
#   Converts home/content sources (markdown, textile, cooklang) into
#   wrapped HTML tombs under output/ via the Oliver renderer.
#
# Options:
#   --renderer NAME  Select renderer: oliver (the only supported renderer; pandoc was removed)
#   --dry-run        Preview actions without invoking renderer
#   --verbose        Show detailed logs
#   --help, -h       Show this help message and exit
#   --version, -v    Show script version and quit
#
# Examples:
#   bash rotkeeper.sh render                                            # Render all content
#   bash rotkeeper.sh render --dry-run                                  # Preview without rendering
#   RK_OLIVER_BIN=/path/to/oliver bash rotkeeper.sh render --renderer oliver
#
# Exit codes:
#   0    Success
#   1    Render or validation failure
# @END-HELP


SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/rc-utils.sh" || { echo "FATAL: cannot source rc-utils.sh" >&2; exit 1; }

RENDERER="${RK_RENDERER:-oliver}"

# ---
# parse_render_args: Normalize --renderer flags regardless of position.
# Inputs: $@ (command-line args)
# Outputs: Sets global RENDERER; exits 1 on missing argument
# Env: Reads BONES_DIR, CONFIG_DIR, CONTENT_DIR, DOCS_DIR, LOG_DIR, META_DIR ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
# Parse position-independent --renderer arguments
parse_render_args() {
  local args=("$@")
  local i=0
  while [[ $i -lt ${#args[@]} ]]; do
    local arg="${args[$i]}"
    case "$arg" in
      --renderer)
        if [[ $((i + 1)) -ge ${#args[@]} ]]; then
          log "ERROR" "--renderer requires an argument (oliver)"
          echo "ERROR: --renderer requires an argument." >&2
          exit 1
        fi
        RENDERER="${args[$((i + 1))]}"
        i=$((i + 2))
        ;;
      --renderer=*)
        RENDERER="${arg#*=}"
        i=$((i + 1))
        ;;
      *)
        i=$((i + 1))
        ;;
    esac
  done
}

parse_render_args "$@"
rk_init_script "rc-render" "$@"
require_env_vars ROOT_DIR BONES_DIR SCRIPT_DIR CONFIG_DIR LOG_DIR TMP_DIR CONTENT_DIR DOCS_DIR OUTPUT_DIR


# ---
# main: The primary render ritual. Sweeps through home/content, applies templates,
# and outputs the final resting HTML forms into output/.
# ---
main() {
    # Renderer-aware dependency validation
    case "${RENDERER,,}" in
      pandoc)
        log "ERROR" "The Pandoc renderer has been removed. Rotkeeper renders exclusively with Oliver."
        echo "ERROR: The Pandoc renderer has been removed. Use --renderer oliver (the default)." >&2
        exit 1
        ;;
      oliver)
        if ! rk_oliver_preflight; then
          # rk_oliver_preflight already printed Tried: ... + Fix: ... to fd 3 (visible even in QUIET)
          # Surface a concise, copy-pasteable hint also via MARKER for the render context
          tried_rk="${RK_OLIVER_BIN:-unset}"
          tried_path="$(command -v oliver 2>/dev/null || echo none)"
          log "MARKER" "✗ Render aborted: Oliver preflight failed — Tried: RK_OLIVER_BIN=$tried_rk, PATH oliver=$tried_path"
          log "ERROR" "Render aborted: Oliver preflight failed — Tried: RK_OLIVER_BIN=$tried_rk, PATH oliver=$tried_path — try: export RK_OLIVER_BIN=/usr/local/bin/oliver or ensure 'oliver' is on PATH"
          echo "ERROR: Render aborted: Oliver preflight failed. Tried: RK_OLIVER_BIN=$tried_rk, PATH oliver=$tried_path — try: export RK_OLIVER_BIN=/usr/local/bin/oliver" >&2
          echo "Run 'bash rotkeeper.sh preflight' for full diagnosis (see home/content/docs/oliver-contract.md)." >&2
          exit 1
        fi
        require_bins bash "$RK_JQ"
        require_sha256
        require_yq_version
        require_site_awk
        ;;
      *)
        log "ERROR" "Invalid renderer selected: '$RENDERER'. Supported options: oliver"
        echo "ERROR: Invalid renderer '$RENDERER'. Supported renderers: oliver" >&2
        exit 1
        ;;
    esac

    log "INFO" "Running rc-render.sh (Renderer: $RENDERER)."

    if [[ ! -d "$OUTPUT_DIR" ]] || { [[ ! -f "$BONES_DIR/asset-manifest.yaml" ]] && [[ ! -f "$META_DIR/asset-manifest.yaml" ]]; }; then
      log "WARN" "Workspace may not be initialized: $OUTPUT_DIR or the asset manifest is missing — fix: run 'bash rotkeeper.sh init' first, then re-render."
    fi

    pages_rendered=0
    start_ts=$(date +%s)
    PROJ_ROOT="$ROOT_DIR"

    CONFIG_FILE="$CONFIG_DIR/rotkeeper.yaml"
    MANIFEST="$BONES_DIR/manifest.txt"
    TEMPLATE_DIR="$TEMPLATE_DIR"

    log "INFO" "CONFIG_FILE=$CONFIG_FILE"
    log "INFO" "MANIFEST=$MANIFEST"
    log "INFO" "TEMPLATE_DIR=$TEMPLATE_DIR"

    # ---
    # log_manifest: Append a rendered output path to the Oliver manifest.
    # Inputs: $1 (absolute output path)
    # Outputs: Adds rel_entry via `oliver manifest --add`; respects DRY_RUN; exits 1 on failure
    # ---
    log_manifest() {
      local raw_entry="$1"
      local rel_entry="${raw_entry#"$ROOT_DIR"/}"
      if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would add '$rel_entry' to manifest"
        return 0
      fi
      if [[ -n "$MANIFEST" ]]; then
        # SIDE EFFECT: creates bones/manifest.txt if missing (mkdir + touch)
        mkdir -p "$(dirname "$MANIFEST")"
        touch "$MANIFEST"
        # SIDE EFFECT (write): appends the output entry to `bones/manifest.txt` via `oliver manifest --add`
        if ! "$OLIVER_BIN" manifest --manifest "$MANIFEST" --add "$rel_entry" >/dev/null 2>&1; then
          log "ERROR" "Oliver manifest --add failed for '$rel_entry'"
          echo "ERROR: Oliver manifest --add failed for '$rel_entry'" >&2
          exit 1
        fi
      fi
    }

    if [[ ! -f "$CONFIG_FILE" ]]; then
      log "ERROR" "Missing config: $CONFIG_FILE"
      exit 1
    fi

    # Theme registry (#252): theme_registry.default in config wins over the
    # legacy default_template key; rk_resolve_default_template validates
    # registered entries and falls back to the first available template.
    DEFAULT_TEMPLATE=$(rk_resolve_default_template)
    if [[ -z "${DEFAULT_TEMPLATE:-}" ]]; then
      log "ERROR" "No templates found in $TEMPLATE_DIR; cannot proceed"
      exit 1
    fi
    log "INFO" "DEFAULT_TEMPLATE=$DEFAULT_TEMPLATE"
    log "INFO" "INPUT_FORMAT=$INPUT_FORMAT"

    if [[ ! -d "$TEMPLATE_DIR" ]]; then
      log "ERROR" "Templates directory not found: $TEMPLATE_DIR"
      exit 1
    fi

    log "MARKER" "📄 Reanimating..."

    local render_sys_docs
    # yq's // operator treats false as absent, so do not default through it.
    render_sys_docs=$(yq eval '.render_system_docs' "$CONFIG_FILE" 2>/dev/null || echo "true")
    [[ "$render_sys_docs" == false ]] || render_sys_docs=true

    log "INFO" "Evaluating layout scope (render_system_docs: $render_sys_docs)"

    local md_corpses=()

    # Use gfind to avoid macOS CoreFoundation fork-without-exec after yq (BSD find + yq = segfault)
    local _tmp_find
    local _tmp_find_err
    local _find_cmd
    local _find_status=0
    _find_cmd="$(rk_find_command)"
    # SIDE EFFECT: mktemp creates scratch files in the system temp dir (cleaned up below)
    _tmp_find=$(mktemp)
    _tmp_find_err=$(mktemp)
    if [[ "$render_sys_docs" == "false" ]]; then
        log "INFO" "Surgically pruning internal system docs and platform messages from user space."
        # Find prune: skip internal docs/messages/help subtrees (prune) and emit only source files NUL-terminated.
        # SIDE EFFECT: writes the NUL-separated source list into $_tmp_find (scratch file)
        "$_find_cmd" "$CONTENT_DIR" \( -type d -a \( -name "docs" -o -name "messages" -o -name "help" \) -prune \) -o \( -type f \( -name "*.md" -o -name "*.textile" -o -name "*.cook" \) -print0 \) > "$_tmp_find" 2> "$_tmp_find_err" || _find_status=$?
    else
        # SIDE EFFECT: writes the NUL-separated source list into $_tmp_find (scratch file)
        "$_find_cmd" "$CONTENT_DIR" -type f \( -name "*.md" -o -name "*.textile" -o -name "*.cook" \) -print0 > "$_tmp_find" 2> "$_tmp_find_err" || _find_status=$?
    fi
    if [[ "$_find_status" -ne 0 ]]; then
        # A partial discovery must not proceed: an incomplete source list
        # would mark published pages stale and let the prune delete them.
        log "ERROR" "Content discovery failed (find exited $_find_status): $(head -n1 "$_tmp_find_err" 2>/dev/null || echo "no stderr")"
        echo "ERROR: Content discovery failed (find exited $_find_status):" >&2
        cat "$_tmp_find_err" >&2
        # SIDE EFFECT: deletes the scratch source list and stderr capture
        rm -f "$_tmp_find" "$_tmp_find_err"
        exit 1
    fi
    # SIDE EFFECT: deletes the scratch find stderr capture
    rm -f "$_tmp_find_err"
    local bad_names=()
    while IFS= read -r -d '' corpse; do
        # The plan/adapter handoff is a line-based TSV emitted by `oliver
        # plan`; a source path containing a newline or tab would split a row
        # and corrupt the batch. Reject such filenames at discovery, by name.
        if [[ "$corpse" == *$'\n'* || "$corpse" == *$'\t'* ]]; then
            bad_names+=("$corpse")
            continue
        fi
        md_corpses+=("$corpse")
    done < "$_tmp_find"
    # SIDE EFFECT: deletes the scratch source list $_tmp_find
    rm -f "$_tmp_find"
    if [[ ${#bad_names[@]} -gt 0 ]]; then
        for bad_name in "${bad_names[@]}"; do
            log "ERROR" "Source filename may not contain a newline or tab: $(printf '%q' "$bad_name")"
            printf 'ERROR: source filename contains a newline or tab: %q\n' "$bad_name" >&2
        done
        echo "ERROR: Render aborted — rename the source file(s) above; the batch plan cannot carry a newline or tab in a filename." >&2
        exit 1
    fi

    log "INFO" "Discovered ${#md_corpses[@]} source files for compilation."

    # ---
    # get_canonical_path: Lenient canonicalizer for boundary checks (nested, render-local).
    # Inputs: $1 (path)
    # Outputs: Prints canonical or raw path
    # ---
    get_canonical_path() {
      rk_canonical_or_raw "$1"
    }

    # ---
    # strip_source_ext: Remove known source extensions (.md/.textile/.cook).
    # Inputs: $1 (filename)
    # Outputs: Prints basename without extension; passes through unknown extensions
    # ---
    strip_source_ext() {
      # Source extensions are .md, .textile, and .cook; anything else passes
      # through untouched so a misnamed source fails loudly rather than silently.
      case "$1" in
        *.md) printf '%s' "${1%.md}" ;;
        *.textile) printf '%s' "${1%.textile}" ;;
        *.cook) printf '%s' "${1%.cook}" ;;
        *) printf '%s' "$1" ;;
      esac
    }

    CANONICAL_CONTENT_DIR=$(get_canonical_path "$CONTENT_DIR")
    CANONICAL_META_DIR=$(get_canonical_path "$META_DIR")
    CANONICAL_TEMPLATE_DIR=$(get_canonical_path "$TEMPLATE_DIR")

    declare -A EXPECTED_OUTPUTS=()
    declare -A OUTPUT_SOURCES=()
    for mdfile in ${md_corpses[@]+"${md_corpses[@]}"}; do
      [ -f "$mdfile" ] || continue
      canonical_mdpath=$(get_canonical_path "$mdfile")
      [[ "$canonical_mdpath" == "$CANONICAL_CONTENT_DIR"* ]] || continue
      relpath="${canonical_mdpath#"$CANONICAL_CONTENT_DIR"/}"
      base=$(strip_source_ext "$(basename "$relpath")")
      reldir=$(dirname "$relpath")
      if [[ "$reldir" == "." ]]; then
        outkey="$OUTPUT_DIR/$base.html"
      else
        outkey="$OUTPUT_DIR/$reldir/$base.html"
      fi
      if [[ -n "${OUTPUT_SOURCES[$outkey]:-}" && "${OUTPUT_SOURCES[$outkey]}" != "$relpath" ]]; then
        log "ERROR" "Source basename collision in '$reldir': '${OUTPUT_SOURCES[$outkey]}' and '$relpath' both map to page '$base.html'. Only one source file may exist per page basename (foo.md vs foo.textile vs foo.cook)."
        echo "ERROR: Source basename collision: '${OUTPUT_SOURCES[$outkey]}' and '$relpath' both map to page '$base.html'. Rename or remove one." >&2
        exit 1
      fi
      EXPECTED_OUTPUTS[$outkey]=1
      OUTPUT_SOURCES[$outkey]="$relpath"
    done

    # Collect stale rendered pages now (EXPECTED_OUTPUTS is complete) but do
    # not delete them yet: the prune is applied only after the batch render is
    # known to have succeeded — a failed render must not mutate output/.
    local -a STALE_PAGES=()
    if output_is_generated; then
        local _tmp_stale
        local _find_stale
        _find_stale="$(rk_find_command)"
        # SIDE EFFECT: mktemp creates a scratch file in the system temp dir (cleaned up below)
        _tmp_stale=$(mktemp)
        # SIDE EFFECT: writes the NUL-separated stale-page candidate list into $_tmp_stale (scratch file)
        "$_find_stale" "$OUTPUT_DIR" -type f -name "*.html" -print0 > "$_tmp_stale" 2>/dev/null || true
        while IFS= read -r -d '' stale_html; do
          if [[ -z "${EXPECTED_OUTPUTS[$stale_html]:-}" ]]; then
            STALE_PAGES+=("$stale_html")
          fi
        done < "$_tmp_stale"
        # SIDE EFFECT: deletes the scratch stale list $_tmp_stale
        rm -f "$_tmp_stale"
    else
        log "WARN" "Output tree is not marked generated; refusing to prune stale pages. A real render pass first writes the ownership marker."
    fi

    # Keep the output asset tree in sync with the source assets so every
    # rendered page's relative $assets_root$ link actually resolves.
    # Deferred to the real pass so --dry-run stays non-mutating.
    if [[ "$DRY_RUN" == true ]]; then
      log "DRY-RUN" "Would synchronize assets into the output tree."
    elif [[ -f "$SCRIPT_DIR/rc-assets.sh" ]]; then
      log "INFO" "Synchronizing assets into the output tree before rendering..."
      bash "$SCRIPT_DIR/rc-assets.sh"
    else
      log "WARN" "rc-assets.sh not found; skipping asset sync."
    fi

    if [[ "${RENDERER,,}" == "oliver" ]]; then
      # --- OLIVER RENDERER PASS — Phase 6 S5: Oliver plan (no fallback, pin 9ad86a3) ---
      # SIDE EFFECT: creates bones/tmp if missing
      mkdir -p "$TMP_DIR"
      local batch_tsv="$TMP_DIR/oliver-batch-$$.tsv"
      # SIDE EFFECT: deletes any pre-existing bones/tmp/oliver-batch-<pid>.tsv
      rm -f "$batch_tsv"

      # SIDE EFFECT: writes bones/tmp/oliver-batch-<pid>.tsv (render plan) and
      # bones/tmp/oliver-plan-<pid>.log (stderr capture)
      if ! "$OLIVER_BIN" plan \
        --content-dir "$CANONICAL_CONTENT_DIR" \
        --output-dir "$OUTPUT_DIR" \
        --template-dir "$CANONICAL_TEMPLATE_DIR" \
        --meta-dir "$CANONICAL_META_DIR" \
        --default-template "$DEFAULT_TEMPLATE" \
        --oliver-bin "$OLIVER_BIN" \
        --root-dir "$ROOT_DIR" \
        --dry-run "$DRY_RUN" \
        --verbose "$VERBOSE" > "$batch_tsv" 2> "$TMP_DIR/oliver-plan-$$.log"; then
        log "ERROR" "Oliver plan failed"
        cat "$TMP_DIR/oliver-plan-$$.log" >&2
        # SIDE EFFECT: deletes the plan stderr scratch log
        rm -f "$TMP_DIR/oliver-plan-$$.log"
        exit 1
      fi
      if [[ ! -s "$batch_tsv" ]]; then
        log "ERROR" "Oliver plan returned empty TSV"
        # SIDE EFFECT: deletes the plan stderr scratch log
        rm -f "$TMP_DIR/oliver-plan-$$.log"
        exit 1
      fi
      if [[ "$render_sys_docs" == false ]]; then
        # Oliver plans the whole content tree. Apply the same scope used by
        # discovery/pruning before the adapter builds its navigation inventory.
        local scoped_tsv="${batch_tsv}.scoped" plan_line planned_output
        # SIDE EFFECT (write): filters the plan into a sibling scratch file,
        # then replaces the batch TSV without changing the original row bytes.
        while IFS= read -r plan_line || [[ -n "$plan_line" ]]; do
          planned_output="${plan_line#*$'\t'}"
          planned_output="${planned_output%%$'\t'*}"
          [[ -n "$planned_output" ]] || continue
          if [[ -n "${EXPECTED_OUTPUTS[$planned_output]:-}" ]]; then
            printf '%s\n' "$plan_line"
          fi
        done < "$batch_tsv" > "$scoped_tsv"
        mv "$scoped_tsv" "$batch_tsv"
      fi
      log "INFO" "Oliver plan succeeded (${#md_corpses[@]} sources)"
      # SIDE EFFECT: deletes the plan stderr scratch log on success
      rm -f "$TMP_DIR/oliver-plan-$$.log"

      log "INFO" "Executing Oliver batch adapter pass..."
      if [[ ! -s "$batch_tsv" ]]; then
        log "INFO" "No pages selected after excluding system documentation."
      elif [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would invoke bash $SCRIPT_DIR/rc-oliver-adapter.sh $batch_tsv"
      else
        # SIDE EFFECT (delegated): rc-oliver-adapter.sh renders HTML into output/ and
        # writes per-run logs under bones/logs plus warning files under bones/tmp
        export RK_ADAPTER_FAILURE_FILE="$LOG_DIR/rk-adapter-failure-$$.txt"
        set +e
        RK_RENDER_ID="$$" bash "$SCRIPT_DIR/rc-oliver-adapter.sh" "$batch_tsv"
        adapter_status=$?
        set -e
        if [[ $adapter_status -ne 0 ]]; then
          log "MARKER" "✗ Render failed — Oliver adapter exited $adapter_status"
          # Surface first error line for copy-paste (prefer ✗ MARKER from either log)
          # Adapter's MARKER via >&3 lands in render's LOG_FILE, not adapter's; check both.
          latest_adapter_log=""
          {
            _latest_mtime=""
            for _log in "$LOG_DIR"/rc-oliver-adapter-*.log; do
              [[ -e "$_log" ]] || continue
              _m=$(rk_mtime "$_log" 2>/dev/null || echo 0)
              if [[ -z "$_latest_mtime" || "$_m" -gt "$_latest_mtime" ]]; then
                _latest_mtime="$_m"
                latest_adapter_log="$_log"
              fi
            done
          }
          first_err=""
          # Structured channel first (#290): the adapter wrote its failure summary +
          # raw oliver stderr to RK_ADAPTER_FAILURE_FILE. Log scraping remains the
          # fallback for adapter failures that occur before the write.
          if [[ -n "${RK_ADAPTER_FAILURE_FILE:-}" && -f "$RK_ADAPTER_FAILURE_FILE" ]]; then
            first_err=$(head -n1 "$RK_ADAPTER_FAILURE_FILE" 2>/dev/null || true)
          fi
          # Prefer render's own log (contains adapter's >&3 MARKER) then adapter's log
          # Use ASCII pattern "Oliver failed" to avoid UTF-8 ✗ matching issues in C locale
            # Prefer ASCII "Oliver failed" (grep -a handles binary log safely; -m1 stops at first match)
            if [[ -f "${LOG_FILE:-}" ]]; then
              first_err=$(grep -a -m1 "Oliver failed" "$LOG_FILE" 2>/dev/null | head -n1 || true)
          fi
          if [[ -z "$first_err" && -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
            first_err=$(grep -a -m1 "Oliver failed" "$latest_adapter_log" 2>/dev/null | head -n1 || true)
          fi
          if [[ -z "$first_err" && -f "${LOG_FILE:-}" ]]; then
            first_err=$(grep -a -m1 -E "Oliver rendering failed|RawHtmlNotXmlWellFormed" "$LOG_FILE" 2>/dev/null | head -n1 || true)
          fi
          if [[ -z "$first_err" && -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
            first_err=$(grep -a -m1 -E "Oliver rendering failed|RawHtmlNotXmlWellFormed" "$latest_adapter_log" 2>/dev/null | head -n1 || true)
          fi
          if [[ -z "$first_err" && -f "${LOG_FILE:-}" ]]; then
            first_err=$(grep -a -m1 "ERROR" "$LOG_FILE" 2>/dev/null | head -n1 || true)
          fi
          if [[ -z "$first_err" && -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
            first_err=$(grep -a -m1 "ERROR" "$latest_adapter_log" 2>/dev/null | head -n1 || true)
          fi
          if [[ -n "$first_err" ]]; then
            # Strip timestamp/level prefix: sed removes "[YYYY-MM-DD HH:MM:SS] [LEVEL] " and MARKER wrappers for display.
            clean_err=$(echo "$first_err" | sed -E 's/^\[[^]]+\] \[[^]]+\] //; s/^ERROR: //; s/^.*\[MARKER\] //')
            # Ensure we show the ✗ prefix if stripped
            if [[ "$clean_err" != "✗"* && "$clean_err" == *"Oliver failed"* ]]; then
              clean_err="✗ $clean_err"
            elif [[ "$clean_err" == *"Oliver rendering failed"* ]]; then
              clean_err="✗ $clean_err"
            fi
            log "MARKER" "  $clean_err"
            # Also try to surface the raw oliver stderr first line if available (prefer render log)
            oliver_hint=""
            if [[ -n "${RK_ADAPTER_FAILURE_FILE:-}" && -f "$RK_ADAPTER_FAILURE_FILE" ]]; then
              oliver_hint=$(grep -m1 "oliver:" "$RK_ADAPTER_FAILURE_FILE" 2>/dev/null | head -n1 || true)
            fi
            if [[ -z "$oliver_hint" && -f "${LOG_FILE:-}" ]]; then
              oliver_hint=$(grep -m1 "oliver:" "$LOG_FILE" 2>/dev/null | head -n1 || true)
            fi
            if [[ -z "$oliver_hint" && -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
              oliver_hint=$(grep -m1 "oliver:" "$latest_adapter_log" 2>/dev/null | head -n1 || true)
            fi
            if [[ -n "$oliver_hint" && "$oliver_hint" != "$first_err" ]]; then
              clean_hint=$(echo "$oliver_hint" | sed -E 's/^\[[^]]+\] \[[^]]+\] //')
              # Avoid duplicating the same oliver line already in clean_err
              if [[ "$clean_hint" != "$clean_err" && "$clean_hint" != *"$clean_err"* ]]; then
                log "MARKER" "  $clean_hint"
              fi
            fi
            # Also surface hint for XHTML if present
            hint_line=""
            if [[ -n "${RK_ADAPTER_FAILURE_FILE:-}" && -f "$RK_ADAPTER_FAILURE_FILE" ]]; then
              hint_line=$(grep -m1 "hint: raw HTML" "$RK_ADAPTER_FAILURE_FILE" 2>/dev/null | head -n1 || true)
            fi
            if [[ -z "$hint_line" && -f "${LOG_FILE:-}" ]]; then
              hint_line=$(grep -m1 "hint: raw HTML" "$LOG_FILE" 2>/dev/null | head -n1 || true)
            fi
            if [[ -z "$hint_line" && -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
              hint_line=$(grep -m1 "hint: raw HTML" "$latest_adapter_log" 2>/dev/null | head -n1 || true)
            fi
            if [[ -n "$hint_line" ]]; then
              clean_hint2=$(echo "$hint_line" | sed -E 's/^\[[^]]+\] \[[^]]+\] //')
              log "MARKER" "  $clean_hint2"
            fi
          fi
          # SIDE EFFECT (delete): the structured channel is consumed; drop it so a
          # stale file can never feed a later run.
          rm -f "${RK_ADAPTER_FAILURE_FILE:-}"
          if [[ -n "$latest_adapter_log" && -f "$latest_adapter_log" ]]; then
            log "ERROR" "Render failed: Oliver adapter error — see $latest_adapter_log"
            echo "ERROR: Render failed — Oliver adapter error — see $latest_adapter_log" >&2
          else
            log "ERROR" "Render failed: Oliver adapter error (no log found)"
            echo "ERROR: Render failed: Oliver adapter error" >&2
          fi
          exit 1
        fi
      fi

      for mdfile in ${md_corpses[@]+"${md_corpses[@]}"}; do
        [ -f "$mdfile" ] || continue
        canonical_mdpath=$(get_canonical_path "$mdfile")
        [[ -n "$canonical_mdpath" && "$canonical_mdpath" == "$CANONICAL_CONTENT_DIR"* ]] || continue
        relpath="${canonical_mdpath#"$CANONICAL_CONTENT_DIR"/}"
        base=$(strip_source_ext "$(basename "$relpath")")
        reldir=$(dirname "$relpath")
        if [[ "$reldir" == "." ]]; then
          outdir="$OUTPUT_DIR"
        else
          outdir="$OUTPUT_DIR/$reldir"
        fi
        outfile="$outdir/${base}.html"
        pages_rendered=$((pages_rendered + 1))
        log_manifest "$outfile"
        if [[ "$VERBOSE" == true ]]; then
          rel_out="${outfile#"$OUTPUT_DIR"/}"
          log "MARKER" "  reanimated $relpath → $rel_out"
        fi
      done

      # SIDE EFFECT: deletes bones/tmp/oliver-batch-<pid>.tsv after the batch pass
      rm -f "$batch_tsv"
    fi

    # Deferred stale-page prune: this point is reached only after the plan and
    # adapter pass succeeded — a failed render exits earlier and deletes nothing.
    if [[ ${#STALE_PAGES[@]} -gt 0 ]]; then
        for stale_html in "${STALE_PAGES[@]}"; do
            if [[ "$DRY_RUN" == true ]]; then
              log "DRY-RUN" "Would prune stale rendered page: $stale_html"
            else
              # SIDE EFFECT: deletes stale rendered HTML not backed by a current source file
              rm -f "$stale_html"
              log "INFO" "Pruned stale rendered page: $stale_html"
            fi
        done
    fi

    end_ts=$(date +%s)
    duration=$((end_ts - start_ts))

    # Gather Oliver warning total from adapter batch (if any)
    warning_total=0
    warnings_file="$TMP_DIR/oliver-warnings-batch-$$.log"
    if [[ -f "$warnings_file" ]]; then
      warning_total=$(awk '{ s+=$1 } END { print s+0 }' "$warnings_file" 2>/dev/null || echo 0)
      # SIDE EFFECT: deletes bones/tmp/oliver-warnings-batch-<pid>.log
      rm -f "$warnings_file"
    fi

    # Surface first 2 Oliver warnings inline (adapter wrote them to shared list; its fd3 is not the user's tty)
    warnings_list="$TMP_DIR/oliver-warnings-list-$$.log"
    if [[ -f "$warnings_list" ]]; then
      head -n 2 "$warnings_list" | while IFS= read -r wline || [[ -n "$wline" ]]; do
        log "MARKER" "⚠️  $wline"
      done
      # SIDE EFFECT: deletes bones/tmp/oliver-warnings-list-<pid>.log
      rm -f "$warnings_list"
    fi

    # SIDE EFFECT: writes the output-ownership marker file into output/ (real runs only)
    mark_output_generated

    if [[ "${DRY_RUN:-false}" == true ]]; then
      log "MARKER" "DRY-RUN: would reanimate $pages_rendered tombs in ${duration}s"
    else
      if [[ "$warning_total" -gt 0 ]]; then
        latest_adapter_log=""
        {
          _latest_mtime=""
          for _log in "$LOG_DIR"/rc-oliver-adapter-*.log; do
            [[ -e "$_log" ]] || continue
            _m=$(rk_mtime "$_log" 2>/dev/null || echo 0)
            if [[ -z "$_latest_mtime" || "$_m" -gt "$_latest_mtime" ]]; then
              _latest_mtime="$_m"
              latest_adapter_log="$_log"
            fi
          done
        }
        hint=""
        if [[ -n "$latest_adapter_log" ]]; then
          rel_hint="${latest_adapter_log#"$ROOT_DIR"/}"
          hint=" — see $rel_hint"
        fi
        log "MARKER" "✓ Exorcism complete — $pages_rendered tombs in ${duration}s — $warning_total warnings$hint"
      else
        log "MARKER" "✓ Exorcism complete — $pages_rendered tombs in ${duration}s — output current"
      fi
    fi

    log "INFO" "Rendered $pages_rendered pages in ${duration}s ($RENDERER) warnings=$warning_total"

    log "INFO" "rc-render.sh completed successfully."
}

main "$@"
