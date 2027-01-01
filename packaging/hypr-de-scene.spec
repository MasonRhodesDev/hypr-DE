Name:           hypr-de-scene
Version:        0.2.42
Release:        1%{?dist}
Summary:        Hyprland plugin that keeps the boot scene on screen from a session's first frame

License:        MIT
URL:            https://github.com/MasonRhodesDev/hypr-DE
Source0:        %{url}/archive/v%{version}/hypr-DE-%{version}.tar.gz

BuildRequires:  cmake
BuildRequires:  gcc-c++
BuildRequires:  hyprland-devel
BuildRequires:  pkgconfig(cairo)
BuildRequires:  pkgconfig(glesv2)
BuildRequires:  pkgconfig(libdrm)
BuildRequires:  pkgconfig(pixman-1)
BuildRequires:  bubblewrap

Requires:       hyprland
Recommends:     desktop-boot

%description
Draws the boot scene's ground and logo into every output from Hyprland's
first commit and keeps them there until the session's components have
mapped the layers they declared through hyprctl scene, then fades every
output together. It lets go after five seconds at most, at once on a
session lock, and on hyprctl scene release. The package ships the user
units that make waybar and swaybg declare their layers and that tell the
scene when the session's components have started. Opt in by adding
  hl.plugin.load("%{_prefix}/lib/hypr-de/hypr-de-scene.so")
to ~/.config/hypr/local.lua. Without desktop-boot's scene files the plugin
stays idle. It works only in the Hyprland build it was compiled against.
After a Hyprland upgrade it loads idle, with nothing on screen, until this
package is rebuilt, and the journal tag hypr-de-scene says so. Hyprland
loads a small loader that needs nothing from Hyprland, and the loader opens
the plugin itself, so an upgrade that removes a symbol the plugin needs
also leaves it idle rather than failing the load.

%prep
%autosetup -n hypr-DE-%{version}

%build
%cmake -S plugins/hypr-de-scene
%cmake_build

%check
export HYPR_DE_ALLOW_UNSEALED=1
./tests/scene-geometry.sh
./tests/scene-readiness.sh
./tests/scene-plugin-build.sh

%install
%cmake_install

%files
%license LICENSE
%dir %{_prefix}/lib/hypr-de
%{_prefix}/lib/hypr-de/hypr-de-scene.so
%{_prefix}/lib/hypr-de/hypr-de-scene-impl.so
%{_prefix}/lib/systemd/user/hypr-de-scene-ready.service
%dir %{_prefix}/lib/systemd/user/graphical-session.target.d
%{_prefix}/lib/systemd/user/graphical-session.target.d/hypr-de-scene.conf
%dir %{_prefix}/lib/systemd/user/swaybg.service.d
%{_prefix}/lib/systemd/user/swaybg.service.d/hypr-de-scene.conf
%dir %{_prefix}/lib/systemd/user/waybar.service.d
%{_prefix}/lib/systemd/user/waybar.service.d/hypr-de-scene.conf

%changelog
* Fri Jan 01 2027 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.42-1
- Same version as hypr-de. The plugin has not changed.

* Wed Dec 30 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.41-1
- Same version as hypr-de. The plugin has not changed.

* Wed Dec 30 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.40-1
- The boot scene is drawn into Hyprland's first frames and lifts when the
  layers the session declares, such as the bar, are on screen.
- A loader checks the plugin first, so a renamed Hyprland symbol skips the
  scene without a notification.
- A mouse button, touch or pen press that the scene took keeps its release
  after the fade.

* Thu Nov 19 2026 Mason Rhodes <mrhodesdev@gmail.com> - 0.2.39-1
- Initial package
