#!/bin/bash
set -euo pipefail

# ============================================================================
# install_synapps.sh — Minimal synApps module installer with auto build-order
# ============================================================================
#
# Usage:
#   ./install_synapps.sh                  # short-name mode (default)
#   ./install_synapps.sh symlink           # versioned dirs + symlinks
#   ./install_synapps.sh full              # full clone (no --depth 1)
#   ./install_synapps.sh full symlink      # combine flags
#   ./install_synapps.sh config.sh         # source external config to override versions
#
# What it does:
#   1. Clones the EPICS-synApps/support framework
#   2. Clones 11 active synApps modules from GitHub
#   3. Applies minimal per-module patches (TIRPC, SNCSEQ, StreamDevice)
#   4. Auto-scans each module's configure/RELEASE for inter-module dependencies
#   5. Topologically sorts the dependency graph
#   6. Builds all modules in correct order with parallel make at each level
#
# Two directory modes:
#   Default (short-name):  clone directly to e.g. asyn/, seq/, stream/
#   Symlink mode:          clone to e.g. asyn-R4-44-2/ with symlink asyn → asyn-R4-44-2

# ============================================================================
# Phase 1: Argument parsing & configuration
# ============================================================================

SYMLINK_MODE=false
FULL_CLONE=false

for arg in "$@"; do
  case "$arg" in
    symlink) SYMLINK_MODE=true ;;
    full)    FULL_CLONE=true ;;
    *)
      if [[ -f "$arg" ]]; then
        echo "Sourcing config: $arg"
        # shellcheck source=/dev/null
        source "$arg"
      else
        echo "Unknown argument: $arg"
        echo "Usage: $0 [full] [symlink] [config_file]"
        exit 1
      fi
      ;;
  esac
done

# --- Paths (overridable via config file or environment) ---
EPICS_BASE="${EPICS_BASE:-/opt/epics/base}"
SUPPORT_DIR="${SUPPORT_DIR:-/opt/epics/support}"
SUPPORT_TAG="${SUPPORT_TAG:-R6-3}"

# --- Build settings ---
MAKE_JOBS="${MAKE_JOBS:-$(nproc)}"

# Use gnumake if available (EPICS build system prefers it on some platforms)
if command -v gnumake >/dev/null 2>&1; then
  MAKE="${MAKE:-gnumake}"
else
  MAKE="${MAKE:-make}"
fi

# --- Terminal colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
log_step()  { echo -e "\n${CYAN}==>${NC} $*"; }

# ============================================================================
# Phase 1b: Module registry
# ============================================================================
# Each entry defines one synApps module:
#   RELEASE_NAME  — the uppercase variable name used in configure/RELEASE files
#   tag           — the git tag to check out
#   github_org/repo — the GitHub repository path
#
# To add a new module, just add a line following the same format.
# To remove a module, delete or comment out its line.
#
# The default list is only used if MODULES was NOT set by an external config file.
# You can override the entire list by defining MODULES in your config:
#   MODULES=( "ASYN|R4-44-2|epics-modules/asyn" "CALC|R3-7-5|epics-modules/calc" )

if [[ -z "${MODULES+x}" ]]; then
MODULES=(
  # Base / low-level (no inter-module deps — build first)
  "SNCSEQ|R2-2-9|epics-modules/sequencer"
  "ASYN|R4-45|epics-modules/asyn"
  "AUTOSAVE|R6-0|epics-modules/autosave"
  "ALIVE|R1-4-1|epics-modules/alive"
  "DEVIOCSTATS|4.0.1|epics-modules/iocStats"
  "CAPUTRECORDER|R1-7-6|epics-modules/caputRecorder"
  "CAPUTLOG|R4.2|epics-modules/caPutLog"

  # Mid-level (depend on modules above)
  "BUSY|R1-7-4|epics-modules/busy"
  "CALC|R3-7-5|epics-modules/calc"
  "SSCAN|R2-12|epics-modules/sscan"

  # High-level (depend on mid-level modules)
  "STREAM|2.8.26|paulscherrerinstitute/StreamDevice"

  # Aggregate (depends on everything — builds last)
  "XXX|R6-3|epics-modules/xxx"
)
fi  # end of default MODULES (only set if not provided by config file)

