#!/bin/bash
# OmaShield tests: run the real scripts and yay hook against stub tools in a
# throwaway HOME. Nothing is installed and no network is used.
ROOT="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" TMPDIR="$T/tmp" T
unset OMASHIELD_OFF OMASHIELD_FORCE AUR_AUDIT_OFF
mkdir -p "$HOME/.local/bin" "$XDG_CONFIG_HOME" "$TMPDIR" "$T/bin" "$T/aur"
export PATH="$T/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/aur/.insteadOf" GIT_CONFIG_VALUE_0="https://aur.archlinux.org/"
ln -s "$ROOT/scripts/aur-shield" "$HOME/.local/bin/omarchy-omashield"

stub() { cat > "$1"; chmod +x "$1"; }
stub "$T/bin/curl" <<'S'
#!/bin/bash
for a in "$@"; do [[ $a == "arg[]="* ]] && n=${a#*=} && b=$n && [[ $n == split ]] && b=splitbase
[[ $a == "arg[]="* && $n != ghost ]] && r+="${r:+,}{\"Name\":\"$n\",\"PackageBase\":\"$b\"}"; done
echo "{\"results\":[$r]}"
S
stub "$T/bin/aur-scan" <<'S'
#!/bin/bash
echo "$*" >> "$T/scan.calls"; rc=0; names=(); prev=
if [[ $1 == scan ]]; then grep -q EVIL "$2/PKGBUILD" && rc=1; echo "scan rc $rc"; exit $rc; fi
for a in "$@"; do
  [[ $prev == --local ]] && { grep -q EVIL "$a/PKGBUILD" && rc=1; names+=("$(basename "$a")")
    d=$(sed -n 's/^aurdep=//p' "$a/PKGBUILD"); [[ $d ]] && names+=("$d"); }
  [[ $prev == --sbom ]] && sbom=$a; prev=$a; done
printf '%s\n' "${names[@]}" | sort -u | jq -R '{name:.,properties:[{name:"aur-scan:source",value:"aur"}]}' | jq -s '{components:.}' > "$sbom"
[[ " $* " == *" --no-confirm "* ]] || { echo "PROMPTED"; exit 0; }
exit $rc
S
stub "$HOME/.local/bin/aur_audit.py" <<'S'
#!/bin/bash
[[ -f $T/guard.silent ]] || echo "__AUR_AUDIT__=low"
S
stub "$T/bin/gum" <<'S'
#!/bin/bash
echo "$*" >> "$T/gum.calls"
if [[ $1 == confirm ]]; then exit "$(cat "$T/confirm" 2>/dev/null || echo 0)"; fi
for a in "$@"; do [[ $a == "$(cat "$T/pick")"* ]] && { echo "$a"; exit 0; }; done; exit 1
S
stub "$T/bin/omarchy-default-agent" <<'S'
#!/bin/bash
echo claude
S
stub "$T/bin/claude" <<'S'
#!/bin/bash
echo "$*" > "$T/claude.args"; pwd > "$T/claude.pwd"; cat > "$T/claude.prompt"
[[ -f $T/claude.fail ]] && exit 1
printf 'RECOMMENDATION: CAUTION\nbecause \033[2Jreasons\n'
[[ -f $T/claude.flood ]] && yes "blah blah"
exit 0
S
pkg() { local d="$T/aur/$1.git"; mkdir -p "$d"; git -C "$d" init -q 2>/dev/null
  printf '%s\n' "${@:2}" > "$d/PKGBUILD"; [[ -f $d/.SRCINFO ]] || printf 'pkgbase = %s\npkgname = %s\n' "$1" "$1" > "$d/.SRCINFO"; git -C "$d" add -A; git -C "$d" commit -qm "$1"; }
echo SECRET > "$T/secret"; mkdir -p "$T/aur/evil.git"; ln -s "$T/secret" "$T/aur/evil.git/link"
pkg good ok; pkg evil EVIL; pkg parent aurdep=child; pkg child EVIL; pkg splitbase ok

source "$ROOT/scripts/lib-gate.sh"
echo claude > "$AGENT_FILE"   # opted in, unless a test says otherwise
A="$XDG_CONFIG_HOME/omashield/approved-aur"
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
decide() { : > "$T/gum.calls"; rm -f "$A"; gate_review "$@" > "$T/out" 2>&1 || gate_advise >> "$T/out" 2>&1; gate_decide; rc=$?; }
head_of() { git -C "$T/aur/$1.git" rev-parse HEAD; }

echo "Install a" > "$T/pick"; decide good evil
check "flagged + install all accepts both" '[[ $rc == 0 && "${GATE_ACCEPTED[*]}" == "good evil" ]]'
check "exactly one question" '[[ $(wc -l < "$T/gum.calls") == 1 ]]'
check "aur-scan never prompts" '! grep -q PROMPTED "$T/out"'
check "approval names the reviewed commit" 'grep -q "^evil [0-9]* $(head_of evil)$" "$A"'
check "agent ran without tools, in an empty dir" 'grep -q -- "--tools  --strict-mcp" "$T/claude.args" && [[ $(cat "$T/claude.pwd") == "$T/tmp/"* ]]'
check "agent sees PKGBUILD but not symlink targets" 'grep -q EVIL "$T/claude.prompt" && ! grep -q "^SECRET" "$T/claude.prompt"'
check "agent output cannot send terminal codes" 'grep -q "because reasons" "$T/out"'
check "review folder is removed" '[[ -z $(ls -A "$T/tmp") ]]'
echo "Install only" > "$T/pick"; decide good evil
check "clean only skips the flagged one" '[[ $rc == 0 && "${GATE_ACCEPTED[*]}" == good ]] && ! grep -q "^evil " "$A"'
echo "Install none" > "$T/pick"; decide good evil
check "none installs nothing" '[[ $rc == 1 && ! -f $A ]]'
echo "Install a" > "$T/pick"; decide parent
check "flagged dependency is covered by the approval" '[[ $rc == 0 ]] && grep -q "^child [0-9]* $(head_of child)$" "$A"'
echo 0 > "$T/confirm"; decide split
check "split package approves its pkgbase" 'grep -q "^splitbase " "$A" && grep -q "^split " "$A"'
decide ghost < /dev/null
check "unfetchable package is flagged" '[[ ${GATE_FLAGGED[*]} == ghost ]]'
touch "$T/guard.silent"; decide good; check "missing verdict is flagged" '[[ ${GATE_FLAGGED[*]} == good ]]'; rm "$T/guard.silent"
touch "$T/claude.fail"; decide evil
check "agent failure still lets the user decide" '[[ $rc == 0 ]] && grep -q "review failed" "$T/out"'; rm "$T/claude.fail"

# The real yay hook, with a minimal stand-in for yay's Lua API.
cat > "$T/hook.lua" <<'S'
local cb = {}
local function nop() end
yay = { log = { debug = nop, warn = nop, info = function(m) io.stderr:write(m, "\n") end },
  create_autocmd = function(n, o) cb[n] = o.callback end, abort = function(m) error("ABORT " .. m, 0) end }
dofile(arg[1])
local ok, e = pcall(cb.AURPreInstall, { match = arg[2], data = { dir = arg[3] } })
print(ok and "BUILD" or e)
S
hook() { setsid -w luajit "$T/hook.lua" "$ROOT/yay-init.lua" "$1" "$T/aur/$1.git" 2>"$T/hook.err" < /dev/null; }
echo "Install a" > "$T/pick"; decide evil
check "hook builds an approved package without rescanning" '[[ $(hook evil) == BUILD ]] && grep -q "you approved" "$T/hook.err"'
pkg evil EVIL changed
check "hook stops a changed package when it cannot ask" '[[ $(hook evil) == ABORT* ]]'
check "OMASHIELD_FORCE works" '[[ $(OMASHIELD_FORCE=evil hook evil) == BUILD ]]'
check "hook passes a clean package" '[[ $(hook good) == BUILD ]]'
touch "$T/guard.silent"; check "hook does not trust a missing verdict" '[[ $(hook good) == ABORT* ]]'; rm "$T/guard.silent"
echo "evil $(($(date +%s) - 4000)) $(head_of evil)" > "$A"
check "expired approval is ignored" '[[ $(hook evil) == ABORT* ]]'

# An approval covers the files, not just the commit.
clone() { rm -rf "$T/build"; git clone -q "$T/aur/$1.git" "$T/build"; }
hookb() { setsid -w luajit "$T/hook.lua" "$ROOT/yay-init.lua" "$1" "$T/build" 2>"$T/hook.err" < /dev/null; }
echo "Install a" > "$T/pick"; decide evil; clone evil
echo old > "$T/build/evil-1-1.pkg.tar.zst"
check "old builds in the folder do not matter" '[[ $(hookb evil) == BUILD ]]'
echo "EVIL more" >> "$T/build/PKGBUILD"
check "edited PKGBUILD voids the approval" '[[ $(hookb evil) == ABORT* ]] && grep -q "^PKGBUILD" "$T/hook.err"'
git -C "$T/build" update-index --assume-unchanged PKGBUILD
check "an edit hidden from git status is still found" '[[ -z $(git -C "$T/build" status --porcelain -uno) && $(hookb evil) == ABORT* ]]'
clone evil; ln -sf /etc/hostname "$T/build/link"
check "redirected symlink voids the approval" '[[ $(hookb evil) == ABORT* ]]'
clone evil; rm "$T/build/PKGBUILD"; ln -s "$T/aur/evil.git/PKGBUILD" "$T/build/PKGBUILD"
check "file replaced by a symlink voids the approval" '[[ $(hookb evil) == ABORT* ]]'
printf 'pkgbase = evil\npkgname = evil\n\tsource = patch.diff\n\tsource = x::https://e.x/a.tgz\n' > "$T/aur/evil.git/.SRCINFO"; pkg evil EVIL src
decide evil; clone evil; echo x > "$T/build/patch.diff"
check "undeclared local source voids the approval" '[[ $(hookb evil) == ABORT* ]] && grep -q "patch.diff (not in" "$T/hook.err" && ! grep -q "a.tgz" "$T/hook.err"'

# A comparison that cannot finish is never a match. Loose objects are removed
# to make git fail partway.
printf 'pkgbase = evil\npkgname = evil\n' > "$T/aur/evil.git/.SRCINFO"
mkdir -p "$T/aur/evil.git/zdir"; echo z > "$T/aur/evil.git/zdir/f"; pkg evil EVIL sub
drop() { local o; o=$(git -C "$T/build" rev-parse "HEAD:$1"); rm -f "$T/build/.git/objects/${o:0:2}/${o:2}"; }
loose() { rm -rf "$T/build"; git clone -q --no-hardlinks "$T/aur/evil.git" "$T/build"
  local p; for p in "$T/build/.git/objects/pack/"*.pack; do [[ -f $p ]] || continue
    mv "$p" "$T/p.pack"; rm -f "${p%.pack}".*; git -C "$T/build" unpack-objects -q < "$T/p.pack"; done; }
decide evil; loose
check "intact copy matches" '[[ $(hookb evil) == BUILD ]]'
drop zdir; echo edited >> "$T/build/zdir/f"
check "partial file list is not a match" '[[ $(git -C "$T/build" ls-tree -r HEAD 2>/dev/null | wc -l) -gt 0 && $(hookb evil) == ABORT* ]] && grep -q "could not list" "$T/hook.err"'
loose; drop .SRCINFO
check "unreadable source list is not a match" '[[ $(hookb evil) == ABORT* ]] && grep -q "source list" "$T/hook.err"'
git -C "$T/aur/evil.git" rm -rq zdir .SRCINFO; git -C "$T/aur/evil.git" commit -qm nosrc; decide evil; clone evil
check "missing source list is not a match" '[[ $(hookb evil) == ABORT* ]]'

# AI review: opt-in and limits.
rm -f "$AGENT_FILE" "$T/claude.args"; decide evil
check "nothing is sent without an answer" '[[ $rc == 0 && ! -f $T/claude.args && ! -f $AGENT_FILE ]] && grep -q "nothing was sent" "$T/out"'
echo "No, only" > "$T/pick"; decide evil
check "a no is remembered and sends nothing" '[[ ! -f $T/claude.args && $(cat "$AGENT_FILE") == none ]]'
rm -f "$AGENT_FILE"; echo "Yes, use" > "$T/pick"; decide evil
check "a yes is remembered for that agent" '[[ -f $T/claude.args && $(cat "$AGENT_FILE") == claude ]]'
echo "Install a" > "$T/pick"
check "yay-guard never uses its own AI" '! grep -rnE -- "--ai (suspicious|always)|AI_MODE" "$ROOT/scripts" "$ROOT/yay-init.lua"'
check "small package is not called incomplete" '! grep -q INCOMPLETE "$T/out"'
head -c 30000000 /dev/zero | tr '\0' a > "$T/aur/evil.git/big"; pkg evil EVIL big; decide evil
check "large file is cut and the review marked incomplete" 'grep -q "INCOMPLETE REVIEW" "$T/out" && (( $(wc -c < "$T/claude.prompt") < 160000 ))'
git -C "$T/aur/evil.git" rm -q big; pkg evil EVIL small; pkg evil EVIL small2
touch "$T/claude.flood"; SECONDS=0; decide evil; rm "$T/claude.flood"
check "endless reply is cut off and marked" '((SECONDS < 20)) && grep -q "reply was cut off" "$T/out" && (( $(wc -c < "$T/out") < 40000 ))'

# Personal hidden-updates list.
stub "$T/bin/yay" <<'S'
#!/bin/bash
echo "good 1-1 -> 2-1"; echo "evil 1-1 -> 2-1"; echo ":: a notice"
S
cat > "$T/upgrade.lua" <<'S'
local cb = {}
local function nop() end
yay = { log = { debug = nop, warn = nop, info = nop }, abort = error,
  create_autocmd = function(n, o) cb[n] = o.callback end }
dofile(arg[1])
local r = cb.UpgradeSelect and cb.UpgradeSelect({ data = { upgrades = {
  { name = "good", repository = "aur" }, { name = "evil", repository = "aur" } } } })
print(r and table.concat(r.exclude, ",") or "")
S
upgrade() { luajit "$T/upgrade.lua" "$ROOT/yay-init.lua" 2>/dev/null; }
H="$XDG_CONFIG_HOME/omashield/hidden-updates"
check "nothing is hidden by default" '[[ $(list_aur_updates | xargs) == "good evil" && -z $(upgrade) && -z $(OMASHIELD_OFF=1 upgrade) ]]'
printf '# mine\nevil  # reason\n' > "$H"
check "listed package is hidden, shield ON and OFF" '[[ $(list_aur_updates) == good && $(upgrade) == evil && $(OMASHIELD_OFF=1 upgrade) == evil ]]'

echo; ((fails == 0)) && echo "All tests passed." || { echo "$fails failed."; exit 1; }
