{
  lib,
  cmake,
  hyprland,
  hyprlandPlugins,
}:
hyprlandPlugins.mkHyprlandPlugin {
  pluginName = "hypr-de-scene";
  version = import ./version.nix;

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../LICENSE
      ../plugins
    ];
  };

  nativeBuildInputs = [ cmake ];
  cmakeDir = "../plugins/hypr-de-scene";

  postInstall = ''
    find $out/lib/systemd -type f -exec grep -l /usr/bin/hyprctl {} + | while read -r unit; do
      substituteInPlace "$unit" --replace-fail /usr/bin/hyprctl ${hyprland}/bin/hyprctl
    done
    install -Dm644 ../LICENSE -t $out/share/licenses/hypr-de-scene
  '';

  meta = {
    description = "Hyprland plugin that keeps the boot scene on screen from a session's first frame";
    homepage = "https://github.com/MasonRhodesDev/hypr-DE";
    license = lib.licenses.mit;
  };
}
