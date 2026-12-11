# modules/eac.nix
#
# EAC boot path for a Lanzaboote system. UNTESTED: written from the Nyx README and the
# CachyOS wiki without a Nix toolchain, so run `nix flake check` / a build before trusting it.
#
# What it does:
#   * specialisation.eac   -> evaluates the CachyOS-signed kernel + a NixOS initrd for it
#   * eac-install          -> copies the CachyOS-signed systemd-boot, the signed kernel and that
#                             initrd to <ESP>/EFI/cachyos-eac/ and writes
#                             <ESP>/loader/entries/cachyos-eac.conf; creates a firmware entry
#                             "CachyOS EAC" (boot order untouched)
#   * eac-boot             -> sets BootNext to that entry for one reboot
#
# What it deliberately does NOT do:
#   * no chaotic.cachyos-eac.enable, no systemd.package override -> stock systemd, no local
#     systemd rebuild
#   * never touches Lanzaboote's files (EFI/systemd, EFI/BOOT, EFI/nixos, EFI/Linux)
#   * never signs anything: the CachyOS signatures must stay exactly as shipped
{ config, lib, pkgs, inputs, ... }:

let

  temp-egs = import inputs.nvidiapkgs-nixos-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config.allowUnfree = true;
  };

  esp = config.boot.loader.efi.efiSysMountPoint;

  # true: eac-install makes the EAC entry the default (loader.conf `default` + firmware boot
  # order, so the CachyOS-signed loader runs first). false: undo the loader.conf half.
  makeDefault = true;

  # Provided by the Nyx overlay (chaotic.nixosModules.default).
  signedLoader = "${pkgs.systemd-boot-cachyos-signed}/systemd-bootx64.efi.signed";

  eacInstall = pkgs.writeShellApplication {
    name = "eac-install";
    runtimeInputs = with pkgs; [ coreutils util-linux efibootmgr gnugrep gawk gnused config.nix.package ];
    text = ''
      esp=${esp}
      # Reads the newest generation's specialisation at runtime, so this script never
      # references the specialisation's store paths (no evaluation cycle).
      spec="''${1:-/nix/var/nix/profiles/system}/specialisation/eac"
      dest="$esp/EFI/cachyos-eac"

      [ -d "$spec" ] || { echo "no 'eac' specialisation in the newest generation; rebuild first" >&2; exit 1; }
      mountpoint -q "$esp" || { echo "$esp is not mounted" >&2; exit 1; }

      toplevel=$(readlink -f "$spec")

      # The entry's init= points into /nix/store. Pin that generation so nix.gc
      # (--delete-older-than 7d) can't remove it if you go a while without re-running this.
      nix-store --realise --add-root /nix/var/nix/gcroots/cachyos-eac "$toplevel" > /dev/null

      install -Dm644 ${signedLoader} "$dest/systemd-bootx64.efi"
      install -Dm644 "$spec/kernel"  "$dest/vmlinuz"   # unmodified, CachyOS-signed bzImage
      install -Dm644 "$spec/initrd"  "$dest/initrd"    # built by NixOS for that kernel

      install -d "$esp/loader/entries"
      cat > "$esp/loader/entries/cachyos-eac.conf" <<EOF
      title   CachyOS (EAC)
      linux   /EFI/cachyos-eac/vmlinuz
      initrd  /EFI/cachyos-eac/initrd
      options init=$toplevel/init $(cat "$spec/kernel-params")
      EOF

      if ! efibootmgr | grep -q 'CachyOS EAC'; then
        src=$(findmnt -no SOURCE "$esp")
        disk=/dev/$(lsblk -no PKNAME "$src")
        part=$(cat "/sys/class/block/$(basename "$src")/partition")
        efibootmgr --create-only --disk "$disk" --part "$part" \
          --label "CachyOS EAC" --loader '\EFI\cachyos-eac\systemd-bootx64.efi'
      fi

      ${lib.optionalString makeDefault ''
        # EAC as the default needs both halves: the firmware must try the CachyOS-signed
        # loader first, and loader.conf (shared with Lanzaboote's loader) must select the EAC
        # entry. Lanzaboote's hook runs before this, so a rewritten loader.conf is re-patched.
        conf="$esp/loader/loader.conf"
        touch "$conf"
        sed -i '/^default[[:space:]]/d' "$conf"
        if [ -s "$conf" ] && [ -n "$(tail -c1 "$conf")" ]; then echo >> "$conf"; fi
        echo "default cachyos-eac.conf" >> "$conf"

        num=$(efibootmgr | awk '/CachyOS EAC/ { print substr($1, 5, 4) }')
        order=$(efibootmgr | awk '/^BootOrder:/ { print $2 }')
        if [ "''${order%%,*}" != "$num" ]; then
          rest=$(printf '%s' "$order" | tr ',' '\n' | grep -vx "$num" | paste -sd, - || true)
          efibootmgr --bootorder "$num''${rest:+,$rest}" > /dev/null
        fi
      ''}
      ${lib.optionalString (!makeDefault) ''
        sed -i '/^default[[:space:]]\+cachyos-eac\.conf/d' "$esp/loader/loader.conf" 2>/dev/null || true
      ''}

      echo "Installed. Next: sudo eac-boot && reboot"
    '';
  };

  eacBoot = pkgs.writeShellApplication {
    name = "eac-boot";
    runtimeInputs = with pkgs; [ efibootmgr gawk systemd ];
    text = ''
      num=$(efibootmgr | awk '/CachyOS EAC/ { print substr($1, 5, 4) }')
      [ -n "$num" ] || { echo "no 'CachyOS EAC' firmware entry; run eac-install" >&2; exit 1; }
      efibootmgr --bootnext "$num" > /dev/null
      bootctl set-oneshot cachyos-eac.conf || echo "(if no menu shows, hold Space and pick CachyOS (EAC))"
      echo "Next boot goes to CachyOS EAC. Reboot when ready."
    '';
  };

  # Lanzaboote's install hook first, then eac-install for the same generation. An eac-install
  # failure only warns: it must never make `nixos-rebuild` or the Lanzaboote install fail.
  installBootLoaderWithEac = pkgs.writeShellScript "install-boot-loader-with-eac" ''
    set -eu
    ${config.boot.loader.external.installHook} "$@"
    ${eacInstall}/bin/eac-install "$@" \
      || echo "warning: eac-install failed; the EAC boot entry was not updated" >&2
  '';

  # sbctl expects DER certificates in keys/custom/db for `enroll-keys --custom`;
  # CachyOS ships the CA as PEM.
  cachyosEacCa = pkgs.runCommand "cachyos-eac-ca.der"
    { nativeBuildInputs = [ pkgs.openssl ]; }
    ''
      openssl x509 -in ${pkgs.systemd-boot-cachyos-signed.certificate} -outform DER -out $out
    '';

  # Epic's service binary is a generic-Linux ELF; it runs through nix-ld.
  eacServiceLibs = with pkgs; [ systemd stdenv.cc.cc.lib ];
