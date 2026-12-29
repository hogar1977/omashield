# OmaShield

Checks AUR packages before Omarchy updates or installs them, and lets you
choose exactly what gets updated.

![The OmaShield panel](preview.png)

Anyone can publish to the AUR, so a package can turn malicious between two
updates. OmaShield scans packages first, explains what it found, and leaves
the decision to you.

> **Use at your own risk.** OmaShield was written with AI assistance and comes
> without any guarantee. A clean scan does not prove that a package is safe.

## How it works

1. **Pick.** Update lists all pending repo, AUR and mise updates, already
   selected. Deselect anything you want to leave for later.
2. **Scan.** Two tools check the selected AUR packages and the AUR packages
   they depend on: `aur-scan` looks for dangerous code, and `yay-guard` looks
   for suspicious signs, such as a known-bad package or a missing maintainer.
3. **Get advice.** If a package has a high-risk finding, or could not be fully
   checked, an AI agent can read its files and recommend install, caution, or
   avoid. It only advises, and is used only if you say yes the first time.
4. **Decide.** Install everything, only the clean packages, or none. You are
   asked once, and repo updates continue either way.

Your approval covers only the files that were scanned and lasts one hour. They
are compared again right before the build, and you are asked again if anything
changed. Running `yay`
yourself is covered too: it stops and asks when a package is flagged.

## Install

1. Install the two scanners, which OmaShield needs:

   ```bash
   yay -S aur-scanner yay-guard
   ```

2. Add the plugin:

   ```bash
   omarchy plugin add https://github.com/hogar1977/omashield.git --enable
   ```

3. Click the shield in the bar and switch it ON.

It also uses `python3`, `jq`, `curl`, `git`, `gum` and `fzf`, and needs yay 13
or newer. OmaShield never installs the scanners for you. If one goes missing,
it tells you and switches itself OFF.

## The panel

| Control | What it does |
|---|---|
| ON/OFF | Turns the checks on or off. OFF means normal Omarchy updates. |
| Update | Starts the update described above. |
| Install AUR | Search for AUR packages, check them, then install. |
| Audit AUR | Scans the AUR packages you already have. Changes nothing. |
| Uninstall | Removes OmaShield and restores the normal menu. |

While OmaShield is ON, **Update** and **Install > AUR** in the Omarchy Menu use
it too. An update icon appears next to the shield when updates are pending. To
avoid seeing two, run `omarchy plugin disable omarchy.system-update`.

## Settings

**AI reviewer:** off until you agree to it. The review sends the package's files
and scan results to the AI provider, so OmaShield asks once and remembers your
answer. Change it with `omarchy-omashield agent <name>`: `auto` (Omarchy's
default agent), `claude`, `opencode`, `pi`, `none`, or `ask`. Without it, both
scanners still work as usual. The agent gets no tools, because a package could
contain text meant to trick it.

**Hidden updates:** list AUR packages you never want offered as updates in
`~/.config/omashield/hidden-updates`, one per line. This also applies while
OmaShield is OFF.

**Skip the checks once:** put `OMASHIELD_FORCE="package"` before a `yay`
command to skip them for that package, or `OMASHIELD_OFF=1` to skip them all.

## What it changes on your system

Nothing changes until you first switch it ON. Then it sets up:

| Path | Purpose |
|---|---|
| `~/.config/yay/init.lua` | Makes `yay` run the checks. An existing file is backed up. |
| `~/.config/omarchy/extensions/omarchy-menu.jsonc` | Sends the two menu entries to OmaShield. |
| `~/.local/bin/omarchy-omashield` | The command. |
| `~/.config/omashield/` | Settings and saved choices. |

OmaShield never asks for administrator rights itself. `yay`, `pacman` and the
Omarchy updater do that when they install something.

## Uninstall

Use **Uninstall** in the panel, or run:

```bash
omarchy-omashield uninstall
```

This undoes everything above, but keeps `aur-scanner` and `yay-guard`.

## Credits and feedback

The scanning is done by
[aur-scanner](https://github.com/KiefStudioMA/ks-aur-scanner) and
[yay-guard](https://github.com/jwcastillo/yay-guard). If they help you, give
them a star.

Reviews, issues and pull requests are welcome, especially from people who know
AUR packaging or malware. Run `tests/run.sh` to test changes; it installs
nothing.

[MIT license](LICENSE)
