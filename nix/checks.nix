{
  lib,
  bash,
  binutils,
  bubblewrap,
  buildEnv,
  cmake,
  coreutils,
  dash,
  dbus,
  diffutils,
  file,
  findutils,
  foot,
  gawk,
  gnugrep,
  gnumake,
  gnupg,
  gnused,
  hypr-de,
  hypr-de-gaming,
  hypr-de-scene,
  hyprland,
  jq,
  nixfmt,
  pkg-config,
  pkg-config-unwrapped,
  procps,
  python3,
  runCommand,
  runCommandWith,
  stdenv,
  systemd,
  util-linux,
}:
let
  repository = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../LICENSE
      ../deps.toml
      ../dist
      ../get-hypr-de.sh
      ../packaging
      ../plugins
      ../tests
    ];
  };

  baseTools = [
    bash
    bubblewrap
    coreutils
    dash
    dbus
    diffutils
    file
    findutils
    foot
    gawk
    gnugrep
    gnupg
    gnused
    jq
    procps
    (python3.withPackages (ps: [ ps.pygobject3 ]))
    systemd
    util-linux
  ];

  suite =
    {
      name,
      tests,
      stdenv,
      tools ? [ ],
      nativeBuildInputs ? [ ],
      buildInputs ? [ ],
      prepare ? "",
    }:
    let
      usr = buildEnv {
        name = "hypr-de-test-usr";
        paths = [ stdenv.cc ] ++ baseTools ++ tools;
        pathsToLink = [
          "/bin"
          "/share/dbus-1"
        ];
        ignoreCollisions = true;
      };
    in
    runCommandWith
      {
        name = "hypr-de-${name}";
        inherit stdenv;
        derivationArgs = {
          nativeBuildInputs = [ bubblewrap ] ++ nativeBuildInputs;
          inherit buildInputs;
        };
      }
      ''
        set -o pipefail
        mkdir -p etc/systemd local/bin
        ln -s ${systemd}/example/systemd/user etc/systemd/user
        echo 'root:x:0:0::/root:/bin/sh' >etc/passwd
        echo "nixbld:x:$(id -u):$(id -g)::/build:/bin/sh" >>etc/passwd
        echo "nixbld:x:$(id -g):" >etc/group
        ${prepare}
        cp -r ${repository} repository
        chmod -R u+w repository
        bwrap --unshare-user --die-with-parent \
          --ro-bind /nix/store /nix/store --dev /dev --proc /proc \
          --tmpfs /run --tmpfs /tmp --dir /var \
          --ro-bind etc /etc --dir /usr --ro-bind ${usr}/bin /usr/bin --ro-bind ${usr}/share /usr/share \
          --ro-bind local /usr/local --symlink usr/bin /bin \
          --bind "$PWD" "$PWD" --chdir "$PWD/repository" \
          --clearenv --setenv PATH /usr/bin \
          tests/run ${lib.concatMapStringsSep " " (test: "tests/${test}.sh") tests} 2>&1 | tee log
        if grep -E '^skip|; skipping\)|running unsealed' log; then
          echo "a test was skipped or ran without its sandbox" >&2
          exit 1
        fi
        cp log $out
      '';