in
{
  systemd.tmpfiles.rules = [
    # Stage the CachyOS EAC CA where `sbctl enroll-keys --custom` picks it up
    # (sbctl skips symlinks, hence a copy).
    "d /var/lib/sbctl 0700 root root -"
    "d /var/lib/sbctl/keys 0700 root root -"
    "d /var/lib/sbctl/keys/custom/db 0700 root root -"
    "C+ /var/lib/sbctl/keys/custom/db/cachyos-eac-ca.der - - - - ${cachyosEacCa}"

    # Epic's installer copies its self-updating service binary here...
    "d /usr/local/bin 0755 root root -"
    # ...and writes its units plus a sockets.target drop-in here, failing if the
    # directory is missing. NixOS ignores /usr/lib/systemd/system; the units
    # below are the ones that actually run.
    "d /usr/lib/systemd/system/sockets.target.d 0755 root root -"
  ];

  security.polkit.enablePkexecWrapper = true;

  programs.nix-ld = {
    enable = true;
    libraries = eacServiceLibs;
  };

  systemd.sockets.easyanticheat_eos = {
    description = "Easy Anti-Cheat (Epic Online Services) - starts the anti-cheat service when a protected game launches";
    documentation = [ "https://easy.ac" ];
    wantedBy = [ "sockets.target" ];
    socketConfig.ListenSequentialPacket = "@easyanticheat_eos";
  };
  systemd.services.easyanticheat_eos = {
    description = "Easy Anti-Cheat (Epic Online Services)";
    documentation = [ "https://easy.ac" ];
    requires = [ "easyanticheat_eos.socket" ];
    startLimitIntervalSec = 10;
    startLimitBurst = 20;
    unitConfig.ConditionPathExists = "/usr/local/bin/easyanticheat_eos";
    environment = {
      EAC_MODE_SERVICE = "1";
      NIX_LD = "/run/current-system/sw/share/nix-ld/lib/ld.so";
      NIX_LD_LIBRARY_PATH = lib.makeLibraryPath eacServiceLibs;
    };
    serviceConfig = {
      ExecStart = "/usr/local/bin/easyanticheat_eos";
      Type = "notify";
      NotifyAccess = "main";
      NonBlocking = true;
      TimeoutStartSec = 10;
    };
  };

  # Assumes Lanzaboote registers itself through boot.loader.external (that is what the wrapper
  # reads). If this assertion fires, it doesn't, and the wrapper below must not be used.
  assertions = [{
    assertion = config.boot.loader.external.enable;
    message = "eac.nix: automatic EAC entry updates need Lanzaboote to use boot.loader.external";
  }];
 
  # Runs on `nixos-rebuild boot` and `switch` (not `test`). Replaces the final install step
  # only; Lanzaboote's own hook still runs, first.
  system.build.installBootLoader =
    lib.mkIf config.boot.loader.external.enable (lib.mkForce installBootLoaderWithEac);

  specialisation.eac.configuration = {
    # Must be used as shipped: the signature on the bzImage is the whole point.
    boot.kernelPackages = lib.mkForce pkgs.linuxPackages_cachyos-eac-bin;

    # EAC v2 reads the measured command line. Verify against `eac-status` / the CachyOS wiki.
    boot.kernelParams = [
      "lockdown=integrity"
      "lsm=landlock,lockdown,yama,integrity,bpf"
      "iommu.passthrough=0"
      "intel_iommu=on"
      "amd_iommu=on"
      "module.sig_enforce=1"
      "sysctl.kernel.kexec_load_disabled=1"
    ];
    boot.kernel.sysctl."kernel.kexec_load_disabled" = 1;

    # The signed kernel refuses unsigned out-of-tree modules. If you use NVIDIA, use the
    # signed-module setup from the Nyx README here instead of your usual driver config.
    hardware.nvidia.branch = "stable";
    hardware.nvidia.open = true;
    # hardware.nvidia.package = lib.mkForce config.boot.kernelPackages.nvidiaPackages.stable;
  };

  environment.systemPackages = [ eacInstall eacBoot temp-egs.pkgs.epic-games-launcher ];
}