# ============================================================================
# Phase 2: Naming helpers
# ============================================================================
# EPICS has a naming mismatch between:
#   - RELEASE variable names (ASYN, SNCSEQ, STREAM, DEVIOCSTATS — uppercase)
#   - GitHub repo names    (asyn, sequencer-mirror, StreamDevice, iocStats)
#   - Convenience paths    (asyn, seq, stream, iocStats — lowercase short names)
#
# These functions bridge the gap.

# link_name — the short/unversioned directory name for a module.
# This is the "user-facing" name used for the clone directory (short-name mode)
# or the symlink target (symlink mode).
# Three modules have non-obvious short names; the rest are lowercase.
link_name() {
  case "$1" in
    SNCSEQ)      echo "seq" ;;
    DEVIOCSTATS) echo "iocStats" ;;
    STREAM)      echo "stream" ;;
    *)           echo "$1" | tr '[:upper:]' '[:lower:]' ;;
  esac
}

# repo_basename — "epics-modules/asyn" → "asyn"
repo_basename() {
  echo "${1##*/}"
}

# versioned_dir — derive the versioned directory name from repo + tag.
# Converts dots in the tag to dashes, appends to repo name.
# e.g. (asyn, R4-44-2)  →  asyn-R4-44-2
#      (StreamDevice, 2.8.24)  →  StreamDevice-2-8-24
#      (sequencer-mirror, R2-2-9)  →  sequencer-mirror-R2-2-9
versioned_dir() {
  local repo="$1" tag="$2"
  echo "${repo}-${tag//./-}"
}

# clone_target — return the directory name to clone into, based on mode.
# Short-name mode:  link_name          (e.g. "asyn", "seq", "stream")
# Symlink mode:     versioned_dir      (e.g. "asyn-R4-44-2", "sequencer-mirror-R2-2-9")
clone_target() {
  local release_name="$1" tag="$2" repo_path="$3"
  local repo
  repo=$(repo_basename "$repo_path")

  if $SYMLINK_MODE; then
    versioned_dir "$repo" "$tag"
  else
    link_name "$release_name"
  fi
}

# ============================================================================
# Phase 3: Support framework setup
# ============================================================================
# The EPICS-synApps/support repository provides the build infrastructure:
#   configure/   — Makefiles, CONFIG, RULES, RELEASE template
#   Makefile     — top-level build entry point
#   utils/       — dependency resolution scripts (depends.pl, convertRelease.pl)
#
# We clone it to a temp directory and rsync its contents into SUPPORT_DIR,
# because SUPPORT_DIR will also contain the modules themselves.

setup_support_framework() {
  # Skip if already set up (configure/ directory exists from a previous run)
  if [[ -d "${SUPPORT_DIR}/configure" ]]; then
    log_info "Support framework already present, skipping clone"
    return 0
  fi

  log_step "Setting up support framework (tag: ${SUPPORT_TAG})"

  mkdir -p "$SUPPORT_DIR"

  local temp_dir
  temp_dir=$(mktemp -d)
  # Clean up temp dir when this function returns (success or failure)
  trap 'rm -rf "$temp_dir"' RETURN

  if $FULL_CLONE; then
    if ! git clone "https://github.com/EPICS-synApps/support.git" "$temp_dir"; then
      log_error "Failed to clone support framework. Check network and GitHub access."
    fi
    ( cd "$temp_dir" && git checkout "$SUPPORT_TAG" ) \
      || log_error "Failed to checkout support framework tag '${SUPPORT_TAG}'"
  else
    if ! git clone --branch "$SUPPORT_TAG" --depth 1 \
      "https://github.com/EPICS-synApps/support.git" "$temp_dir"; then
      log_error "Failed to clone support framework @ ${SUPPORT_TAG}. Check that the tag exists."
    fi
  fi

  # Copy framework contents into SUPPORT_DIR, excluding .git metadata
  rsync -a "$temp_dir/" "$SUPPORT_DIR/" --exclude='.git'

  if [[ ! -d "${SUPPORT_DIR}/configure" ]]; then
    log_error "Support framework setup failed: no configure/ directory in ${SUPPORT_DIR}"
  fi

  log_info "Support framework ready at ${SUPPORT_DIR}"
}

