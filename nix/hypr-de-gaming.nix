{
  lib,
  stdenvNoCC,
  bash,
  coreutils,
  file,
  python3,
}:
stdenvNoCC.mkDerivation {
  pname = "hypr-de-gaming";
  version = import ./version.nix;

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../LICENSE
      ../dist/gaming
      ../packaging
    ];
  };

  strictDeps = true;
  nativeBuildInputs = [ file ];
  buildInputs = [
    bash
    (python3.withPackages (ps: [ ps.evdev ]))
  ];

  buildPhase = ''
    runHook preBuild
    cp -r dist staged
    LIBEXECDIR=$out/libexec/hypr-de bash packaging/substitute.sh staged
    substituteInPlace staged/gaming/{bp-game-focus.py,steam-clean-shutdown.sh} \
      --replace-fail '/usr/bin/steam -shutdown' 'steam -shutdown'
    substituteInPlace staged/gaming/steam-clean-shutdown.service \
      --replace-fail /usr/bin/true ${coreutils}/bin/true
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    BINDIR=/bin DATADIR=/share/hypr-de LIBEXECDIR=/libexec/hypr-de UNITDIR=/lib/systemd/user \
      PRESETDIR=/lib/systemd/user-preset ENVGENDIR=/lib/environment.d \
      bash packaging/install.sh staged $out gaming
    install -Dm644 LICENSE -t $out/share/licenses/hypr-de-gaming
    runHook postInstall
  '';

  meta = {
    description = "Gaming additions for hypr-DE (game workspace routing, Steam session hygiene)";
    homepage = "https://github.com/MasonRhodesDev/hypr-DE";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
