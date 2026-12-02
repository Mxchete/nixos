{ config, lib, pkgs, inputs, ... }:

{
  # Makes kde better according to <github link>
  nixpkgs.overlays = lib.singleton (final: prev: {
    kdePackages = prev.kdePackages // {
      wallpaper-engine-plugin-new = prev.kdePackages.wallpaper-engine-plugin.overrideAttrs (old: {
        version = "0.5.4-unstable-2025-12-14-dirty";
        src = prev.fetchFromGitHub {
          owner = "catsout";
          repo = "wallpaper-engine-kde-plugin";
          rev = "f1b86e1ca7982b5b9f47d21ac2cb5c2adfb45902";
          hash = "sha256-otdfGa63w1TfMhYFBauJvxV90OqLqJSEvWB2j0W0E5g=";
          fetchSubmodules = true;
        };
        patches = [ 
          # ./kde-patches/cmake_update.patch
          ./kde-patches/wallpaper_engine.patch
        ];
      });
      plasma-workspace = let

        # the package we want to override
        basePkg = prev.kdePackages.plasma-workspace;

        # a helper package that merges all the XDG_DATA_DIRS into a single directory
        xdgdataPkg = pkgs.stdenv.mkDerivation {
          name = "${basePkg.name}-xdgdata";
          buildInputs = [ basePkg ];
          dontUnpack = true;
          dontFixup = true;
          dontWrapQtApps = true;
          installPhase = ''
            mkdir -p $out/share
            ( IFS=:
              for DIR in $XDG_DATA_DIRS; do
                if [[ -d "$DIR" ]]; then
                  cp -r $DIR/. $out/share/
                  chmod -R u+w $out/share
                fi
              done
            )
          '';
        };

        # undo the XDG_DATA_DIRS injection that is usually done in the qt wrapper
        # script and instead inject the path of the above helper package
        derivedPkg = basePkg.overrideAttrs {
          preFixup = ''
            for index in "''${!qtWrapperArgs[@]}"; do
              if [[ ''${qtWrapperArgs[$((index+0))]} == "--prefix" ]] && [[ ''${qtWrapperArgs[$((index+1))]} == "XDG_DATA_DIRS" ]]; then
                unset -v "qtWrapperArgs[$((index+0))]"
                unset -v "qtWrapperArgs[$((index+1))]"
                unset -v "qtWrapperArgs[$((index+2))]"
                unset -v "qtWrapperArgs[$((index+3))]"
              fi
            done
            qtWrapperArgs=("''${qtWrapperArgs[@]}")
            qtWrapperArgs+=(--prefix XDG_DATA_DIRS : "${xdgdataPkg}/share")
            qtWrapperArgs+=(--prefix XDG_DATA_DIRS : "$out/share")
          '';
        };

      in derivedPkg;
    };
  });
  imports = [
    ../packages/wallpaper-engine-kde-plugin
  ];
  nixos.pkgs = {
    wallpaper-engine-kde-plugin.enable = true;
  };
  services.desktopManager.plasma6.enable = true;
  services.desktopManager.plasma6.enableQt5Integration = true;
  services.displayManager.defaultSession = "plasma";
  programs.ssh.askPassword = lib.mkForce "${pkgs.kdePackages.ksshaskpass}/bin/ksshaskpass";
  programs.kdeconnect.enable = true;
  environment.variables.XDG_RUNTIME_DIR = "/run/user/$UID"; # set the runtime directory
  environment.variables.POWERDEVIL_NO_DDCUTIL = "1";
  environment.variables.KWIN_USE_OVERLAYS = "1";
  environment.variables.QT_WAYLAND_HARDWARE_INTEGRATION = "linux-dmabuf-unstable-v1";
  environment.variables.GTK_IM_MODULE = lib.mkForce null;
  environment.variables.QT_IM_MODULE = lib.mkForce null;
  environment.systemPackages = with pkgs; [
    (pkgs.kara.overrideAttrs (finalAttrs: prevAttrs: {
      version = "64a843c";
      src = pkgs.fetchFromGitHub {
        owner = "dhruv8sh";
        repo = "kara";
        rev = "64a843c";
        hash = "sha256-UZ3D4FtDuF4wT2EmnbioyHu19wVNYl0mQNZly5b4Mik=";
      };
    }))
    kdePackages.qtbase
    # Update rounded corners
    (kde-rounded-corners.overrideAttrs (finalAttrs: prevAttrs: {
      version = "0.11.0";
      src = pkgs.fetchFromGitHub {
        owner = "matinlotfali";
        repo = "KDE-Rounded-Corners";
        rev = "66d7ce91a4f26062bba91bc7274ba85b6211391f";
        hash = "sha256-rdVXukBh7doyuZaFGVQghwKqkWGtuLOXxJgvZbZG0hQ=";
      };
    }))
    kdePackages.accounts-qt
    kdePackages.calendarsupport
    kdePackages.flatpak-kcm
    kdePackages.kdepim-runtime
    kdePackages.kdepim-addons
    kdePackages.akonadi
    kdePackages.kaccounts-integration
    kdePackages.kaccounts-providers
    kdePackages.kio
    kdePackages.kio-gdrive
    kdePackages.kio-fuse
    kdePackages.kio-extras
    kdePackages.dynamic-workspaces
    kdePackages.qtmultimedia
    kdePackages.kzones
    kdePackages.krfb
    kdePackages.krdc
    kdePackages.layer-shell-qt
    kdePackages.qtwebsockets
    kdePackages.qt5compat
    kdePackages.qtpositioning
    kdePackages.qtstyleplugin-kvantum
    kdiff3
    glava
    papirus-icon-theme
    darkly
    klassy
    # Update Forceblur
    inputs.kwin-effects-glass.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.kwin-effects-better-blur-dx.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];
  environment.plasma6.excludePackages = with pkgs.kdePackages; [
    baloo
  ];
}