# ============================================================================
# Phase 3b: Central RELEASE file
# ============================================================================
# The central RELEASE file at $(SUPPORT_DIR)/configure/RELEASE is the keystone
# of the EPICS build system. It defines SUPPORT, EPICS_BASE, and a variable for
# each module (e.g. ASYN=$(SUPPORT)/asyn). When any module is built, the build
# system reads this file to resolve $(ASYN), $(CALC), etc. to actual paths.
#
# We write the header (SUPPORT + EPICS_BASE) here, then append module paths
# during cloning.

init_central_release() {
  local rel="${SUPPORT_DIR}/configure/RELEASE"
  log_step "Initializing central RELEASE: ${rel}"

  cat > "$rel" <<EOF
# Central RELEASE — generated by install_synapps.sh
# synApps support tag: ${SUPPORT_TAG}
#
# This file defines paths for all installed synApps modules.
# It is included by each module's own configure/RELEASE via:
#   -include \$(SUPPORT)/configure/RELEASE

SUPPORT=${SUPPORT_DIR}
-include \$(TOP)/configure/SUPPORT.\$(EPICS_HOST_ARCH)

EPICS_BASE=${EPICS_BASE}
-include \$(TOP)/configure/EPICS_BASE
-include \$(TOP)/configure/EPICS_BASE.\$(EPICS_HOST_ARCH)

# --- Module paths (appended during cloning) ---
EOF
}

# ============================================================================
# Phase 3c: Module cloning
# ============================================================================

clone_module() {
  local org="$1" repo="$2" tag="$3" target="$4"
  local url="https://github.com/${org}/${repo}.git"
  local dest="${SUPPORT_DIR}/${target}"

  # If the directory already exists, skip to support idempotent re-runs.
  # Use 'rm -rf <dir>' manually if you need to re-clone a specific module.
  if [[ -d "$dest" ]]; then
    log_warn "Directory exists, skipping clone: ${target}"
    return 0
  fi

  log_info "Cloning ${repo} @ ${tag}  →  ${target}"

  if $FULL_CLONE; then
    # Full clone: get entire repo history, then check out the specific tag
    if ! git clone "$url" "$dest"; then
      log_error "Failed to clone ${url}"
    fi
    ( cd "$dest" && git checkout "$tag" ) || log_error "Failed to checkout '${tag}' in ${target}"
  else
    # Shallow clone (default): prefer --branch <tag> for speed, but some
    # servers/repos don't support it for pure tags. Fall back to clone + fetch tag.
    if git clone --branch "$tag" --depth 1 "$url" "$dest"; then
      : # success
    else
      log_warn "Shallow clone with --branch failed, trying clone + fetch tag..."
      # Clone the default branch shallowly, then fetch the specific tag
      if ! git clone --depth 1 "$url" "$dest"; then
        log_error "Failed to clone ${url}"
      fi
      if ! ( cd "$dest" && git fetch --depth 1 origin tag "$tag" ); then
        log_error "Tag '${tag}' not found in ${repo}. Check the version."
      fi
      ( cd "$dest" && git checkout FETCH_HEAD ) \
        || log_error "Failed to checkout '${tag}' in ${target}"
      log_info "  Checked out tag ${tag} via fetch"
    fi
  fi
}

clone_all_modules() {
  log_step "Cloning modules (${#MODULES[@]} total)"

  local count=0
  for entry in "${MODULES[@]}"; do
    IFS='|' read -r rn tag repo_path <<< "$entry"
    local org="${repo_path%/*}"
    local repo="${repo_path##*/}"
    local target
    target=$(clone_target "$rn" "$tag" "$repo_path")

    clone_module "$org" "$repo" "$tag" "$target"

    # Append to central RELEASE — always use link_name (short name) so that
    # switching module versions only requires updating symlinks, not the RELEASE file.
    echo "${rn}=\$(SUPPORT)/$(link_name "$rn")" \
      >> "${SUPPORT_DIR}/configure/RELEASE"

    ((count += 1))
  done

  log_info "Cloned ${count} modules"
}

