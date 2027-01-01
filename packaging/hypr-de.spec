Name:           hypr-de
Version:        0.2.42
Release:        1%{?dist}
Summary:        Alpha Hyprland config set (not ready)

License:        MIT
URL:            https://github.com/MasonRhodesDev/hypr-DE
Source0:        %{url}/archive/v%{version}/hypr-DE-%{version}.tar.gz

BuildArch:      noarch
BuildRequires:  systemd-rpm-macros
BuildRequires:  file
BuildRequires:  python3
BuildRequires:  jq
BuildRequires:  bubblewrap
BuildRequires:  /usr/bin/flock
BuildRequires:  /usr/bin/pgrep

Requires:       SwayNotificationCenter
Requires:       bluez
Requires:       bluez-obexd
Requires:       brightnessctl
Requires:       fira-code-fonts
Requires:       fuzzel
Requires:       gnome-keyring
Requires:       google-noto-sans-fonts
Recommends:     gpu-screen-recorder
Requires:       grim
Requires:       gtk4
Requires:       hypridle >= 0.1.8
Requires:       hyprland >= 0.57
Requires:       hyprland-guiutils
Requires:       hyprland-qt-support
Requires:       hyprpicker
Requires:       hyprpolkitagent
Requires:       hyprpwcenter
Requires:       hyprshutdown
Requires:       hyprstate >= 2.6.0
Requires:       dials
Requires:       accountsservice
Requires:       jetbrains-mono-fonts
Requires:       jetbrains-mono-nerd-fonts
Requires:       jq
Requires:       kitty
Requires:       neovim
Requires:       libadwaita
Requires:       /usr/bin/notify-send
Requires:       /usr/bin/flock
Requires:       /usr/bin/pgrep
Requires:       /usr/bin/xrandr
Requires:       lmtt
Requires:       logind-idle-control >= 0.2.4
Requires:       man-db
Requires:       matugen
Requires:       nautilus
Requires:       NetworkManager
Requires:       network-manager-applet
Requires:       nerd-fonts-symbols
Requires:       overskride
Requires:       papirus-icon-theme
Requires:       pavucontrol
Requires:       pipewire
Requires:       pipewire-alsa
Requires:       pipewire-pulseaudio
Requires:       playerctl
Requires:       python3
Requires:       python3-dbus
Requires:       python3-gobject
Requires:       python3-pyxdg
Requires:       qt6ct
Requires:       slurp
Requires:       sni-watcher
Requires:       socat
Requires:       swappy
Requires:       swaybg
Requires:       udiskie
Requires:       uwsm
Requires:       vigil >= 0.3.0
Requires:       waybar
Requires:       waybar-workspace-buttons >= 1.1.2
Requires:       wireplumber
Requires:       wl-clipboard
Requires:       xdg-desktop-portal
Requires:       xdg-desktop-portal-gtk
Requires:       xdg-desktop-portal-hyprland

Recommends:     hyprsunset
Recommends:     satty

%description
hypr-DE is alpha and not ready. It composes supporting tools that need to
stabilize first.

hypr-DE is a packaged Hyprland configuration and the runtime packages it
needs: compositor Lua config, waybar, swaync with notification recovery,
fuzzel, Material You theming via lmtt, monitor profiles via hyprstate,
screenshot/recording tooling. It is not a greeter session. Log into
Hyprland (uwsm-managed) from the Hyprland package; hypr-DE supplies /etc/xdg and
/usr defaults plus a thin per-user override surface (~/.config/hypr/local.lua,
lmtt module shadowing, systemd drop-ins).

NOTE: requires a Lua-config-capable Hyprland build; distro packages older
than the Lua config API cannot run this configuration (see README).

%package gaming
Summary:        Gaming additions for hypr-DE (game workspace routing, Steam session hygiene)
Requires:       hypr-de = %{version}-%{release}
Requires:       python3
Recommends:     steam
Recommends:     gamemode

%description gaming
Optional gaming layer: routes games to a chrome-less idle-inhibited
workspace, focuses Steam Big Picture on controller wake, and cleans up Steam
scopes on session shutdown. Opt in by adding
  dofile("/usr/share/hypr-de/gaming/game-rules.lua")
