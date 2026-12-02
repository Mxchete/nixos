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
{ config, lib, pkgs, ... }:

let
  esp = config.boot.loader.efi.efiSysMountPoint;

  # Provided by the Nyx overlay (chaotic.nixosModules.default).
  signedLoader = "${pkgs.systemd-boot-cachyos-signed}/systemd-bootx64.efi.signed";

  eacInstall = pkgs.writeShellApplication {
    name = "eac-install";
    runtimeInputs = with pkgs; [ coreutils util-linux efibootmgr gnugrep config.nix.package ];
    text = ''
      esp=${esp}
      # Reads the newest generation's specialisation at runtime, so this script never
      # references the specialisation's store paths (no evaluation cycle).
      spec=/nix/var/nix/profiles/system/specialisation/eac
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
in
{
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
  };

  environment.systemPackages = [ eacInstall eacBoot ];
}