# ============================================================================
# Phase 3d: Write per-module configure/RELEASE.local
# ============================================================================
# EVERY standard EPICS module's configure/RELEASE ends with:
#   -include $(TOP)/configure/RELEASE.local
# This is the standard site-specific override mechanism built into EPICS.
#
# We write each module's configure/RELEASE.local with the correct local
# EPICS_BASE and SUPPORT paths, and an include of the central RELEASE
# (which defines all other module paths like $(ASYN), $(CALC), etc.).
#
# EPICS checks for EPICS_BASE during CONFIG processing, BEFORE the late
# includes. Since configure/RELEASE.local is included from within the
# RELEASE file chain, EPICS_BASE is set before the check fires.
#
# Unlike $(TOP)/../RELEASE.local (which is synApps-specific and not
# present in all modules), $(TOP)/configure/RELEASE.local is universal.
#
# This also honors the user's preference to use .local files instead of
# modifying tracked configure/RELEASE files.

write_per_module_release_local() {
  log_step "Writing configure/RELEASE.local for each module"

  for entry in "${MODULES[@]}"; do
    IFS='|' read -r rn _tag _repo <<< "$entry"
    local lname
    lname=$(link_name "$rn")
    local configure_dir="${SUPPORT_DIR}/${lname}/configure"
    local rel_local="${configure_dir}/RELEASE.local"

    # Ensure configure/ directory exists
    mkdir -p "$configure_dir"

    cat > "$rel_local" <<EOF
# Site-specific overrides — generated by install_synapps.sh
# Included via: -include \$(TOP)/configure/RELEASE.local

EPICS_BASE=${EPICS_BASE}
SUPPORT=${SUPPORT_DIR}

# Pull in all other module paths (ASYN, CALC, SNCSEQ, etc.)
-include \$(SUPPORT)/configure/RELEASE
EOF
  done

  log_info "configure/RELEASE.local written for ${#MODULES[@]} modules"
}

# ============================================================================
# Phase 3e: Symlinks (symlink mode only)
# ============================================================================
# In symlink mode, modules are cloned to versioned directories (e.g. asyn-R4-44-2/).
# We create convenience symlinks (asyn → asyn-R4-44-2) so that $(SUPPORT)/asyn
# resolves correctly in the RELEASE file.
#
# In short-name mode, modules are cloned directly to the short name, so no
# symlinks are needed.

create_symlinks() {
  $SYMLINK_MODE || return 0
  log_step "Creating convenience symlinks"

  for entry in "${MODULES[@]}"; do
    IFS='|' read -r rn tag repo_path <<< "$entry"
    local repo
    repo=$(repo_basename "$repo_path")
    local vdir lname
    vdir=$(versioned_dir "$repo" "$tag")
    lname=$(link_name "$rn")

    # Remove any existing file/symlink/directory at the link path
    rm -rf "${SUPPORT_DIR:?}/${lname}"

    ln -sf "$vdir" "${SUPPORT_DIR}/${lname}"
    echo "  ${lname}  →  ${vdir}"
  done
}

# ============================================================================
# Phase 4: Minimal per-module patches
# ============================================================================
# Only the patches that are strictly necessary for correct builds.
# Everything else (optional dependency enablement) is handled by the dependency
# scanner in Phase 5.

apply_patches() {
  log_step "Applying per-module patches"

  local dir

  # --- ASYN: enable TIRPC (required for RTEMS/vxWorks, harmless on Linux) ---
  # Reference: https://github.com/epics-modules/asyn/issues/163
  dir="${SUPPORT_DIR}/$(link_name ASYN)"
  if [[ -d "$dir" ]]; then
    sed -i 's/^# \(TIRPC=YES\)/\1/' "$dir"/configure/CONFIG_SITE* 2>/dev/null || true
    log_info "ASYN: TIRPC enabled"
  fi

  # --- CALC: enable SNCSEQ (sequencer) support if sequencer was installed ---
  # calc's configure/RELEASE has SNCSEQ commented out by default.
  # Uncomment it so calc can build its SNL-related components (sseq record, etc.)
  dir="${SUPPORT_DIR}/$(link_name CALC)"
  if [[ -d "$dir" ]] && [[ -d "${SUPPORT_DIR}/$(link_name SNCSEQ)" ]]; then
    sed -i 's/^#\s*\(SNCSEQ\s*=\)/\1/' "$dir/configure/RELEASE" 2>/dev/null || true
    log_info "CALC: SNCSEQ support enabled (sequencer found)"
  fi

  # --- STREAM (StreamDevice): remove PSI's custom GNUmakefile ---
  # StreamDevice ships its own GNUmakefile that shadows the EPICS build system.
  # We must remove it so that EPICS's Makefile is used instead.
  dir="${SUPPORT_DIR}/$(link_name STREAM)"
  if [[ -f "${dir}/GNUmakefile" ]]; then
    rm -f "${dir}/GNUmakefile"
    log_info "STREAM: removed PSI GNUmakefile (using EPICS build system)"
  fi
  # PCRE (Perl-compatible regex) is optional; comment it out by default.
  # If you need PCRE support in StreamDevice, set it manually in RELEASE.local.
  if [[ -f "${dir}/configure/RELEASE" ]]; then
    sed -i 's/^\s*\(PCRE\s*=\)/#\1/' "${dir}/configure/RELEASE" 2>/dev/null || true
    log_info "STREAM: PCRE disabled (set manually if needed)"
  fi
}

