#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# ============================================================
#  Project : Rotkeeper
#  Script  : bones/scripts/rc-oliver-adapter.sh
#  Purpose : Pure Bash batch adapter for Oliver renderer.
#            Zero Python requirement. Enforces path boundaries and
#            orchestrates Oliver `meta`/`render`/`wrap` for frontmatter,
#            link rewriting, and template interpolation.
#  Version : 0.7.1
#  Updated : 2026-08-27
#  Phase 6 complete: frontmatter `oliver meta`, template `oliver wrap`, link rewriting `oliver render`, output planning `oliver plan`, manifest `oliver manifest` — direct on pin 06dd640; v2 contract (#244): wrap_meta enriched with version/subtitle/tags/asset_meta via yq --front-matter extract (oliver meta stays 7 S1 fields).
# ============================================================
# Env assumptions: reads INPUT_FORMAT, MARKDOWN_EXTENSIONS, RENDER_PROFILE, SCRIPT_DIR, TEMPLATE_DIR, TMP_DIR, VERSION (canonical via rc-env.sh / rk_load_env); overrides RK_OLIVER_BIN, RK_RENDERER, ROTKEEPER_VERSION when set.
# CWD assumptions: No CWD assumption — all paths are root-relative via ROOT_DIR/BONES_DIR/CONTENT_DIR/etc. derived from rc-env.sh; helpers rk_canonical_path/rk_canonical_or_raw resolve symlinks/portably.
# Input/Output contracts: internal batch worker invoked by render, not a dispatcher command. Reads a TSV manifest with source/destination/template/assets-root/sidecar/binary/layout/flag fields per row; rejects paths outside content/output/template/meta boundaries and unavailable renderer binaries.
#   Oliver meta extracts frontmatter; sidecar metadata overrides page fields. Source extension selects Textile/Cooklang over the configured input default. Per-page render_profile overrides the site HTML/XHTML profile; invalid or escaping templates abort.
#   Oliver render produces the body and Oliver wrap applies the template with merged metadata and link rewriting. Writes pages only under OUTPUT_DIR and short-lived metadata/body/error scratch files under TMP_DIR, plus warning accumulators keyed by RK_RENDER_ID.
#   Failures stop the batch with the underlying error and XHTML raw-HTML guidance when applicable. Manifest dry-run rows skip page writes. See `home/content/docs/oliver-contract.md`.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/rc-utils.sh" || { echo "FATAL: cannot source rc-utils.sh" >&2; exit 1; }
rk_init_script "rc-oliver-adapter" "$@"

