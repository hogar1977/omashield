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
local STRICT    = false        -- fail-open: missing auditor warns, doesn't block
local RECENT_DAYS = 2          -- pre-exclude AUR pkgs modified this many days ago

local ALLOWLIST = {
  -- ["my-own-package"] = true,
}

-- Explicit user force from the guarded flows. guard-install.sh and
-- guard-update.sh record "<name> <epoch>" here when you choose "Force
-- install anyway"; fresh entries (<= FORCE_TTL) bypass both hook layers for
-- that package only. Everything else is still audited. Expires automatically
-- so a past force never silently disables future protection.
local FORCED_FILE = os.getenv("HOME") .. "/.config/omashield/forced-aur"
local FORCE_TTL = 3600
local forced = {}
do
  local ff = io.open(FORCED_FILE, "r")
  if ff then
    local now = os.time()
    for line in ff:lines() do
      local name, ts = line:match("^(%S+)%s*(%d*)$")
      if name then
        if ts and ts ~= "" then
          ts = tonumber(ts)
          if ts and (now - ts) <= FORCE_TTL then forced[name] = true end
        else
          forced[name] = true
        end
      end
    end
    ff:close()
  end
  -- One-shot per-command override: OMASHIELD_FORCE="pkg1,pkg2" or "1" for all.
  local env_force = os.getenv("OMASHIELD_FORCE")
  if env_force == "1" then
    forced["*"] = true
  elseif env_force and env_force ~= "" then
    for n in env_force:gmatch("[^,%s]+") do forced[n] = true end
  end
end

local function is_forced(name)
  return forced[name] or forced["*"]
end

local function shquote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function envprefix()
  if ENGINE then return "AUR_AUDIT_ENGINE=" .. shquote(ENGINE) .. " " end
  return ""
end

local function audit(pkgbase, dir)
  if not audit_bin then return "error" end
  local cmd = envprefix() .. table.concat({
    PY, shquote(audit_bin), "hook", shquote(pkgbase), shquote(dir),
    "--ai", AI_MODE, "--fail-on", FAIL_ON, "2>&1",
  }, " ")
  local f = io.popen(cmd, "r")
  if not f then return "error" end
  local verdict = "error"
  for line in f:lines() do
    local v = line:match("^__AUR_AUDIT__=(%S+)")
    if v then
      verdict = v
    else
      io.stderr:write(line, "\n")
    end
  end
  f:close()
  return verdict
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

-- aur-scan over the build dir; true when high/critical findings block it.
-- (Exit status goes through a temp file: gopher-lua's popen hides it.)
local function aur_scan_dir(pkgbase, dir)
  local tmp = (os.getenv("TMPDIR") or "/tmp") .. "/omashield-scan"
  local cmd = "aur-scan scan " .. shquote(dir) .. " --fail-on high --no-color" ..
              " > " .. tmp .. ".out 2>&1; printf '%s' \"$?\" > " .. tmp .. ".rc"
  local h = io.popen(cmd)
  if h then h:close() else
    yay.log.warn("aur-scan: could not run for " .. pkgbase)
    return false
  end

  local rc = "0"
  local rf = io.open(tmp .. ".rc", "r")
  if rf then rc = rf:read("*a"); rf:close() end

  local of = io.open(tmp .. ".out", "r")
  if of then io.stdout:write(of:read("*a")); of:close() end

  return rc:match("^[1-9]") ~= nil
end

-- Review each package before build: yay-guard verdict, then aur-scan.
yay.create_autocmd("AURPreInstall", {
  desc = "AUR security review before building (yay-guard + aur-scan)",
  callback = function(event)
    local base = event.match
    if ALLOWLIST[base] then
      yay.log.debug("omashield: in allowlist, skipping review of", base)
      return
    end
    if is_forced(base) then
      yay.log.warn("omashield: FORCED " .. base .. " via explicit user choice — skipping yay-guard + aur-scan for this package.")
      return
    end

    -- Layer 1: yay-guard heuristic/metadata verdict.
    if audit_bin then
      yay.log.info("omashield: yay-guard reviewing " .. base .. "…")
      local verdict = audit(base, event.data.dir)
      if verdict == "error" then
        if STRICT then
          yay.abort("omashield: could not audit " .. base .. " (strict mode).")
        else
          yay.log.warn("omashield: could not audit " .. base .. "; continuing (fail-open).")
        end
      elseif BLOCKING[verdict] then
        yay.abort(string.format(
          "omashield: yay-guard BLOCKED %s (risk=%s). Check the report above. " ..
          "To force: OMASHIELD_OFF=1 yay -S %s", base, verdict, base))
      else
        yay.log.info(string.format("omashield: yay-guard ok (%s, risk=%s)", base, verdict))
      end
    else
      yay.log.warn("omashield: yay-guard missing — skipping for " .. base)
    end

    -- Layer 2: aur-scan static pattern review of the downloaded PKGBUILD.
    if event.data.dir then
      yay.log.info("omashield: aur-scan reviewing " .. base .. "…")
      local blocked = aur_scan_dir(base, event.data.dir)
      if blocked then
        yay.abort("omashield: aur-scan BLOCKED " .. base ..
          " — high/critical pattern in the PKGBUILD. To force: OMASHIELD_OFF=1 yay -S " .. base)
      end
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
      elseif is_forced(pkg.name) then
        yay.log.warn("omashield: FORCED " .. pkg.name .. " via explicit user choice — keeping it in the upgrade.")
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
        "  - %s (%s). To install it anyway: OMASHIELD_OFF=1 yay -S %s",
        name, reason, name))
    end
    if not any then
      yay.log.info("omashield: no AUR package in the upgrade requires exclusion.")
    end

    -- skip_menu=false: yay still shows its own exclusion menu afterwards.
    return { exclude = exclude, skip_menu = false }
  end,
})