# ============================================================================
# Phase 5: Dependency scanning & topological sort
# ============================================================================
# The EPICS build system resolves inter-module dependencies at build time
# through the RELEASE file mechanism. Each module's configure/RELEASE declares
# which other modules it needs by setting variables like:
#
#   ASYN=$(SUPPORT)/asyn
#   CALC=$(SUPPORT)/calc
#
# We scan these files to build a directed dependency graph, then topologically
# sort it so modules are built in the correct order (dependencies first).
#
# The scan looks for lines matching "VARIABLE = ..." where VARIABLE is one of
# our known module RELEASE names (e.g. ASYN, CALC, SNCSEQ). We skip the
# module's own variable (BUSY's RELEASE setting BUSY=... is not a dependency).

# Return all known module RELEASE variable names as a space-separated string.
_known_module_names() {
  local names=""
  for entry in "${MODULES[@]}"; do
    names+="${entry%%|*} "
  done
  echo "${names% }"
}

# Scan one module's configure/RELEASE and return its hard dependencies —
# other modules it directly references via uncommented variable assignments.
scan_one_module() {
  local rn="$1"        # RELEASE_NAME of the module being scanned
  local lname="$2"     # link_name (for locating the module directory)
  local rel_file="${SUPPORT_DIR}/${lname}/configure/RELEASE"

  # No RELEASE file → no dependencies (shouldn't happen for real modules)
  [[ -f "$rel_file" ]] || return 0

  local deps=""
  local known_names
  known_names=$(_known_module_names)

  for other in $known_names; do
    # Skip self-reference: a module referencing its own variable is not a dependency
    [[ "$other" == "$rn" ]] && continue

    # Match uncommented lines: start-of-line (possibly with whitespace),
    # then VARNAME, optional whitespace, then '='
    # Examples matched:
    #   ASYN=$(SUPPORT)/asyn-4-44
    #   CALC = $(SUPPORT)/calc
    if grep -qE "^\s*${other}\s*=" "$rel_file" 2>/dev/null; then
      deps+=" $other"
    # Match commented-out lines: #VARNAME=...
    # These are optional dependencies in the upstream RELEASE, but the EPICS
    # build system auto-detects and enables them if the module is available via
    # the central RELEASE.  We must treat them as hard deps to ensure correct
    # build order (e.g. ASYN's #CALC= means it needs CALC built first).
    elif grep -qE "^\s*#\s*${other}\s*=" "$rel_file" 2>/dev/null; then
      deps+=" $other"
    fi
  done

  echo "${deps# }"
}