to ~/.config/hypr/local.lua and enabling the bp-game-focus /
steam-clean-shutdown user units.

%prep
%autosetup -n hypr-DE-%{version}

%build
cp -a dist dist-build
LIBEXECDIR=%{_libexecdir}/hypr-de \
WAYBAR_CFFI=%{_prefix}/lib64/waybar/workspace_buttons.so \
SCENE_PLUGIN=%{_prefix}/lib/hypr-de/hypr-de-scene.so \
    ./packaging/substitute.sh dist-build
mkdir -p dist-build/lmtt-system-modules
mv dist-build/lmtt/modules/* dist-build/lmtt-system-modules/

%check
find dist-build/bin dist-build/libexec -type f -exec sh -c 'head -1 "$1" | grep -q "^#!/bin/bash" && bash -n "$1"' _ {} \;
find dist-build/bin dist-build/libexec -type f -exec sh -c 'head -1 "$1" | grep -q python && python3 -m py_compile "$1"' _ {} \;
./packaging/gen-deps.sh check
./packaging/check-units.sh
export HYPR_DE_ALLOW_UNSEALED=1
./tests/lock-policy.sh
./tests/hypridle-override.sh
./tests/command-construction.sh
./tests/media-stream.sh
./tests/user-config-safety.sh
./tests/privacy-privilege.sh
./tests/installer-trust.sh
./tests/steam-launch-options.sh
./tests/runtime-paths.sh
./tests/pam-rewrite.sh
./tests/share-consent.sh

%install
LIBEXECDIR=%{_libexecdir}/hypr-de \
    ./packaging/install.sh dist-build %{buildroot} main
LIBEXECDIR=%{_libexecdir}/hypr-de \
    ./packaging/install.sh dist-build %{buildroot} gaming
install -d %{buildroot}%{_datadir}/lmtt/modules
install -Dpm644 dist-build/lmtt-system-modules/* -t %{buildroot}%{_datadir}/lmtt/modules/

%post
%systemd_user_post swaybg.service waybar-reload.path waybar-reload.service waybar-watchdog.service wayland-env-guard.path wayland-env-guard.service hyprland-configreload-listener.service hypr-de-prime-theme.service logind-idle-control-tray.service
%{_libexecdir}/hypr-de/hypr-de-sys-setup >/dev/null 2>&1 || :

%posttrans
%{_libexecdir}/hypr-de/hypr-de-reload-sessions >/dev/null 2>&1 || :
%{_libexecdir}/hypr-de/hypr-de-restart-session-units >/dev/null 2>&1 || :
systemctl --global disable --no-reload waybar-watchdog.timer >/dev/null 2>&1 || :
systemctl --global disable --no-reload wayland-env-guard.timer >/dev/null 2>&1 || :

%preun
%systemd_user_preun swaybg.service waybar-reload.path waybar-reload.service waybar-watchdog.service wayland-env-guard.path wayland-env-guard.service hyprland-configreload-listener.service hypr-de-prime-theme.service logind-idle-control-tray.service

%post gaming
%systemd_user_post bp-game-focus.service steam-clean-shutdown.service

%preun gaming
%systemd_user_preun bp-game-focus.service steam-clean-shutdown.service

%files
%license LICENSE
%doc README.md
%{_bindir}/hypr-de-setup
%{_bindir}/hypr-de-set-wallpaper
%{_bindir}/hypr-de-snip
%{_bindir}/hypr-de-record
%{_bindir}/hypr-de-theme
%{_bindir}/hypr-de-help
%{_mandir}/man1/hypr-de-help.1*
%{_mandir}/man7/hypr-de.7*
%{_libexecdir}/hypr-de/
%exclude %{_libexecdir}/hypr-de/bp-game-focus.py
%exclude %{_libexecdir}/hypr-de/steam-clean-shutdown.sh
%{_datadir}/hypr-de/
%exclude %{_datadir}/hypr-de/gaming/
%{_datadir}/lmtt/modules/hypr-de-waybar.toml
%{_datadir}/lmtt/modules/hypr-de-swaync.toml
%{_datadir}/lmtt/modules/hypr-de-nvim.toml
%{_datadir}/lmtt/modules/hypr-de-wallpaper.toml
%{_prefix}/lib/systemd/user/*
%exclude %{_prefix}/lib/systemd/user/bp-game-focus.service
%exclude %{_prefix}/lib/systemd/user/steam-clean-shutdown.service
%exclude %{_prefix}/lib/systemd/user/app-.scope.d/
%{_prefix}/lib/systemd/user-preset/90-hypr-de.preset
%{_prefix}/lib/environment.d/60-hypr-de.conf
%config(noreplace) %{_sysconfdir}/xdg/uwsm/env
%config(noreplace) %{_sysconfdir}/xdg/uwsm/env-hyprland
%{_datadir}/nvim/site/plugin/hypr-de-defaults.lua
%{_datadir}/nvim/site/colors/lmtt-material-you.lua
%config(noreplace) %{_sysconfdir}/greetd/vigil.toml
%{_sysconfdir}/xdg/hypr/hyprland.lua

%files gaming
%{_datadir}/hypr-de/gaming/
%{_libexecdir}/hypr-de/bp-game-focus.py
%{_libexecdir}/hypr-de/steam-clean-shutdown.sh
%{_bindir}/steam-set-launch-options
%{_prefix}/lib/systemd/user/bp-game-focus.service
%{_prefix}/lib/systemd/user/steam-clean-shutdown.service
%{_prefix}/lib/systemd/user/app-.scope.d/
%{_prefix}/lib/systemd/user-preset/90-hypr-de-gaming.preset
%{_prefix}/lib/environment.d/70-hypr-de-gaming.conf

%changelog
* Fri Jan 01 2027 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.42-1
- Games on Xwayland open on the configured primary monitor. Before, the
  primary was never set, although the log said so. It is set again when
  that monitor comes back. After a crash of Xwayland it stays unset until a
  monitor is added or the session restarts. xrandr is a new dependency.
- The primary monitor script and the blank guard run once for an added
  monitor, not twice. The script no longer runs when one is removed.
- When Hyprland crashes while the session is locked, the lock screen comes
  back by itself. Before, it needed a TTY, and a later lock request could end
  the session. This works only when misc:allow_session_lock_restore was on
  before the crash, as it is by default. After the unlock the session runs
  Hyprland's safe mode config until the next login.
- A locked session is no longer ended while another run still recovers its
  lock screen, or when the crash of the lock screen is not proven. In the
  second case a notification says so. In rare cases a lock screen that did
  crash stays up this way and needs a TTY to recover.
- A lock helper that hangs no longer blocks the next lock recovery.
- The Wayland guard waits up to 10 seconds for a starting Hyprland before it
  changes the session environment.

* Wed Dec 30 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.41-1
- The package builds for Fedora again. The COPR build of 0.2.40 stopped in
  the test runner, so Fedora goes from 0.2.39 to this version. All changes
  of 0.2.40 below are new there, also the cases in which a session ends.
- The installed files are the same as in 0.2.40.

* Wed Dec 30 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.40-1
- Super+L and the power menu's Lock lock the session with or without
  hypridle. hypr-de-lock.service answers loginctl lock-session and locks
  before sleep. The locker logs to the journal.
- A crashed lock screen is now restarted by itself. Before, the session
  stayed on Hyprland's lock-dead screen.
- WARNING: with the default failsafe the session ends when no lock screen
  confirms the lock, and unsaved work is lost then. 0.2.39 did this only
  when a lock request found no locker that could lock, and it waited for a
  slow one without a limit. The session now also ends in these cases:
  - A lock request (Super+L, power menu, idle, sleep, logind) gets no
    confirmed lock. vigil-lock has 10 seconds and one retry, so a lock
    screen that is only slow ends the session after about 23 seconds. An
    idle lock gets its warning time on top. Another installed locker that
    is tried after that has 10 seconds too.
  - vigil-lock or your other locker is installed outside /usr/local/bin,
    /usr/bin and /bin. It is no longer found.
  - The lock screen crashes and does not come back: 3 restarts within 30
    seconds failed or crashed again, and no other installed locker took
    over. A fallbacks entry that ends in &, such as hyprlock, does not
    count here. This needs no lock request.
  - The lock screen crashes and your Hyprland config sets
    misc:allow_session_lock_restore = false. No restart is tried.
  - Hyprland does not answer and no live lock screen is found, at a lock
    request or right after an unlock. vigil-lock is then started as after a
    crash. If no lock screen confirms the lock, the session ends after about
    half a minute to a minute and a half. When the process list does not
    answer either, a lock request can end a session whose lock screen still
    works.
  - A lock request from logind, also the one before sleep, takes longer
    than 120 seconds, and then no live lock screen holds the lock or
    neither Hyprland nor the process list answers. If Hyprland was
    relaunched meanwhile, the new one must confirm the lock.
- A lock screen other than vigil-lock, swaylock, gtklock, hyprlock and
  waylock counts as crashed at the next lock request, unless fallbacks in
  /etc/hypr-de/lock.conf lists it. vigil-lock then replaces it, or the
  session ends as after a crash.
- To keep the session in all these cases, set failsafe = warn in
  /etc/hypr-de/lock.conf. Root must own the file, nobody else may write it,
  and your user must be able to read it, so use mode 644. After a crash the
  session then stays locked with nothing to unlock it, so recover from a
  TTY. After a failed lock request it stays open and unlocked, also when
  the machine then sleeps and wakes. When Hyprland does not answer, it can
  be either. A notification says which case it is.
- The idle warning is set by idle_warning in /etc/hypr-de/lock.conf, a
  whole number of seconds from 0 to 60.
  VIGIL_IDLE_WARNING_SECONDS no longer has an effect.
- hypridle turns the screens back on through a script with a fixed PATH.
- Login is faster: uwsm's settle pause is gone and its environment check
  runs every 10 ms in the first 2 seconds.
- A failed desktop portal is repaired at once, at most 3 times in 10
  minutes for each portal. wayland-env-guard.timer is gone.
- Arch: bt-stale-bond-guard is a dependency. It removes a Bluetooth pairing
  that the device has lost. Run hypr-de-setup once after the upgrade to
  enable the guard. Automatic pairing stays off by default. A guard that
  already runs keeps its old setting until you restart it.
- Fedora: waybar loads the workspace buttons from /usr/lib64.
- Steam's Friends List floats. Big Picture focus replaces Steam's wrapper
  in one step and recognises games by the exact SteamLaunch argument.
- The helpers that run after an upgrade look at no more than 8 Hyprland
  sockets per user, so one user cannot hold up the upgrade.
- local.lua.example shows how to load the optional boot scene plugin from
  hypr-de-scene. That package is not in the repositories yet; the README
  says how to build it.
- When a lock cannot turn off the idle control toggle, the journal says why.

* Tue Nov 10 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.39-1
- Workspace zones are plain Lua in main.lua and no longer need the
  workspace-zones compositor plugin. The plugin was built against
  Hyprland's internal headers, so each Hyprland release broke it, and its
  exact version pin held Hyprland upgrades back until a port existed (it
  kept machines on 0.56.2 after 0.57 fixed a compositor crash). The three
  zone keybinds behave as before. Leaving a workspace closes its zone
  through the built-in binds.hide_special_on_workspace_change, which
  main.lua already set.
- hyprland-workspace-zones is no longer required. main.lua no longer loads
  a plugin, and hypr-de-setup no longer warns when it is missing.
- Requires hyprland >= 0.57, for the Lua query API the zones use and for
  the crash fix.

* Tue Oct 13 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.38-1
- hypr-de-wallpaper lmtt module: after every `lmtt switch`, swaybg and the
  hyprlock conf follow the appearance registry, so a wallpaper set from
  dials (or `lmtt wallpaper set`) reaches the desktop without a re-login.
  swaybg restarts only when it shows a different image; a theme toggle
  restarts nothing.

* Tue Oct 13 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.37-1
- Battery: periodic polling replaced by events wherever one exists. The
  waybar clock drops seconds and ticks at 60 s; battery reads at 60 s
  (udev still delivers plug/unplug at once); cpu, memory and temperature
  in the collapsed drawer run at 30 s; custom/power-profile runs once and
  refreshes only on SIGRTMIN+9 (hyprstate sends it on a profile change,
  the click keeps sending it as a belt); custom/media is one long-lived
  `playerctl --follow` stream instead of five processes every 2 s.
- waybar-watchdog.timer (every 30 s) is gone: waybar.service Wants= the
  check, so every start of the bar runs it once after a 5 s settle, and
  the Hyprland event listener runs it after a monitor is added or
  removed. hypr-de-setup sweeps the retired timer's enablement symlink;
  the post-transaction hook stops it in sessions logged in before the
  upgrade.
- wayland-env-guard.timer runs every 30 min (was 5) with 5 min accuracy;
  the .path unit remains the primary trigger.
- Per-host idle timeouts: hypridle.conf declares $lock_timeout (180),
  $blank_timeout (30) and $suspend_timeout (900) at its top; a host
  redefines any of them in ~/.config/hypr-de/hypridle.conf and restarts
  hypridle. hypridle-launch (new, execs hypridle from the drop-in)
  splices the file in after the defaults, keeps the policy byte for
  byte, and drops anything that is not a known knob with a whole number
  of seconds. No file, no change.
* Fri Oct 02 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.36-1
- Screen recorder: SHIFT+Print stops the running recording instead of
  starting another, and the waybar REC indicator shows while recording.
  hypr-de-record now loads base.sh from the libexec dir when run from the
  bin dir, and is_recording matches the 15-char truncated comm
  (gpu-screen-reco).
* Thu Sep 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.35-1
- Warn visuals: the lock wallpaper fades in across the WHOLE warn window
  (vigil.toml lock.warning wallpaper_in_ms=10000) instead of flashing in
  during the final 1.5 s - the blur ramps up fast while the bg image
  gradually materializes, two parallel tracks toward the lock.
  Seat-confirmed against the decided model.
* Thu Sep 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.34-1
- The warn/blur never starts under a live keep-awake claim. The 180 s
  idle-lock listener gains a STATELESS claim gate (no-keep-awake.sh,
  condition_retry=10) that re-derives Wayland client inhibitors, the
  user's toggle, logind idle-blocks, and a running game (Steam overlay /
  gamescope) at fire time. hypridle's own ScreenSaver ledger stays as the
  second belt - it is kept, not trusted: a hypridle restart wipes it and
  clients never re-register, which is how a package upgrade mid-game
  dropped Steam's "Playing a game" claim and blurred over a live game.
- The 10 s condition retry implements decision 2's clock: a claim
  releasing after a long absence warns and locks within ~10 s.
* Thu Sep 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.33-1
- The decided idle/power ladder (POWER_SPEC.md, 2026-09-04): keep-awake
  claims -- the user's toggle and app inhibitors alike, indistinguishable --
  govern only the unlocked machine, where they prevent the 180 s idle lock.
  Once locked, nothing is consulted again.
- A locked screen always blanks: session-locked.sh is now a pure compositor
  lock check; the toggle re-admission that kept a locked screen lit is gone.
- The 900 s idle-suspend listener ignores inhibitors and gates on the
  compositor lock (condition_cmd=session-locked.sh, condition_retry), the
  same shape as the blanker: lock ends every claim's authority, and a
  machine a claim kept unlocked never fires it.
* Wed Sep 03 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.32-1
- Idle suspend now ships as a sane default. A third hypridle listener
  (timeout=900) asks hyprstate via `hyprstate suspend request`; hyprstate
  owns the rest -- the 30 s grace countdown, proof of a live locker,
  cancellation, and the logind Suspend() call -- the identical path a lid
  close takes. Before this, hypridle only locked (180 s) and blanked (30 s
  later) and nothing ever suspended a lidless desktop.
- idle-suspend.sh is a PATH-pinned libexec bridge (BAR-017); a missing
  hyprstate is a silent no-op. The listener deliberately does NOT
  ignore_inhibit, so media, calls, and the user's toggle each defer the
  suspend; hyprstate re-checks logind inhibitors and parks the request in
  DEFERRED. Floor raised to hyprstate >= 2.6.0 for the request verb.
* Wed Sep 03 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.30-1
- Blank-guard: an output re-added during locked blanking joins the blank.
  Deep-sleeping monitors drop their hotplug line ~20 s after DPMS-off and
  re-announce as if freshly plugged, relighting for ~6 minutes per cycle.
  The configreload listener now re-runs the lock-gated blank when the
  compositor holds the lock AND another enabled output is already dark -
  a monitor plugged in at the lit lock screen stays lit.

* Sun Aug 30 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.29-1
- swaybg reads the appearance-profiles registry, the file vigil reads, so
  the desktop and the lock screen cannot show different wallpapers. It used
  to expand WALLPAPER_PATH from the user manager's environment, which is
  read from environment.d only at manager start and outranked forever by a
  set-environment override -- under Linger=yes, that lagged every login for
  eight days. hypr-de-set-wallpaper no longer plants that override.

* Wed Aug 26 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.28-1
- Restart hypridle after an upgrade that rewrote its config. It reads the
  file once at startup and never watches it, so until now a new idle policy
  sat inert until the next login -- observed with a four-day-old hypridle
  running no locked-screen listener on a fully up-to-date machine. Skipped
  while the session is locked: hypridle is KillMode=control-group and a
  locker in its cgroup would die with it.

* Tue Aug 26 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.27-1
- Require logind-idle-control >= 0.2.4. Below that it holds only a logind
  idle inhibitor, which hypridle cannot see, so the toggle never suppressed
  the 180 s idle lock and the session locked itself with the inhibitor on.

* Tue Aug 25 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.26-1
- A locked screen now stays lit while the user's own idle inhibitor is on.
  0.2.25 blanked it regardless, which defeated the point of holding one.
  Only the deliberate logind-idle-control toggle counts: the listener keeps
  ignore_inhibit, so Wayland surface inhibitors and ScreenSaver D-Bus
  cookies -- which video players and browsers set silently -- cannot hold a
  locked screen lit, and session-locked.sh re-admits the toggle alone.
- Locking on purpose (manual or before-sleep) releases a held idle
  inhibitor: deliberately locking ends the session's claim to stay awake,
  so the screen is free to blank. The idle lock deliberately does not --
  an inhibitor is exactly the signal that the session was meant to stay up.

* Tue Aug 25 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.25-1
- Lock scripts resolve the logind session by id: `loginctl show-session
  self` never worked from hypridle's cgroup, so the 240 s blank ignored the
  lock and lock-cmd.sh could not confirm one.
- hypridle owns locked-screen blanking: a 30 s input-idle listener
  (ignore_inhibit, condition_cmd=session-locked.sh on the compositor lock,
  condition_retry, lock-aware on-timeout) blanks locked outputs whether or
  not an inhibitor is held and never re-blanks a screen the user just woke
  (hyprstate#24). Requires hypridle >= 0.1.8 and hyprstate >= 2.5.0.
- The unlocked 240 s blanker is gone: an unlocked session is never blanked,
  since a dark screen over a live desktop is indistinguishable from a locked
  one and hyprstate 2.5.0 relit it a tick later regardless.
- No DPMS poke after an idle lock; tests/lock-policy.sh runs in CI.

* Mon Aug 24 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.24-1
- Require hyprland-workspace-zones on Fedora: the zones compositor plugin is
  stack-managed now (RPM pinned to the exact hyprland version) instead of a
  manual local rebuild, so zones keybinds work on a fresh install.

* Mon Aug 24 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.23-1
- Retire the notification-focus-proxy service; the swaync action-script hook
  is the sole click-to-focus path.
- Stop focusing the sender window when a notification is dismissed via the
  close button or Clear All.

* Sun Aug 23 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.22-1
- Reload live Hyprland sessions after an upgrade so replacing a watched config
  file can no longer leave a stale "Your config has errors" banner on screen.

* Sun Aug 23 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.21-1
- Ship the Neovim baseline in /usr/share/nvim/site instead of /etc/xdg/nvim/sysinit.vim, which the neovim package owns (0.2.20 aborted every Arch install with a file conflict).

* Sun Aug 23 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.20-1
- Declare the new deps in deps.toml (neovim, waybar-workspace-buttons floor); 0.2.19 failed its dependency drift gate.

* Sun Aug 23 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.19-1
- Default editor: install neovim, set EDITOR/VISUAL, hypr-de-help resolves a real editor (fixes the nano-missing failure).
- Ship a package-owned Neovim config + lmtt Material You colorscheme module.
- hypr-de-help view tabs get symbolic icons (no more missing-icon placeholders).
- swaync stylesheet is self-contained (colors inline) so the control-center is no longer transparent.
- Enable logind-idle-control-tray so the idle inhibitor shows in the waybar tray.
- Floor waybar-workspace-buttons at 1.1.2: older builds dispatch the classic
  'hyprctl dispatch workspace N', which newer Hyprland parses as Lua and
  rejects, so clicking a workspace button silently did nothing.

* Sat Aug 22 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.18-1
- Depend on dials (formerly hyprstate-gui); voice dictation is wayland-voice-dictation.

* Thu Aug 20 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.14-1
- Add the cancelable Vigil frost warning only to idle-triggered locks.
- Keep manual and before-sleep locks immediate and enable safe lock restore.

* Thu Aug 20 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.12-1
- Make Voice Dictation an independently installed optional suite application.
- Stop requiring, enabling, or validating its service from Hypr-DE.

* Tue Aug 18 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.11-1
- First-boot hypr-de-setup applies the packaged gradient theme when none
  is recorded, so lmtt-colors.lua and waybar.css exist before first login
- User-facing copy names the greeter entry Hyprland (uwsm-managed)
- Wallpaper re-render uses --no-notify when no Wayland display so setup
  does not stall waiting for a notification daemon

* Mon Aug 17 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.10-1
- prime-theme passes --no-notify: its notification blocked on a daemon
  ordered after itself, freezing login for ~90s before waybar appeared
- Fedora: require python3-pyxdg (uwsm tracebacks without it and every
  greeter login dies instantly), Nerd fonts from hypr-de-extras, and
  papirus-icon-theme; fuzzel and gsettings default to Papirus

* Mon Aug 17 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.9-1
- Ship /etc/greetd/vigil.toml defaulting the greeter to the uwsm-managed
  Hyprland session: without it a fresh install logs into a bare compositor
  (graphical-session.target never activates, so waybar and swaync never start)

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.8-1
- Depend on man-db so hypr-de-help man buttons work on a minimal install.
- Load workspace-zones from the packaged plugin path, not ~/.local only.
- Drop `which` from the waybar notifications exec-if (not on cloud images).
- Watch %t/hypr for wayland-env-guard so a fresh login does not hit the
  path trigger limit.

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.7-1
- Pass release secrets explicitly and always publish COPR and [mason].

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.6-1
- Always initialize the pacman keyring before locally signing [mason].

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.5-1
- Init pacman-key before signing the [mason] extra repo in CI.

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.4-1
- Snapshot Arch sources on tag builds; pull [mason] during makepkg.
- Lint RPMs with binaries, not the SRPM alone (libadwaita filter).

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.3-1
- Filter rpmlint explicit-lib-dependency for libadwaita (noarch help UI).

* Sun Aug 16 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.2-1
- Skip DPMS-off while the session is locked; force DPMS on after lock.
- Wake DPMS from mouse/key so VT return can modeset disabled outputs.

* Fri Aug 14 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.1-1
- Route wallpaper changes through the shared appearance-profiles registry.

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.0-1
- Keybind cheatsheet (SUPER+slash) with descriptions on every bind
- First-login welcome notification (hypr-de-welcome)
- Waybar updates module highlights pending hypr-DE releases
- hypr-de-theme: install/apply/reset themes (tagged lmtt config merge); gradient example
- hypr-de-set-wallpaper now syncs lmtt palette extraction (wallpaper changes retheme)

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.1.4-1
- Require hyprpwcenter (bound to SHIFT+XF86AudioPlay)

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.1.3-1
- hypridle drop-in + hyprlock -c against packaged configs; xdph.conf seeding;
  waybar restart drop-in no longer overrides ExecStart

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.1.2-1
- gpu-screen-recorder becomes a weak dep on Fedora (no repo package exists yet)

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.1.1-1
- hypr-de-setup bootstraps rendered stylesheets from templates (pre-lmtt-patch safety)

* Tue Aug 04 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.1.0-1
- Initial package: DE extracted from personal dotfiles
