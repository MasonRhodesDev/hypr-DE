{
  lib,
  pkgs,
  stdenvNoCC,
  bash,
  coreutils,
  file,
  findutils,
  gawk,
  gnugrep,
  gnused,
  gobject-introspection,
  gtk4,
  hypridle,
  jq,
  libadwaita,
  libnotify,
  procps,
  python3,
  swaybg,
  swaynotificationcenter,
  systemd,
  udiskie,
  util-linux,
  waybar,
  wrapGAppsHook4,
  xdg-desktop-portal-hyprland,
  systemDirs ? [
    "/run/wrappers/bin"
    "/run/current-system/sw/bin"
    "/usr/local/bin"
    "/usr/bin"
    "/bin"
  ],
  waybarCffi ? "/run/current-system/sw/lib/waybar/workspace_buttons.so",
  scenePlugin ? "/run/current-system/sw/lib/hypr-de/hypr-de-scene.so",
}:
let
  pinnedPath = lib.concatStringsSep ":" (
    systemDirs
    ++ [
      (lib.makeBinPath [
        coreutils
        findutils
        gawk
        gnugrep
        gnused
        jq
        libnotify
        procps
        systemd
        util-linux
      ])
    ]
  );
  inSystemDirs = program: map (dir: "${dir}/${program}") systemDirs;
  candidates =
    program: package:
    lib.concatStringsSep " " (inSystemDirs program ++ [ "${package}/bin/${program}" ]);
  python = python3.withPackages (ps: [ ps.pygobject3 ]);
  sections = lib.importTOML ../deps.toml;
  packagesOf = map (name: lib.getAttrFromPath (lib.splitString "." name) pkgs);
