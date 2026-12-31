builtins.head (builtins.match ".*\npkgver=([0-9.]+)\n.*" (builtins.readFile ../packaging/PKGBUILD))
