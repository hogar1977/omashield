#!/bin/bash
# OmaShield — scanner gate: review the exact AUR commits with both tools, add
# AI advice for flagged ones, take ONE decision, and record it for the hooks.

source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib-state.sh"
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib-agent.sh"

# Single-command bypass, also honoured by the native hooks.
shield_bypassed() {
  [[ ${OMASHIELD_OFF:-} == "1" || ${AUR_AUDIT_OFF:-} == "1" ]]
}

# True when both guard tools are available.
gate_tools_ready() {
  command -v aur-scan >/dev/null 2>&1 && aur_audit_bin >/dev/null 2>&1
}

# Tell the user to install the tools themselves, then switch the shield OFF.
tools_missing_notice() {
  local missing
  missing=$(shield_missing_deps | tr '\n' ' ')
  echo -e "\e[1;31mOmaShield needs ${missing:-aur-scanner yay-guard} before it can proceed.\e[0m" >&2
  echo -e "Install them through the standard procedure (Omarchy Menu > Install > AUR," >&2
  echo -e "or yay -S aur-scanner yay-guard), then switch OmaShield ON again." >&2
  shield_state_off
  echo -e "\e[33mOmaShield has switched itself OFF — stock behaviour applies until then.\e[0m" >&2
}

# Abort when the tools are missing. Never installs anything.
require_tools() {
  gate_tools_ready || { tools_missing_notice; return 1; }
}

# --- Review ------------------------------------------------------------------

# Filled by gate_review, keyed by requested package unless noted.
declare -A GATE_BASE=()     # package -> pkgbase
declare -A GATE_TREE=()     # package -> pkgbases of it and its AUR dependencies
declare -A GATE_COMMIT=()   # pkgbase -> reviewed AUR commit
declare -A GATE_BAD=()      # pkgbase -> 1 when yay-guard flagged it
GATE_CLEAN=()
GATE_FLAGGED=()
GATE_ACCEPTED=()
GATE_DIR=""

gate_cleanup() {
  [[ -n $GATE_DIR && -d $GATE_DIR ]] && rm -rf "$GATE_DIR"
  GATE_DIR=""
}

# Fill GATE_BASE for the given names (split packages share one AUR repo).
gate_resolve_bases() {
  local args=() n name base
  for n in "$@"; do
    [[ -n ${GATE_BASE[$n]:-} ]] || args+=(--data-urlencode "arg[]=$n")
  done
  ((${#args[@]})) || return 0
  while IFS=$'\t' read -r name base; do
    [[ $base =~ ^[a-zA-Z0-9@_+][a-zA-Z0-9@._+-]*$ ]] && GATE_BASE[$name]=$base
  done < <(curl -fsS -m 30 -G "https://aur.archlinux.org/rpc/" \
    -d v=5 -d type=info "${args[@]}" 2>/dev/null \
    | jq -r '.results[] | [.Name, .PackageBase] | @tsv' 2>/dev/null)
}

# Clone a pkgbase once and pin the commit that gets reviewed.
gate_fetch() {
  local base=$1 commit
  [[ -n ${GATE_COMMIT[$base]:-} ]] && return 0
  GIT_TERMINAL_PROMPT=0 timeout 60 git clone -q \
    "https://aur.archlinux.org/$base.git" "$GATE_DIR/src/$base" 2>/dev/null || return 1
  commit=$(git -C "$GATE_DIR/src/$base" rev-parse --verify -q HEAD) || return 1
  GATE_COMMIT[$base]=$commit
}

# gate_guard <pkgbase> <dir>: yay-guard's verdict. 0 only for an explicit
# verdict below high; no verdict at all counts as flagged.
gate_guard() {
  local out verdict
  out=$("$(aur_audit_bin)" hook "$1" "$2" --ai never --fail-on high 2>&1)
  verdict=$(sed -n 's/^__AUR_AUDIT__=//p' <<< "$out" | tail -n1)
  sed '/^__AUR_AUDIT__=/d' <<< "$out"
  case "$verdict" in
    info|low|medium) return 0 ;;
    high|critical)   return 1 ;;
    *) echo "yay-guard gave no verdict for $1 — treating it as flagged."; return 1 ;;
  esac
}