in
{
  tests = suite {
    name = "tests";
    inherit stdenv;
    tests = [
      "blank-guard"
      "command-construction"
      "env-guard"
      "hypridle-override"
      "installer-trust"
      "lock-idle-warning"
      "lock-listener"
      "lock-policy"
      "media-stream"
      "pam-rewrite"
      "power-menu-exit"
      "privacy-privilege"
      "runtime-paths"
      "scene-geometry"
      "scene-plugin-path"
      "scene-readiness"
      "sealed-runner"
      "session-env"
      "share-consent"
      "steam-launch-options"
      "user-config-safety"
      "waitenv"
      "wallpaper-source"
      "wallpaper-sync"
      "waybar-cffi-path"
    ];
  };

  scene-tests = suite {
    name = "scene-tests";
    inherit (hyprland) stdenv;
    tests = [
      "scene-plugin-build"
      "scene-plugin-foreign"
    ];
    tools = [
      binutils
      cmake
      gnumake
      hyprland.stdenv.cc.libc_bin
    ];
    nativeBuildInputs = [ pkg-config ];
    buildInputs = [ hyprland ] ++ hyprland.buildInputs;
    prepare = ''
      export -p | grep -E '^declare -x (NIX_|PKG_CONFIG_PATH=)' >local/build-environment
      for tool in ${lib.getExe pkg-config-unwrapped} ${hyprland.stdenv.cc}/bin/c++; do
        printf '#!/bin/bash\n. /usr/local/build-environment\nexec %s "$@"\n' "$tool" >"local/bin/''${tool##*/}"
        chmod +x "local/bin/''${tool##*/}"
      done
      ln -s ${hyprland}/bin/.Hyprland-wrapped local/bin/Hyprland
    '';
  };

  installed =
    runCommand "hypr-de-installed"
      {
        nativeBuildInputs = [
          procps
        ];
      }
      ''
        lock_cmd=${hypr-de}/libexec/hypr-de/lock-cmd.sh
        {
          grep -E "^(LOCKERS|FALLBACKS)=" $lock_cmd
          sed -n '/^locker_names() {/,/^}/p' $lock_cmd
        } >names.sh
        . ./names.sh
        for locker in swaylock .swaylock-wrapped .vigil-lock-wrapped; do
          cp ${lib.getExe bash} $locker
          ./$locker -c 'while :; do sleep 1; done' &
          sleep 0.5
          pgrep -x "$(locker_names)" | grep -qx $! || {
            echo "lock-cmd.sh does not see a running $locker" >&2
            exit 1
          }
          kill $!
        done

        find ${hypr-de}/{bin,libexec} ${hypr-de-gaming}/{bin,libexec} -type f -executable | while read -r script; do
          interpreter=$(sed -n '1s/^#! *\([^ ]*\).*/\1/p' "$script")
          case $interpreter in
            "") ;;
            /nix/store/*) [ -x "$interpreter" ] ;;
            *) false ;;
          esac || {
            echo "$script runs with $interpreter, which NixOS does not have" >&2
            exit 1
          }
        done

        timeout 30 ${hypr-de}/bin/hypr-de-help >help.log 2>&1 || true
        cat help.log
        if grep notify-send help.log; then
          echo "hypr-de-help cannot load GTK and fell back to a notification" >&2
          exit 1
        fi
        ${hypr-de}/bin/hypr-de-theme list | grep gradient
        listener_python=$(sed -n '1s/^#!//p' ${hypr-de}/libexec/hypr-de/hypr-de-lock-listener)
        $listener_python -c 'from gi.repository import Gio, GLib'

        units=(${hypr-de}/lib/systemd/user/*.{service,path} ${hypr-de-gaming}/lib/systemd/user/*.service ${hypr-de-scene}/lib/systemd/user/*.service)
        sed -n 's/^Exec[A-Za-z]*=[-+!@:]*\(\/[^ ]*\).*/\1/p' "''${units[@]}" \
          ${hypr-de}/lib/systemd/user/*.d/*.conf ${hypr-de-scene}/lib/systemd/user/*.d/*.conf | sort -u |
          while read -r program; do
            [ -x "$program" ] || {
              echo "a unit runs $program, which does not exist" >&2
              exit 1
            }
          done
        touch $out
      '';

  packaging = runCommand "hypr-de-packaging" { nativeBuildInputs = [ python3 ]; } ''
    cp -r ${repository} repository
    chmod -R u+w repository
    patchShebangs repository/packaging
    repository/packaging/gen-deps.sh check
    repository/packaging/check-units.sh
    touch $out
  '';

  format = runCommand "hypr-de-format" { nativeBuildInputs = [ nixfmt ]; } ''
    nixfmt --check ${../flake.nix} ${../nix}/*.nix
    touch $out
  '';
}