if [[ $# -lt 1 ]]; then
  log "ERROR" "Usage: rc-oliver-adapter.sh <batch_manifest.tsv>"
  echo "Usage: rc-oliver-adapter.sh <batch_manifest.tsv>" >&2
  exit 1
fi

MANIFEST_TSV="$1"
if [[ ! -f "$MANIFEST_TSV" ]]; then
  log "ERROR" "Batch manifest file not found: $MANIFEST_TSV"
  echo "ERROR: Batch manifest file not found: $MANIFEST_TSV" >&2
  exit 1
fi

# ---
# get_canonical_path: Resolve a path leniently for boundary checks.
# Inputs: $1 (path; may not exist)
# Outputs: Prints canonical or raw path via rk_canonical_or_raw
# Env: Reads BONES_DIR, DRY_RUN, INPUT_FORMAT, QUIET, ROOT_DIR, TMP_DIR ... (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
get_canonical_path() {
  rk_canonical_or_raw "$1"
}

# ---
# is_within_boundary: Check that a target path stays inside a boundary.
# Inputs: $1 (target), $2 (boundary directory)
# Outputs: Returns 0 if target == boundary or is strictly under it, 1 otherwise
# Env: Reads INPUT_FORMAT, TMP_DIR (via rc-env.sh / rk_init_script); respects DRY_RUN/VERBOSE where applicable
# CWD: No assumption — uses root-relative paths via rk_canonical_path helpers
# ---
is_within_boundary() {
  local target="$1"
  local boundary="$2"
  local c_target
  local c_boundary
  c_target=$(get_canonical_path "$target")
  c_boundary=$(get_canonical_path "$boundary")
  if [[ "$c_target" == "$c_boundary" || "$c_target" == "$c_boundary"/* ]]; then
    return 0
  fi
  return 1
}

# Build a navigation inventory once per batch. Keep all planned paths for
# breadcrumb existence checks, but read titles only for docs/help pages.
# Sidecar titles use the same non-empty dominance rule as page metadata.
doc_entries=()
while IFS=$'\t' read -r nav_src nav_dst _nav_template _nav_assets nav_soul _nav_bin _nav_root nav_content nav_output _nav_templates nav_meta _nav_dry _nav_verbose || [[ -n "$nav_src" ]]; do
  [[ -z "$nav_src" || "$nav_src" =~ ^[[:space:]]*# ]] && continue
  if ! is_within_boundary "$nav_src" "$nav_content" || ! is_within_boundary "$nav_dst" "$nav_output"; then
    log "ERROR" "Boundary violation in documentation navigation inventory: '$nav_src' -> '$nav_dst'"
    exit 1
  fi
  nav_rel="${nav_dst#"$nav_output"/}"
  nav_title=""
  case "$nav_rel" in
    docs/*|help/*)
      nav_title="$(yq --front-matter extract -r '.title // ""' "$nav_src" 2>/dev/null || true)"
      if [[ "$nav_soul" != "NONE" && -f "$nav_soul" ]]; then
        if ! is_within_boundary "$nav_soul" "$nav_meta"; then
          log "ERROR" "Boundary violation: Navigation sidecar '$nav_soul' escapes '$nav_meta'"
          exit 1
        fi
        nav_override="$(yq --front-matter extract -r '.title // ""' "$nav_soul" 2>/dev/null || true)"
        [[ -n "$nav_override" && "$nav_override" != "null" ]] && nav_title="$nav_override"
      fi
      [[ -n "$nav_title" && "$nav_title" != "null" ]] || nav_title="$(basename "${nav_rel%.html}")"
      ;;
  esac
  # shellcheck disable=SC2016  # Literal jq program.
  doc_entries+=("$("$RK_JQ" -nc --arg path "$nav_rel" --arg title "$nav_title" '{path:$path, title:$title}')")
done < "$MANIFEST_TSV"
doc_inventory="$(printf '%s\n' "${doc_entries[@]}" | "$RK_JQ" -s '.')"
unset doc_entries

# Process each item in the TSV batch manifest
while IFS=$'\t' read -r src_path dst_path template_path assets_root soul_path oliver_bin root_dir content_dir output_dir template_dir meta_dir dry_run verbose || [[ -n "$src_path" ]]; do
  [[ -z "$src_path" || "$src_path" =~ ^[[:space:]]*# ]] && continue

  # Boundary safety assertions
  if ! is_within_boundary "$src_path" "$content_dir"; then
    log "ERROR" "Boundary violation: Source path '$src_path' escapes '$content_dir'"
    echo "ERROR: Boundary violation: Source path '$src_path' escapes '$content_dir'" >&2
    exit 1
  fi

  if ! is_within_boundary "$dst_path" "$output_dir"; then
    log "ERROR" "Boundary violation: Target path '$dst_path' escapes '$output_dir'"
    echo "ERROR: Boundary violation: Target path '$dst_path' escapes '$output_dir'" >&2
    exit 1
  fi

  if [[ ! -x "$oliver_bin" ]]; then
    log "ERROR" "Oliver binary is missing or not executable: '$oliver_bin'"
    echo "ERROR: Oliver binary is missing or not executable: '$oliver_bin'" >&2
    exit 1
  fi

  # 1. Extract metadata — Phase 6 S1: Oliver meta (no fallback, pin 9ad86a3)
  #    Input format is derived from extension (overrides config) so --from matches render.
  meta_input_format="${INPUT_FORMAT:-markdown}"
  if [[ "$src_path" == *.textile ]]; then
    meta_input_format="textile"
  elif [[ "$src_path" == *.cook ]]; then
    meta_input_format="cooklang"
  fi
  meta_json="$TMP_DIR/doc-meta-$$.json"
  # SIDE EFFECT (write): captures oliver meta JSON into a bones/tmp scratch file
  if ! "$oliver_bin" meta --from "$meta_input_format" --format json < "$src_path" > "$meta_json" 2>/dev/null; then
    log "ERROR" "Oliver meta failed for '$src_path' (from=$meta_input_format)"
    echo "ERROR: Oliver meta failed for '$src_path'" >&2
    exit 1
  fi
  if ! yq eval '.' "$meta_json" >/dev/null 2>&1; then
    log "ERROR" "Oliver meta returned invalid JSON for '$src_path'"
    echo "ERROR: Oliver meta returned invalid JSON for '$src_path'" >&2
    exit 1
  fi

  doc_title=$(yq -r '.title // ""' "$meta_json" 2>/dev/null || echo "")
  doc_desc=$(yq -r '.description // ""' "$meta_json" 2>/dev/null || echo "")
  doc_author=$(yq -r '.author // ""' "$meta_json" 2>/dev/null || echo "")
  doc_date=$(yq -r '.date // ""' "$meta_json" 2>/dev/null || echo "")
  doc_tmpl=$(yq -r '.template // ""' "$meta_json" 2>/dev/null || echo "")
  doc_palette=$(yq -r '.palette // ""' "$meta_json" 2>/dev/null || echo "")
  doc_render_profile=$(yq -r '.render_profile // ""' "$meta_json" 2>/dev/null || echo "")
  # SIDE EFFECT (delete): removes the doc-meta scratch file
  rm -f "$meta_json"

  [[ "$doc_title" == "null" ]] && doc_title=""
  [[ "$doc_desc" == "null" ]] && doc_desc=""
  [[ "$doc_author" == "null" ]] && doc_author=""
  [[ "$doc_date" == "null" ]] && doc_date=""
  [[ "$doc_tmpl" == "null" ]] && doc_tmpl=""
  [[ "$doc_palette" == "null" ]] && doc_palette=""
  [[ "$doc_render_profile" == "null" ]] && doc_render_profile=""

  title="$doc_title"
  desc="$doc_desc"
  author="$doc_author"
  date="$doc_date"
  tmpl="$doc_tmpl"
  palette="$doc_palette"
  render_profile="$doc_render_profile"

  [[ "$soul_path" == "NONE" ]] && soul_path=""

  # 2. Sidecar metadata overrides (sidecar dominance in 1 yq call)
  if [[ -n "$soul_path" && -f "$soul_path" ]]; then
    if ! is_within_boundary "$soul_path" "$meta_dir"; then
      log "ERROR" "Boundary violation: Sidecar path '$soul_path' escapes '$meta_dir'"
      echo "ERROR: Boundary violation: Sidecar path '$soul_path' escapes '$meta_dir'" >&2
      exit 1
    fi

    soul_json="$TMP_DIR/soul-meta-$$.json"
    # SIDE EFFECT (write): captures sidecar oliver meta JSON into a bones/tmp scratch file
    if ! "$oliver_bin" meta --from "$meta_input_format" --format json < "$soul_path" > "$soul_json" 2>/dev/null; then
      log "ERROR" "Oliver meta failed for sidecar '$soul_path'"
      echo "ERROR: Oliver meta failed for sidecar '$soul_path'" >&2
      exit 1
    fi
    if ! yq eval '.' "$soul_json" >/dev/null 2>&1; then
      log "ERROR" "Oliver meta returned invalid JSON for sidecar '$soul_path'"
      echo "ERROR: Oliver meta returned invalid JSON for sidecar '$soul_path'" >&2
      exit 1
    fi

    s_title=$(yq -r '.title // ""' "$soul_json" 2>/dev/null || echo "")
    s_desc=$(yq -r '.description // ""' "$soul_json" 2>/dev/null || echo "")
    s_author=$(yq -r '.author // ""' "$soul_json" 2>/dev/null || echo "")
    s_date=$(yq -r '.date // ""' "$soul_json" 2>/dev/null || echo "")
    s_tmpl=$(yq -r '.template // ""' "$soul_json" 2>/dev/null || echo "")
    s_palette=$(yq -r '.palette // ""' "$soul_json" 2>/dev/null || echo "")
    # SIDE EFFECT (delete): removes the soul-meta scratch file
    rm -f "$soul_json"

    [[ -n "$s_title" && "$s_title" != "null" ]] && title="$s_title"
    [[ -n "$s_desc" && "$s_desc" != "null" ]] && desc="$s_desc"
    [[ -n "$s_author" && "$s_author" != "null" ]] && author="$s_author"
    [[ -n "$s_date" && "$s_date" != "null" ]] && date="$s_date"
    [[ -n "$s_tmpl" && "$s_tmpl" != "null" ]] && tmpl="$s_tmpl"
    [[ -n "$s_palette" && "$s_palette" != "null" ]] && palette="$s_palette"
  fi

  # 3. Resolve template file
  if [[ -n "$tmpl" ]]; then
    candidate_tmpl="$template_dir/$tmpl"
    if [[ -f "$candidate_tmpl" ]] && is_within_boundary "$candidate_tmpl" "$template_dir"; then
      template_path="$candidate_tmpl"
    fi
  fi

  if [[ ! -f "$template_path" ]] || ! is_within_boundary "$template_path" "$template_dir"; then
    log "ERROR" "Invalid or missing template path '$template_path' for page '$src_path'"
    echo "ERROR: Invalid or missing template path '$template_path' for page '$src_path'" >&2
    exit 1
  fi

  # 4. Invoke Oliver to convert the source (Markdown, Textile, or Cooklang per
  #    input_format in rotkeeper.yaml, default markdown; a source with a
  #    .textile extension always renders as textile and one with a .cook
  #    extension always renders as cooklang, overriding the config default
  #    for that file) to body HTML snippet. S1: frontmatter stripping still
  #    via awk here; when `oliver meta` succeeds the file is known to be
  #    handled, and a future bump will make `oliver render` auto-strip
  #    (then awk becomes no-op/redundant and can be removed).
  #    The output profile mirrors the input-format pattern: render_profile in
  #    rotkeeper.yaml (html default, xhtml opt-in) arrives via RENDER_PROFILE,
  #    and a per-page render_profile in the source frontmatter overrides it
  #    for that file. Only an xhtml profile appends `--to xhtml`, so the
  #    default invocation is byte-identical to the html-only contract.
  # SIDE EFFECT (write): creates bones/tmp and pre-cleans per-page body/err scratch files
  mkdir -p "$TMP_DIR"
  body_tmp="$TMP_DIR/oliver-body-$$.html"
  body_rewritten="$TMP_DIR/oliver-body-rewritten-$$.html"
  oliver_err="$TMP_DIR/oliver-err-$$.log"
  # SIDE EFFECT (delete): removes stale per-page body/err scratch files before rendering
  rm -f "$body_tmp" "$body_rewritten" "$oliver_err"

  # Reuse meta_input_format if already computed for extraction; otherwise derive.
  if [[ -n "${meta_input_format:-}" ]]; then
    input_format="$meta_input_format"
  else
    input_format="${INPUT_FORMAT:-markdown}"
    if [[ "$src_path" == *.textile ]]; then
      input_format="textile"
    elif [[ "$src_path" == *.cook ]]; then
      input_format="cooklang"
    fi
  fi

  profile="${render_profile:-${RENDER_PROFILE:-html}}"
  case "${profile,,}" in
    xhtml)
      profile="xhtml"
      ;;
    html)
      profile="html"
      ;;
    *)
      log "WARN" "Unsupported render_profile '$profile' for '$src_path'; falling back to '${RENDER_PROFILE:-html}'."
      profile="${RENDER_PROFILE:-html}"
      ;;
  esac

  oliver_cmd=("$oliver_bin" render --from "$input_format" --frontmatter yaml)
  if [[ "$profile" == "xhtml" ]]; then
    oliver_cmd+=(--to xhtml)
  fi
  # markdown_extensions (#402): site-level names from rotkeeper.yaml arrive
  # via MARKDOWN_EXTENSIONS and append their same-named --flags. Oliver gates
  # the flags to `--from markdown`, so textile/cooklang sources never see them;
  # an invalid name aborts the batch rather than silently rendering without it
  # (rk_oliver_preflight already failed such config, this is the belt).
  if [[ "$input_format" == "markdown" && -n "${MARKDOWN_EXTENSIONS:-}" ]]; then
    ext_flag_lines=""
    if ! ext_flag_lines="$(rk_markdown_extension_flags 2>&1)"; then
      log "ERROR" "Invalid markdown_extensions in config: $ext_flag_lines"
      echo "ERROR: Invalid markdown_extensions in config: $ext_flag_lines" >&2
      exit 1
    fi
    while IFS= read -r ext_flag; do
      [[ -n "$ext_flag" ]] && oliver_cmd+=("$ext_flag")
    done <<< "$ext_flag_lines"
  fi

  oliver_status=0
  # SIDE EFFECT (write): renders the body HTML snippet into a bones/tmp scratch file; stderr captured alongside
  "${oliver_cmd[@]}" < "$src_path" > "$body_tmp" 2> "$oliver_err" || oliver_status=$?
  if [[ "$oliver_status" -ne 0 ]]; then
    first_err_line="$(head -n1 "$oliver_err" 2>/dev/null || echo "no details")"
    log "ERROR" "Oliver rendering failed for page '$src_path' using template '$template_path' (exit $oliver_status): $first_err_line"
    log "MARKER" "✗ Oliver failed for '$(basename "$src_path")' (exit $oliver_status): $first_err_line"
    echo "ERROR: Oliver rendering failed for page '$src_path' using template '$template_path' (exit $oliver_status): $first_err_line" >&2
    if [[ -f "$oliver_err" && -s "$oliver_err" ]]; then
      cat "$oliver_err" >&2
    fi
    # Surface hint for XHTML fail-closed specifically
    if grep -q "RawHtmlNotXmlWellFormed" "$oliver_err" 2>/dev/null; then
      log "MARKER" "  hint: raw HTML is not allowed under --to xhtml — remove <b>/<i> etc. or switch page to render_profile: html"
    fi
    # Structured failure channel (#290): persist the summary + raw oliver stderr to
    # a render-known scratch file (first failure in the batch wins) so render can
    # surface the reason without scraping logs. Render deletes it after reading.
    if [[ -n "${RK_ADAPTER_FAILURE_FILE:-}" && ! -e "$RK_ADAPTER_FAILURE_FILE" ]]; then
      {
        printf '✗ Oliver failed for %s (exit %s): %s\n' "$(basename "$src_path")" "$oliver_status" "$first_err_line"
        if [[ -f "$oliver_err" && -s "$oliver_err" ]]; then
          cat "$oliver_err"
        fi
        if grep -q "RawHtmlNotXmlWellFormed" "$oliver_err" 2>/dev/null; then
          printf '%s\n' "hint: raw HTML is not allowed under --to xhtml — remove <b>/<i> etc. or switch page to render_profile: html"
        fi
      } > "$RK_ADAPTER_FAILURE_FILE" 2>/dev/null || true
    fi
    # SIDE EFFECT (delete): removes per-page scratch files on render failure (no output page is written)
    rm -f "$body_tmp" "$body_rewritten" "$oliver_err"
    exit 1
  fi

  if [[ -f "$oliver_err" && -s "$oliver_err" ]]; then
    warn_count=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      log "WARN" "Oliver warning for '$src_path': $line"
      # Keep MARKER for log file even though it won't reach terminal via fd 3 (adapter's fd3 is not the user's tty); render will re-surface the first 2 from the shared list
      if [[ $warn_count -lt 2 ]]; then
        log "MARKER" "⚠️  Oliver warning for '$(basename "$src_path")': $line"
      fi
      # SIDE EFFECT (write): appends warnings to the shared bones/tmp warning list for the batch
      echo "Oliver warning for '$(basename "$src_path")': $line" >> "$TMP_DIR/oliver-warnings-list-${RK_RENDER_ID:-$$}.log"
      warn_count=$((warn_count + 1))
    done < "$oliver_err"
    # Accumulate total warnings for render summary (shared across batch)
    if [[ $warn_count -gt 0 ]]; then
      # SIDE EFFECT (write): accumulates the per-page warning count into the shared batch tally under bones/tmp
      echo "$warn_count" >> "$TMP_DIR/oliver-warnings-batch-${RK_RENDER_ID:-$$}.log"
    fi
  fi
  # SIDE EFFECT (delete): removes the stderr scratch file after warnings are harvested
  rm -f "$oliver_err"

  # 5. Link Rewriting — Phase 6 S3: Oliver render AST rewrites (no GAWK, pin 9ad86a3)
  # SIDE EFFECT (write): duplicates the body HTML into the rewrite-stage scratch file
  cp "$body_tmp" "$body_rewritten"

  # Documentation navigation belongs to the adapter, not Oliver interpolation.
  # It travels through the existing literal body slot, so every theme (including
  # XHTML) receives the same markup without new tokens or an upstream pin bump.
  doc_rel="${dst_path#"$output_dir"/}"
  case "$doc_rel" in
    docs/*|help/*)
      [[ -n "$title" ]] || title="$(basename "${doc_rel%.html}")"
      doc_nav="$(rk_render_doc_navigation "$doc_inventory" "$doc_rel" "$title")"
      {
        printf '%s\n' "$doc_nav" | "$RK_JQ" -r '.before'
        # All shipped wrappers own a single page H1. A custom body-only
        # template instead gets a title here so it remains readable.
        if ! grep -qi '<h1[ >]' "$template_path"; then
          printf '<h1>%s</h1>\n' "$(printf '%s' "$title" | "$RK_JQ" -Rs -r '@html')"
        fi
        rk_prepare_doc_body "$body_tmp" "$title"
        printf '\n'
        printf '%s\n' "$doc_nav" | "$RK_JQ" -r '.after'
      } > "$body_rewritten"
      ;;
  esac


  # 6. Template Interpolation Pass — Phase 6 S2: Oliver wrap (direct, pin 9ad86a3)
  #    Seven tokens, html_escape for 5 fields, $assets_root$/$body$ literal,
  #    $if$/$endif$ gating. Bash keeps TEMPLATE_DIR boundary; Oliver handles interpolation.
  if [[ "$dry_run" == "true" ]]; then
    if [[ "$verbose" == "true" ]]; then
      log "DRY-RUN" "Would write rendered HTML for '$src_path' -> '$dst_path'"
    fi
  else
    # SIDE EFFECT (write): creates the page's output directory and writes the final HTML into output/
    mkdir -p "$(dirname "$dst_path")"
    wrap_meta="$TMP_DIR/wrap-meta-$$.json"
    # v2 shared template contract (#244): enrich wrap_meta with the extended
    # scalars. version comes from the canonical bones/config/version source
    # (VERSION, via rk_load_version); subtitle/tags/asset_meta are read from
    # the source frontmatter with yq because oliver meta emits exactly the
    # seven S1 fields and drops lists/maps. The sidecar may override subtitle
    # (adapter-owned merge, same dominance rule as the S1 fields).
    sub_v2=""
    tags_v2=""
    asset_meta_v2=""
    if [[ -f "$src_path" ]]; then
      sub_v2=$(yq --front-matter extract -r '.subtitle // ""' "$src_path" 2>/dev/null || echo "")
      tags_v2=$(yq --front-matter extract -r '(.tags // []) | map(select(. != null and . != "")) | join(", ")' "$src_path" 2>/dev/null || echo "")
      asset_meta_v2=$(yq --front-matter extract -r '[.asset_meta.name, .asset_meta.version, .asset_meta.author, .asset_meta.project, .asset_meta.license] | map(select(. != null and . != "")) | join(" — ")' "$src_path" 2>/dev/null || echo "")
    fi
    if [[ -n "$soul_path" && -f "$soul_path" ]]; then
      s_sub=$(yq --front-matter extract -r '.subtitle // ""' "$soul_path" 2>/dev/null || echo "")
      [[ -n "$s_sub" && "$s_sub" != "null" ]] && sub_v2="$s_sub"
    fi
    [[ "$sub_v2" == "null" ]] && sub_v2=""
    [[ "$tags_v2" == "null" ]] && tags_v2=""
    [[ "$asset_meta_v2" == "null" ]] && asset_meta_v2=""
    # shellcheck disable=SC2016  # Literal jq program.
    "$RK_JQ" -n --arg title "$title" --arg desc "$desc" --arg author "$author" --arg date "$date" --arg palette "$palette" \
      --arg version "${VERSION:-}" --arg subtitle "$sub_v2" --arg tags "$tags_v2" --arg asset_meta "$asset_meta_v2" \
      '{title:$title, description:$desc, author:$author, date:$date, palette:$palette, version:$version, subtitle:$subtitle, tags:$tags, asset_meta:$asset_meta}' > "$wrap_meta" 2>/dev/null || echo '{"title":"","description":"","author":"","date":"","palette":"","version":"","subtitle":"","tags":"","asset_meta":""}' > "$wrap_meta"
    # v3 generic hook (#269): merge every other scalar frontmatter key so a
    # template can reference $anyfield$ without an upstream Oliver change.
    # The typed keys win the merge (right operand) — engine version, joined
    # tags, and the serialized asset_meta must not be clobbered by raw
    # frontmatter. Values stay whatever yq emitted; oliver wrap renders
    # scalars and compact-JSONs objects/arrays.
    if [[ -f "$src_path" ]]; then
      fm_json="$(yq --front-matter extract -o=json '.' "$src_path" 2>/dev/null || true)"
      if [[ -n "$fm_json" && "$fm_json" != "{}" && "$fm_json" != "null" ]]; then
        merged="$(printf '%s' "$fm_json" | "$RK_JQ" -s '.[0] * .[1]' - "$wrap_meta" 2>/dev/null || true)"
        [[ -n "$merged" ]] && printf '%s' "$merged" > "$wrap_meta"
      fi
    fi

    # Stage the wrapped page under TMP_DIR and move it into place only on
    # success — redirecting straight into $dst_path would truncate a published
    # page before oliver runs, and a failed render must not delete output.
    wrap_stage="$TMP_DIR/oliver-wrap-out-$$.html"
    wrap_status=0
    "$oliver_bin" wrap --template "$template_path" --meta-json "$wrap_meta" --assets-root "$assets_root" --body "$body_rewritten" > "$wrap_stage" 2> "$TMP_DIR/oliver-wrap-$$.log" || wrap_status=$?
    if [[ "$wrap_status" -eq 0 ]] && ! mv -f "$wrap_stage" "$dst_path"; then
      wrap_status=1
      # Clear renderer stderr so the diagnostics below report the failed move
      # (unwritable output path) rather than stale oliver output.
      : > "$TMP_DIR/oliver-wrap-$$.log"
    fi
    if [[ "$wrap_status" -ne 0 ]]; then
      wrap_log="$TMP_DIR/oliver-wrap-$$.log"
      wrap_why="$(head -n1 "$wrap_log" 2>/dev/null || true)"
      wrap_fix=""
      if [[ -n "$wrap_why" ]]; then
        wrap_why="oliver: $wrap_why"
      elif [[ -e "$dst_path" && ! -w "$dst_path" ]]; then
        wrap_why="output page exists but is not writable: $dst_path"
        wrap_fix="Fix: chmod u+w '$dst_path' (or delete it), then re-run render"
      elif [[ -d "$(dirname "$dst_path")" && ! -w "$(dirname "$dst_path")" ]]; then
        wrap_why="output directory is not writable: $(dirname "$dst_path")"
        wrap_fix="Fix: chmod u+w '$(dirname "$dst_path")', then re-run render"
      elif [[ ! -d "$(dirname "$dst_path")" ]]; then
        wrap_why="output directory could not be created: $(dirname "$dst_path")"
        wrap_fix="Fix: verify parent-directory permissions along '$dst_path', then re-run render"
      else
        wrap_why="oliver wrap exited $wrap_status with no stderr"
        wrap_fix="Fix: check disk space and the template ('$template_path'), then re-run render"
      fi
      wrap_msg="Oliver wrap failed for page '$src_path' -> '$dst_path': $wrap_why"
      if [[ -n "$wrap_fix" ]]; then
        wrap_msg="$wrap_msg $wrap_fix"
      fi
      log "ERROR" "$wrap_msg"
      echo "ERROR: $wrap_msg" >&2
      # SIDE EFFECT (delete): removes the staged page and wrap scratch files on failure;
      # a previously published page at $dst_path is left intact
      rm -f "$wrap_meta" "$wrap_log" "$wrap_stage"
      exit 1
    fi
    # SIDE EFFECT (delete): removes the wrap meta, staged page, and stderr scratch files on success
    rm -f "$wrap_meta" "$wrap_stage" "$TMP_DIR/oliver-wrap-$$.log"
    # Site navigation: render the config-driven nav (raw HTML) into the page by
    # replacing a literal `<site-nav></site-nav>` placeholder after wrap. Wrapped
    # after interpolation because every non-literal oliver token html-escapes;
    # navigation must remain literal markup, like $body$/$assets_root$. The
    # placeholder is a non-escaped element, so a page without the marker or with
    # an empty navigation config is untouched.
    if grep -q '<site-nav></site-nav>' "$dst_path" 2>/dev/null; then
      nav_html="$(rk_render_navigation "$assets_root" 2>/dev/null || true)"
      if [[ -n "$nav_html" ]]; then
        after="${dst_path}.navpost"
        # The rendered nav is multi-line, which awk's -v cannot hold ("newline
        # in string" error). Pass it as an env var read via ENVIRON; emit `line`.
        RK_NAV="$nav_html" awk '{ line=$0; if (match(line,/<site-nav><\/site-nav>/)) { line=substr(line,1,RSTART-1) ENVIRON["RK_NAV"] substr(line,RSTART+RLENGTH) } print line }' "$dst_path" > "$after" 2>/dev/null && mv "$after" "$dst_path"
      fi
    fi
    log "INFO" "Oliver wrap succeeded for '$src_path'"
    if [[ "$verbose" == "true" ]]; then
      # shellcheck disable=SC2295
      rel_src="${src_path#$content_dir/}"
      [[ "$rel_src" == "$src_path" ]] && rel_src="$(basename "$src_path")"
      # shellcheck disable=SC2295
      rel_dst="${dst_path#$output_dir/}"
      log "MARKER" "  reanimated $rel_src → $rel_dst ($input_format${profile:+/$profile})"
    fi
  fi

  # SIDE EFFECT (delete): removes the body/rewrite scratch files for this page
  rm -f "$body_tmp" "$body_rewritten"
done < "$MANIFEST_TSV"

exit 0