# Review one requested package and its AUR dependency tree; report on stdout.
gate_review_one() {
  local pkg=$1 bad=0 base dep rc
  gate_resolve_bases "$pkg"
  base=${GATE_BASE[$pkg]:-}
  if [[ -z $base ]] || ! gate_fetch "$base"; then
    echo "Could not fetch $pkg from the AUR — it was NOT reviewed."
    return 1
  fi

  local sbom="$GATE_DIR/$base.sbom" out="$GATE_DIR/$base.scan"
  local dirs=(--local "$GATE_DIR/src/$base") bases=("$base") deps=() round
  [[ $pkg == "$base" ]] && dirs=("$pkg" "${dirs[@]}")
  # aur-scan downloads AUR dependencies itself, at a commit it does not name.
  # Fetch them here and rescan, until every scanned file is a pinned one.
  for round in 1 2 3 4 5 6; do
    rm -f "$sbom"
    # --no-confirm: aur-scan's own "Proceed?" turns a "y" into a clean exit,
    # which hid the finding from OmaShield and lost the user's choice.
    aur-scan check "${dirs[@]}" --no-confirm --fail-on high --no-color \
      --sbom "$sbom" > "$out" 2>&1 < /dev/null
    rc=$?
    mapfile -t deps < <(jq -r '.components[]? | select(any(.properties[]?;
      .name == "aur-scan:source" and .value == "aur")) | .name' "$sbom" 2>/dev/null)
    ((${#deps[@]})) && gate_resolve_bases "${deps[@]}"
    local added=0
    for dep in "${deps[@]}"; do
      dep=${GATE_BASE[$dep]:-$dep}
      [[ " ${bases[*]} " == *" $dep "* ]] && continue
      if gate_fetch "$dep"; then
        bases+=("$dep"); dirs+=(--local "$GATE_DIR/src/$dep"); added=1
      else
        echo "Could not fetch the AUR dependency $dep — it was NOT reviewed."
        bad=1
      fi
    done
    ((added)) || break
  done
  GATE_TREE[$pkg]="${bases[*]}"

  echo "[aur-scan]"
  cat "$out"
  ((rc == 0)) || bad=1
  for dep in "${bases[@]}"; do
    echo "[yay-guard] $dep"
    gate_guard "$dep" "$GATE_DIR/src/$dep" || { GATE_BAD[$dep]=1; bad=1; }
  done
  return $bad
}

# gate_review <pkg>...: 0 when all are clean, 1 when any is flagged.
gate_review() {
  GATE_CLEAN=(); GATE_FLAGGED=(); GATE_ACCEPTED=()
  GATE_BASE=(); GATE_TREE=(); GATE_COMMIT=(); GATE_BAD=()
  gate_cleanup
  GATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/omashield.XXXXXX") || return 1
  mkdir "$GATE_DIR/src" "$GATE_DIR/log"
  trap gate_cleanup EXIT

  local pkg
  gate_resolve_bases "$@"
  for pkg in "$@"; do
    echo -e "\e[1;36m── Reviewing $pkg (aur-scan + yay-guard, with AUR dependencies) ──\e[0m"
    # No pipe here: the function must set its results in this shell.
    if gate_review_one "$pkg" > "$GATE_DIR/log/$pkg"; then
      GATE_CLEAN+=("$pkg")
      cat "$GATE_DIR/log/$pkg"
      echo -e "\e[1;32m✓ $pkg: no high/critical findings.\e[0m\n"
    else
      GATE_FLAGGED+=("$pkg")
      cat "$GATE_DIR/log/$pkg"
      echo -e "\e[1;31m▲ $pkg: high/critical findings, or it could not be fully reviewed.\e[0m\n"
    fi
  done
  ((${#GATE_FLAGGED[@]} == 0))
}

# Ask the agent about every flagged package.
gate_advise() {
  local pkg base
  for pkg in "${GATE_FLAGGED[@]}"; do
    base=${GATE_BASE[$pkg]:-}
    [[ -n $base && -n ${GATE_COMMIT[$base]:-} ]] || continue
    agent_review "$base" "$GATE_DIR/src/$base" "$GATE_DIR/log/$pkg"
    # A flagged dependency has its own files; review those too.
    local dep
    for dep in ${GATE_TREE[$pkg]:-}; do
      [[ $dep != "$base" && -n ${GATE_BAD[$dep]:-} ]] || continue
      agent_review "$dep" "$GATE_DIR/src/$dep" "$GATE_DIR/log/$pkg"
    done
  done
}

# --- Decision ----------------------------------------------------------------

# The one and only question. Fills GATE_ACCEPTED and records the approval for
# the hooks; returns 1 when nothing is to be installed.
gate_decide() {
  local all="Install all (${#GATE_CLEAN[@]} clean, ${#GATE_FLAGGED[@]} flagged)"
  local clean="Install only the ${#GATE_CLEAN[@]} clean package(s)"
  local none="Install none of these AUR packages"
  local options=() answer
  gate_cleanup

  if ((${#GATE_FLAGGED[@]} == 0)); then
    gum confirm --default=true \
      --affirmative="Install ${#GATE_CLEAN[@]} AUR package(s)" \
      --negative="Install none" \
      "No high/critical findings. Install the reviewed AUR packages?" || return 1
    GATE_ACCEPTED=("${GATE_CLEAN[@]}")
  else
    ((${#GATE_CLEAN[@]})) && options+=("$clean")
    ((${#GATE_CLEAN[@]})) || all="Install anyway"
    options+=("$none" "$all")
    answer=$(gum choose --header "Flagged: ${GATE_FLAGGED[*]} — your choice is final" \
      "${options[@]}") || return 1
    case "$answer" in
      "$all")   GATE_ACCEPTED=("${GATE_CLEAN[@]}" "${GATE_FLAGGED[@]}") ;;
      "$clean") GATE_ACCEPTED=("${GATE_CLEAN[@]}") ;;
      *)        return 1 ;;
    esac
  fi

  local pkg base records=()
  for pkg in "${GATE_ACCEPTED[@]}"; do
    base=${GATE_BASE[$pkg]:-}
    [[ -n $base && -n ${GATE_COMMIT[$base]:-} ]] && records+=("$pkg" "${GATE_COMMIT[$base]}")
    for base in ${GATE_TREE[$pkg]:-}; do records+=("$base" "${GATE_COMMIT[$base]}"); done
  done
  shield_approve "${records[@]}"
}

# --- Build inputs --------------------------------------------------------------

# gate_differences <dir> <commit>: list package files in <dir> that are not
# exactly the ones in <commit>. Returns 1 when the comparison could not be
# completed, so empty output alone never means a match. Contents are hashed
# directly, because git's index can be told to ignore changes. Downloads and
# old builds in the same folder are not part of the package; makepkg checks
# downloads itself.
gate_differences() {
  local work rc
  work=$(mktemp -d) || { echo "(could not compare: no temporary folder)"; return 1; }
  gate_compare "$1" "$2" "$work"
  rc=$?
  rm -rf "$work"
  return $rc
}

gate_compare() {
  local dir=$1 commit=$2 work=$3 head meta path mode type oid now name
  local -A tracked=()
  # Complete listings first, each with its exit status checked.
  if ! head=$(git -C "$dir" rev-parse --verify -q HEAD); then
    echo "(could not read the AUR commit)"; return 1
  fi
  if [[ $head != "$commit" ]]; then
    echo "(a different AUR commit)"; return 0
  fi
  if ! git -C "$dir" ls-tree -r -z "$commit" > "$work/tree" 2>/dev/null || [[ ! -s $work/tree ]]; then
    echo "(could not list the package files)"; return 1
  fi
  if ! git -C "$dir" cat-file blob "$commit:.SRCINFO" > "$work/srcinfo" 2>/dev/null \
      || ! grep -qE '^pkgbase = .' "$work/srcinfo" || ! grep -qE '^pkgname = .' "$work/srcinfo"; then
    echo "(could not read the package's source list, .SRCINFO)"; return 1
  fi

  while IFS=$'\t' read -r -d '' meta path; do
    read -r mode type oid <<< "$meta"
    tracked[$path]=1
    now=""
    case "$mode" in
      120000) [[ -L $dir/$path ]] \
        && now=$(printf '%s' "$(readlink -- "$dir/$path")" | git -C "$dir" hash-object --stdin) ;;
      100644|100755) [[ -f $dir/$path && ! -L $dir/$path ]] \
        && now=$(git -C "$dir" hash-object --no-filters -- "$dir/$path") ;;
    esac
    [[ -n $now && $now == "$oid" ]] || printf '%q\n' "$path"
  done < "$work/tree"

  # Local files the package builds from must be part of the commit too.
  sed -nE 's/^[[:space:]]*(source(_[a-z0-9_]+)?|install|changelog) = //p' \
    "$work/srcinfo" > "$work/sources" || { echo "(could not read the source list)"; return 1; }
  while IFS= read -r name; do
    [[ $name == *://* ]] && continue
    name=${name##*::}
    [[ -n $name && -n ${tracked[$name]:-} ]] || printf '%q (not in the package)\n' "$name"
  done < "$work/sources"
  return 0
}

# gate_verify <dir> <commit>: called by yay-init.lua before it uses an approval.
gate_verify() {
  local changed=""
  if [[ $2 =~ ^[0-9a-f]{40,64}$ ]] && changed=$(gate_differences "$1" "$2" 2>&1) \
      && [[ -z $changed ]]; then
    echo "__OMASHIELD__=match"
  else
    printf 'Changed since you approved it, or could not be verified:\n%s\n' "$changed" >&2
    echo "__OMASHIELD__=differs"
  fi
}

# --- Native yay hook ---------------------------------------------------------

# gate_hook <pkgbase> <dir>: called by yay-init.lua for each package that is
# about to be built and has no approval for this exact commit. The last stdout
# line is the answer; everything else goes to stderr.
gate_hook() {
  local base=$1 dir=$2 log bad=0 rc
  log=$(mktemp) || return 1
  {
    echo "[aur-scan]"
    aur-scan scan "$dir" --fail-on high --no-color < /dev/null 2>&1; rc=$?
    ((rc == 0)) || bad=1
    echo "[yay-guard] $base"
    if aur_audit_bin >/dev/null; then
      gate_guard "$base" "$dir" || bad=1
    else
      echo "yay-guard is not installed — not reviewed."; bad=1
    fi
  } > "$log"
  cat "$log" >&2

  if ((bad == 0)); then
    rm -f "$log"
    echo "__OMASHIELD__=allow"
    return 0
  fi

  echo -e "\e[1;31m▲ $base: high/critical findings, or it could not be fully reviewed.\e[0m" >&2
  if ! { : < /dev/tty; } 2>/dev/null; then
    echo "No terminal to ask on — not installing $base." >&2
    rm -f "$log"
    echo "__OMASHIELD__=block"
    return 0
  fi
  # The agent reads the published commit, so its advice would not cover files
  # that were edited here. The scanners above did read the edited files.
  local changed
  if ! changed=$(gate_differences "$dir" "$(git -C "$dir" rev-parse --verify -q HEAD)" 2>&1) \
      || [[ -n $changed ]]; then
    printf '\e[1;33mFiles here differ from the published package or could not be verified, so there is no AI review:\e[0m\n%s\n' "$changed" >&2
  else
    agent_review "$base" "$dir" "$log" < /dev/tty >&2
  fi
  rm -f "$log"
  if gum confirm --default=false \
      --affirmative="Install anyway" --negative="Stop this yay run" \
      "Not approved yet, or changed since you approved it: $base. Install it?" \
      < /dev/tty >&2; then
    echo "__OMASHIELD__=allow"
  else
    echo "__OMASHIELD__=block"
  fi
}
