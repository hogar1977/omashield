-- OmaShield — yay v13 guard hooks (yay-guard verdict + aur-scan review).
-- Governed by the shield state file (enabled=1 runs, enabled=0 registers
-- nothing). Bypass one command with OMASHIELD_OFF=1 (or yay-guard's
-- AUR_AUDIT_OFF=1). Uninstall recognises this file by the marker above.

yay.log.debug("omashield: init.lua loaded")

local state_f = io.open(os.getenv("HOME") .. "/.config/omashield/state", "r")
local shield_on = true  -- absent state file still protects
if state_f then
  for line in state_f:lines() do
    if line:match("^enabled=0$") then shield_on = false end
  end
  state_f:close()
end

-- AUR packages whose published .SRCINFO advertises a placeholder pkgver (e.g.
-- "0") that libalpm sorts newer than the real pkgver() output. yay then
-- "upgrades" them to the same commit on every run. Excluded from upgrades
-- unconditionally — shield ON or OFF — until the AUR metadata is fixed.
-- Keep in sync with BROKEN_PKGVER_PKGS in scripts/lib-state.sh.
local PHANTOM_UPGRADES = {
  ["libfprint-egismoc-sdcp-git"] = true,
}

local function phantom_excludes(upgrades)
  local out = {}
  for _, pkg in ipairs(upgrades or {}) do
    if PHANTOM_UPGRADES[pkg.name] then
      table.insert(out, pkg.name)
    end
  end
  return out
end

local function warn_phantoms(names)
  if #names == 0 then return end
  yay.log.warn("omashield: excluding package(s) with broken AUR version metadata: " ..
    table.concat(names, ", ") .. " — rebuild explicitly with: yay -S <name>")
end

if not shield_on
   or os.getenv("OMASHIELD_OFF") == "1"
   or os.getenv("AUR_AUDIT_OFF") == "1" then
  yay.log.info("omashield: OFF — hooks not registered (yay behaves as stock)")

  -- Still break broken-metadata rebuild loops while the shield is off.
  yay.create_autocmd("UpgradeSelect", {
    desc = "Exclude packages with broken AUR version metadata",
    callback = function(event)
      local exclude = phantom_excludes(event.data.upgrades)
      warn_phantoms(exclude)
      return { exclude = exclude, skip_menu = false }
    end,
  })
  return
end

-- Locate the yay-guard audit engine wherever the package installed it.
local audit_bin = nil
for _, c in ipairs({
  os.getenv("HOME") .. "/.local/bin/aur_audit.py",
  "/usr/local/bin/aur_audit.py",
  "/usr/bin/aur_audit.py",
  "/usr/share/yay-guard/aur_audit.py",
}) do
  local f = io.open(c, "r")
  if f then f:close(); audit_bin = c; break end
end

if not audit_bin then
  yay.log.warn("omashield: aur_audit.py not found — yay-guard hooks are inert (fail-open).")
end

local PY = "python3"

-- AI verdict only when heuristics already flagged something (offline default).
local AI_MODE   = "suspicious"
local ENGINE    = nil          -- nil = inherit AUR_AUDIT_ENGINE from env
local FAIL_ON   = "high"
local RECENT_DAYS = 2          -- pre-exclude AUR pkgs modified this many days ago

local ALLOWLIST = {
  -- ["my-own-package"] = true,
}