# Main dependency resolution: scan all modules, build graph, topologically sort.
# Sets the global BUILD_LEVELS array where each element is a space-separated
# list of module RELEASE_NAMEs that can be built in parallel.
scan_and_sort() {
  log_step "Scanning module dependencies"

  # --- Data structures ---
  # deps[M]     = space-separated list of modules M depends on
  # indegree[M] = number of M's dependencies not yet satisfied
  # adj[D]      = modules that depend on D (reverse edges for Kahn's algorithm)
  local -A deps=()
  local -A indegree=()
  local -A adj=()

  local known_names
  known_names=$(_known_module_names)

  # Initialize all modules with indegree 0
  for rn in $known_names; do
    indegree["$rn"]=0
  done

  # --- Step 1: Scan each module's RELEASE file ---
  for entry in "${MODULES[@]}"; do
    IFS='|' read -r rn _tag _repo <<< "$entry"
    local lname
    lname=$(link_name "$rn")

    local found
    found=$(scan_one_module "$rn" "$lname")
    deps["$rn"]="$found"

    if [[ -n "$found" ]]; then
      log_info "  ${rn}  depends on: ${found}"
    else
      log_info "  ${rn}  (EPICS_BASE only)"
    fi
  done

  # --- Step 2: Build adjacency graph ---
  # For each dependency D of module M: D must build BEFORE M.
  # Edge direction: D → M  (adj[D] lists M as a dependent)
  for rn in $known_names; do
    for dep in ${deps[$rn]}; do
      adj["$dep"]+=" $rn"
      ((indegree["$rn"] += 1))
    done
  done

  # --- Step 3: XXX is the aggregate module ---
  # XXX's RELEASE uses '-include $(SUPPORT)/configure/RELEASE' which pulls in
  # all modules via file inclusion. Our line-by-line scanner can't detect this
  # pattern, so we explicitly make XXX depend on every other module.
  for rn in $known_names; do
    if [[ "$rn" != "XXX" ]]; then
      # Only add the edge if it wasn't already detected by the scanner
      if [[ ! " ${deps[XXX]:-} " =~ [[:space:]]${rn}[[:space:]] ]]; then
        adj["$rn"]+=" XXX"
        ((indegree["XXX"] += 1))
      fi
    fi
  done

  # --- Step 4: Kahn's algorithm (BFS topological sort) ---
  # Start with all modules that have indegree 0 (no inter-module deps).
  # These depend only on EPICS_BASE, which is pre-installed.
  local -a queue=()
  for rn in $known_names; do
    if [[ ${indegree[$rn]} -eq 0 ]]; then
      queue+=("$rn")
    fi
  done

  if [[ ${#queue[@]} -eq 0 ]]; then
    log_error "Dependency resolution failed: every module has an unresolved dependency (possible cycle)"
  fi

  # Process level by level: all modules in the current queue are independent
  # of each other and can be built in parallel.
  BUILD_LEVELS=()
  while [[ ${#queue[@]} -gt 0 ]]; do
    BUILD_LEVELS+=("${queue[*]}")

    local -a next_queue=()
    for node in ${queue[*]}; do
      # For each module that depends on this node, decrement its indegree.
      # When indegree reaches 0, all its deps are built — it's ready.
      for neighbor in ${adj[$node]:-}; do
        indegree["$neighbor"]=$((indegree["$neighbor"] - 1))
        if [[ ${indegree[$neighbor]} -eq 0 ]]; then
          next_queue+=("$neighbor")
        fi
      done
    done
    queue=("${next_queue[@]}")
  done

  # --- Step 5: Cycle detection ---
  # After Kahn's algorithm, any module with indegree > 0 is part of a cycle.
  for rn in $known_names; do
    if [[ ${indegree[$rn]} -gt 0 ]]; then
      log_error "Circular dependency detected involving: ${rn} (unresolved indegree: ${indegree[$rn]})"
    fi
  done

  # --- Print build plan ---
  echo ""
  log_info "Build plan (${#BUILD_LEVELS[@]} levels):"
  local level_num=0
  for level in "${BUILD_LEVELS[@]}"; do
    ((level_num += 1))
    echo "  Level ${level_num}: ${level}"
  done
}

# ============================================================================
# Phase 6: Build phase
# ============================================================================
# Build modules in topological order. Modules at the same level have no
# dependencies on each other and are built concurrently with make -j.

build_module() {
  local rn="$1"
  local lname
  lname=$(link_name "$rn")
  local dir="${SUPPORT_DIR}/${lname}"

  log_info "Building ${rn}  (${lname})"

  (
    cd "$dir"
    ${MAKE} -j"$MAKE_JOBS" 2>&1 | sed "s/^/  [${rn}] /"
  ) || {
    log_error "Build failed for ${rn}. See output above."
  }

  log_info "${rn} — OK"
}

build_all() {
  log_step "Building modules in dependency order (${#BUILD_LEVELS[@]} levels, ${MAKE} -j${MAKE_JOBS})"

  local level_num=0
  for level in "${BUILD_LEVELS[@]}"; do
    ((level_num += 1))
    echo ""
    log_step "Level ${level_num}/${#BUILD_LEVELS[@]}: ${level}"

    local pids=()
    for rn in $level; do
      build_module "$rn" &
      pids+=($!)
    done

    local failed=0
    for pid in "${pids[@]}"; do
      if ! wait "$pid"; then
        ((failed += 1))
      fi
    done

    if [[ $failed -gt 0 ]]; then
      log_error "${failed} of ${#pids[@]} module(s) failed at level ${level_num}"
    fi
  done

  echo ""
  log_info "All ${#MODULES[@]} modules built successfully"
}

# ============================================================================
# Phase 7: Finalize
# ============================================================================

finalize_release() {
  local rel="${SUPPORT_DIR}/configure/RELEASE"

  # Append local override includes so users can customize without editing
  # the generated RELEASE file.
  cat >> "$rel" <<'EOF'

# --- Local overrides ---
# Use these files to override any settings above without modifying this file.
# NOTE: We do NOT include $(TOP)/configure/RELEASE.local here because when the
# central RELEASE is included from a module's own RELEASE.local, $(TOP) points
# to the module dir, creating a recursive include loop.
-include $(TOP)/../RELEASE.local
-include $(TOP)/../RELEASE.$(EPICS_HOST_ARCH).local
EOF

  log_info "Central RELEASE finalized: ${rel}"
}

print_summary() {
  local mode_str
  mode_str="$($SYMLINK_MODE && echo 'symlink (versioned dirs + symlinks)' || echo 'short-name (direct clone)')"
  local clone_str
  clone_str="$($FULL_CLONE && echo 'full' || echo 'shallow')"

  echo ""
  echo "=============================================="
  echo "  synApps installation complete"
  echo "  ------------------------------------------"
  echo "  Support tag:   ${SUPPORT_TAG}"
  echo "  Modules:       ${#MODULES[@]}"
  echo "  Mode:          ${mode_str}"
  echo "  Clone type:    ${clone_str}"
  echo "  Build order:   ${#BUILD_LEVELS[@]} topological levels"
  echo "  Support dir:   ${SUPPORT_DIR}"
  echo "  Build tool:    ${MAKE} -j${MAKE_JOBS}"
  echo "=============================================="
}

# ============================================================================
# Main
# ============================================================================

main() {
  # --- Pre-flight checks ---
  if [[ ${BASH_VERSINFO[0]} -lt 4 ]]; then
    echo "ERROR: Bash 4.0+ required (found ${BASH_VERSION}). Install bash ≥4.0."
    exit 1
  fi

  if [[ ! -d "${EPICS_BASE}" ]]; then
    log_error "EPICS_BASE not found: ${EPICS_BASE}\n  Run install_epics.sh first, or set EPICS_BASE in your config."
  fi

  for tool in git "$MAKE" gcc rsync; do
    command -v "$tool" >/dev/null 2>&1 || log_error "'${tool}' is required but not found in PATH"
  done

  # Warn if EPICS_HOST_ARCH is not set (make will auto-detect, but it's good practice)
  if [[ -z "${EPICS_HOST_ARCH:-}" ]]; then
    log_warn "EPICS_HOST_ARCH is not set. The build system will auto-detect it."
    log_warn "Consider sourcing /etc/profile.d/epics.sh if EPICS Base was installed."
  fi

  echo ""
  echo "synApps installer — ${SUPPORT_TAG}"
  echo "Mode: $($SYMLINK_MODE && echo 'symlink' || echo 'short-name'),  Clone: $($FULL_CLONE && echo 'full' || echo 'shallow')"
  echo "Build: ${MAKE} -j${MAKE_JOBS}"
  echo ""

  # Prevent interactive prompts from git when checking out tags
  git config --global advice.detachedHead false

  # --- Execution phases ---
  setup_support_framework    # Clone support framework (configure/, Makefile, etc.)
  init_central_release       # Write RELEASE header (SUPPORT, EPICS_BASE)
  clone_all_modules          # Clone all modules + append paths to central RELEASE
  write_per_module_release_local  # Write configure/RELEASE.local with EPICS_BASE & SUPPORT
  create_symlinks             # Symlink mode: link_name → versioned_dir
  apply_patches              # ASYN TIRPC, CALC SNCSEQ, STREAM GNUmakefile
  scan_and_sort              # Scan RELEASE files, topological sort
  finalize_release           # Append local override includes
  build_all                  # Build in dependency order
  print_summary
}

main "$@"