in
stdenvNoCC.mkDerivation {
  pname = "hypr-de";
  version = import ./version.nix;

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../LICENSE
      ../dist
      ../packaging
    ];
  };

  strictDeps = true;
  nativeBuildInputs = [
    file
    gobject-introspection
    wrapGAppsHook4
  ];
  buildInputs = [
    bash
    gtk4
    libadwaita
    python
  ];
  dontWrapGApps = true;

  buildPhase = ''
    runHook preBuild
    cp -r dist staged
    BINDIR=$out/bin DATADIR=$out/share/hypr-de LIBEXECDIR=$out/libexec/hypr-de \
      WAYBAR_CFFI=${waybarCffi} SCENE_PLUGIN=${scenePlugin} \
      bash packaging/substitute.sh staged

    cd staged
    substituteInPlace libexec/{blank-guard,dpms-off-if-locked,dpms-on,idle-suspend,lock-cmd,no-keep-awake,session-locked}.sh \
      libexec/{hypr-de-waitenv,hypridle-launch} \
      --replace-fail 'PATH=/usr/local/bin:/usr/bin:/bin; export PATH' 'PATH=${pinnedPath}; export PATH'
    substituteInPlace libexec/hypr-de-lock-listener \
      --replace-fail '"/usr/local/bin:/usr/bin:/bin"' '"${pinnedPath}"'
    substituteInPlace libexec/waybar-updates-check \
      --replace-fail '/usr/local/bin /usr/bin /bin' '${lib.concatStringsSep " " systemDirs}'
    substituteInPlace libexec/hypridle-launch \
      --replace-fail "/usr/local/bin/hypridle $out/bin/hypridle" '${candidates "hypridle" hypridle}'
    substituteInPlace libexec/share-picker-cached \
      --replace-fail '"/usr/local/bin/hyprland-share-picker /usr/bin/hyprland-share-picker"' \
        '"${candidates "hyprland-share-picker" xdg-desktop-portal-hyprland}"' \
      --replace-fail '"/usr/bin/busctl /usr/local/bin/busctl"' '"${candidates "busctl" systemd}"' \
      --replace-fail '" /usr/bin/hyprland-share-picker)' '" ${xdg-desktop-portal-hyprland}/bin/hyprland-share-picker)' \
      --replace-fail '" /usr/bin/busctl)' '" ${systemd}/bin/busctl)'
    substituteInPlace libexec/hyprctl-reload-wrapper.sh --replace-fail /usr/bin/hyprctl hyprctl
    substituteInPlace libexec/swaybg-launch --replace-fail /usr/bin/swaybg ${lib.getExe swaybg}
    substituteInPlace swaync/config.json \
      --replace-fail /etc/xdg/swaync ${swaynotificationcenter}/etc/xdg/swaync
    substituteInPlace systemd/user/swaync.service.d/hypr-de.conf \
      --replace-fail /usr/bin/swaync ${swaynotificationcenter}/bin/swaync
    substituteInPlace systemd/user/waybar.service.d/hypr-de.conf \
      --replace-fail /usr/bin/waybar ${lib.getExe waybar}
    substituteInPlace systemd/user/udiskie.service \
      --replace-fail /usr/bin/udiskie ${lib.getExe' udiskie "udiskie"}
    substituteInPlace systemd/user/waybar-{reload,watchdog}.service \
      --replace-fail /bin/sleep ${coreutils}/bin/sleep
    substituteInPlace systemd/user/waybar-reload.service \
      --replace-fail /usr/bin/systemctl ${systemd}/bin/systemctl

    substituteInPlace libexec/lock-cmd.sh \
      --replace-fail "printf '%s\n' \$names | cut" "printf '%s\n' \$names \$(printf '.%s-wrapped ' \$names) | cut" \
      --replace-fail '[ "$comm" = vigil-lock ] || return 1' \
        'case $comm in vigil-lock|.vigil-lock-wra) ;; *) return 1 ;; esac' \
      --replace-fail '[ "$candidate_comm" = Hyprland ] || continue' \
        'case $candidate_comm in Hyprland|.Hyprland-wrapp) ;; *) continue ;; esac'
    substituteInPlace libexec/waybar-refresh.sh \
      --replace-fail 'pgrep -x "waybar"' "pgrep -x '[.]?waybar(-wrapped)?'" \
      --replace-fail 'pkill -x "waybar"' "pkill -x '[.]?waybar(-wrapped)?'"
    substituteInPlace libexec/waybar-watchdog.sh \
      --replace-fail 'pgrep -x waybar' "pgrep -x '[.]?waybar(-wrapped)?'"
    substituteInPlace lmtt/modules/hypr-de-swaync.toml \
      --replace-fail 'pgrep -x swaync' "pgrep -x '[.]?swaync(-wrapped)?'"
    substituteInPlace libexec/no-keep-awake.sh \
      --replace-fail 'pgrep -x gamescope' "pgrep -x '[.]?gamescope(-wrap)?'"
    substituteInPlace libexec/hypr-de-reload-sessions \
      --replace-fail '-x Hyprland' "-x '[.]?Hyprland(-wrapp)?'"

    substituteInPlace uwsm/env-hyprland \
      --replace-fail '_gpu_sel=/usr/bin/hyprstate' \
        'for _gpu_sel in ${toString (inSystemDirs "hyprstate")}; do [ -x "$_gpu_sel" ] && break; done'
    substituteInPlace bin/hypr-de-setup \
      --replace-fail '[ -d /usr/share/icons/Papirus ]' \
        '{ [ -d /run/current-system/sw/share/icons/Papirus ] || [ -d /usr/share/icons/Papirus ]; }' \
      --replace-fail 'cp "$DATADIR/hypr/xdph.conf"' 'install -m644 "$DATADIR/hypr/xdph.conf"' \
      --replace-fail 'if command -v gsettings' \
        'sed -i "s|/nix/store/[^ ]*/libexec/hypr-de/share-picker-cached|@libexec@/share-picker-cached|" "$CONFIG/hypr/xdph.conf"

    if command -v gsettings' \
      --replace-fail @libexec@ "$out/libexec/hypr-de"
    substituteInPlace bin/hypr-de-snip --replace-fail '        cp "' '        install -m644 "'
    cd ..
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    BINDIR=/bin DATADIR=/share/hypr-de LIBEXECDIR=/libexec/hypr-de NVIMSITE=/share/nvim/site \
      UNITDIR=/lib/systemd/user PRESETDIR=/lib/systemd/user-preset ENVGENDIR=/lib/environment.d \
      MANDIR=/share/man \
      bash packaging/install.sh staged $out main
    install -Dm644 staged/lmtt/modules/*.toml -t $out/share/lmtt/modules
    install -Dm644 LICENSE -t $out/share/licenses/hypr-de
    runHook postInstall
  '';

  preFixup = ''
    wrapGApp $out/bin/hypr-de-help
  '';

  passthru = {
    runtimeDeps = packagesOf (
      lib.concatMap (section: section.nix or [ ]) (lib.attrValues (removeAttrs sections [ "fonts" ]))
    );
    fonts = packagesOf sections.fonts.nix;
  };

  meta = {
    description = "Alpha Hyprland configuration set with waybar, swaync, fuzzel and Material You theming";
    homepage = "https://github.com/MasonRhodesDev/hypr-DE";
    license = lib.licenses.mit;
    mainProgram = "hypr-de-setup";
    platforms = lib.platforms.linux;
  };
}