-- Decisions from the guarded flows: "<name> <epoch> <commit>" per line. A
-- fresh entry skips the review for that exact AUR commit; a package that
-- changed after it was approved is reviewed and asked about again.
local HOME = os.getenv("HOME")
local CLI = HOME .. "/.local/bin/omarchy-omashield"
local APPROVE_TTL = 3600
local approved = {}
do
  local af = io.open((os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config"))
    .. "/omashield/approved-aur", "r")
  if af then
    local now = os.time()
    for line in af:lines() do
      local name, ts, commit = line:match("^(%S+) (%d+) (%x+)$")
      if name and now - tonumber(ts) <= APPROVE_TTL then approved[name] = commit end
    end
    af:close()
  end
end

-- One-shot override: OMASHIELD_FORCE="pkg1,pkg2", or "1" for all.
local forced = {}
for n in (os.getenv("OMASHIELD_FORCE") or ""):gmatch("[^,%s]+") do forced[n] = true end
local function is_forced(name) return forced[name] or forced["1"] end

local function shquote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function envprefix()
  if ENGINE then return "AUR_AUDIT_ENGINE=" .. shquote(ENGINE) .. " " end
  return ""
end

-- Commit checked out in yay's build directory, or nil.
local function head_commit(dir)
  local f = io.popen("git -C " .. shquote(dir) .. " rev-parse --verify -q HEAD 2>/dev/null", "r")
  if not f then return nil end
  local out = f:read("*a") or ""
  f:close()
  return out:match("^(%x+)")
end

-- Full review (both scanners, AI advice, question) by the OmaShield CLI.
-- Anything but an explicit "allow" blocks.
local function review(base, dir)
  local f = io.popen(shquote(CLI) .. " gate-hook " .. shquote(base) .. " " .. shquote(dir), "r")
  if not f then return false end
  local out = f:read("*a") or ""
  f:close()
  return out:match("__OMASHIELD__=(%a+)%s*$") == "allow"
end

local function audit_upstream(names)
  local verdicts = {}
  if #names == 0 or not audit_bin then return verdicts end
  local parts = { PY, shquote(audit_bin), "check" }
  for _, n in ipairs(names) do parts[#parts + 1] = shquote(n) end
  parts[#parts + 1] = "--ai";      parts[#parts + 1] = AI_MODE
  parts[#parts + 1] = "--fail-on"; parts[#parts + 1] = FAIL_ON
  parts[#parts + 1] = "--tokens";  parts[#parts + 1] = "2>&1"

  local f = io.popen(envprefix() .. table.concat(parts, " "), "r")
  if not f then return verdicts end
  for line in f:lines() do
    local n, v = line:match("^__AUR_AUDIT__=([^=]+)=(%S+)$")
    if n then
      verdicts[n] = v
    else
      io.stderr:write(line, "\n")
    end
  end
  f:close()
  return verdicts
end

local BLOCKING = { critical = true, high = (FAIL_ON == "high") }

-- Review each package before build, unless this commit is already approved.
yay.create_autocmd("AURPreInstall", {
  desc = "AUR security review before building (yay-guard + aur-scan)",
  callback = function(event)
    local base, dir = event.match, event.data.dir
    if ALLOWLIST[base] then
      yay.log.debug("omashield: in allowlist, skipping review of", base)
      return
    end
    if is_forced(base) then
      yay.log.warn("omashield: " .. base .. " forced with OMASHIELD_FORCE — not reviewed.")
      return
    end
    if approved[base] and dir and head_commit(dir) == approved[base] then
      yay.log.info("omashield: " .. base .. " — you approved this version; continuing.")
      return
    end
    yay.log.info("omashield: reviewing " .. base .. "…")
    if not (dir and review(base, dir)) then
      yay.abort("omashield: " .. base .. " was not approved, so yay stopped. " ..
        "To skip the review once: OMASHIELD_FORCE=" .. base .. " yay -S " .. base)
    end
  end,
})

-- On `yay -Syu`: exclude risky AUR packages, continue with the rest.
yay.create_autocmd("UpgradeSelect", {
  desc = "Audit AUR upgrades: exclude the risky ones, continue with the rest",
  callback = function(event)
    local excluded = {}
    local cutoff = (RECENT_DAYS and RECENT_DAYS > 0)
      and (os.time() - RECENT_DAYS * 24 * 60 * 60) or nil

    local to_audit = {}
    for _, pkg in ipairs(event.data.upgrades) do
      if PHANTOM_UPGRADES[pkg.name] then
        excluded[pkg.name] = "broken AUR pkgver metadata"
      elseif is_forced(pkg.name) or approved[pkg.name] then
        -- AURPreInstall still checks that the approved commit is the one built.
        yay.log.info("omashield: keeping " .. pkg.name .. " — approved by you.")
      elseif pkg.repository == "aur" and not ALLOWLIST[pkg.name] then
        if cutoff and pkg.last_modified and pkg.last_modified >= cutoff then
          excluded[pkg.name] = string.format("modified <%dd ago", RECENT_DAYS)
        else
          table.insert(to_audit, pkg.name)
        end
      end
    end

    local verdicts = audit_upstream(to_audit)
    for _, name in ipairs(to_audit) do
      local v = verdicts[name]
      if v and BLOCKING[v] then
        excluded[name] = "risk=" .. v
      elseif v == nil and audit_bin then
        yay.log.warn("omashield: could not audit " .. name .. "; continuing (fail-open).")
      end
    end

    local exclude, any = {}, false
    for name, reason in pairs(excluded) do
      if not any then
        yay.log.warn("==== omashield: packages EXCLUDED from the upgrade ====")
        any = true
      end
      table.insert(exclude, name)
      yay.log.warn(string.format(
        "  - %s (%s). To review and install it: yay -S %s",
        name, reason, name))
    end
    if not any then
      yay.log.info("omashield: no AUR package in the upgrade requires exclusion.")
    end

    -- skip_menu=false: yay still shows its own exclusion menu afterwards.
    return { exclude = exclude, skip_menu = false }
  end,
})
