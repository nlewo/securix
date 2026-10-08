# SPDX-FileCopyrightText: 2026 Antoine Eiche <antoine.eiche@lewocorp.eu>
#
# SPDX-License-Identifier: MIT

{ pkgs }:

let
  # Generate test keys at build time for signing the UKIs
  keys = pkgs.runCommand "lanzaboote-test-keys" { nativeBuildInputs = [ pkgs.sbctl ]; } ''
    mkdir -p $out
    cat > sbctl.conf <<EOF
    keydir: $out/keys
    guid: $out/GUID
    EOF
    sbctl create-keys --config sbctl.conf
  '';

  # This module setup a system with lanzaboote enable. It is used to
  # create an image which is booted. The running system shared the
  # /nix/store with the host.
  lanzabooteTestModule =
    {
      config,
      lib,
      pkgs,
      modulesPath,
      ...
    }:
    let
      espLabel = "esp";

      cfg = config.boot.lanzaboote;

      genlist = pkgs.writeText "genlist.json" (
        builtins.toJSON {
          version = 1;
          outpath = config.system.build.toplevel;
          build_time = 1;
        }
      );

      espFiles = pkgs.runCommand "esp-files" { } ''
        mkdir -p $out
        ${cfg.installCommand} \
          --public-key ${cfg.publicKeyFile} \
          --private-key ${cfg.privateKeyFile} \
          $out \
          --genlist-path ${genlist}
      '';

      closureInfo = pkgs.closureInfo { rootPaths = [ config.system.build.toplevel ]; };

      nixState = pkgs.runCommand "nix-state" { nativeBuildInputs = [ pkgs.nix ]; } ''
        mkdir -p $out/profiles
        ln -s ${config.system.build.toplevel} $out/profiles/system-1-link
        ln -s /nix/var/nix/profiles/system-1-link $out/profiles/system

        export NIX_STATE_DIR=$out
        nix-store --load-db < ${closureInfo}/registration
      '';
    in
    {
      imports = [ "${modulesPath}/image/repart.nix" ];

      fileSystems = {
        "/boot" = {
          device = "/dev/disk/by-partlabel/${espLabel}";
          fsType = "vfat";
          options = [ "umask=077" ];
        };
        "/" = {
          fsType = "tmpfs";
          options = [ "mode=755" ];
        };
        "/nix/store" = {
          overlay = {
            lowerdir = [ "/nix/.ro-store" ];
            upperdir = "/nix/.rw-store/upper";
            workdir = "/nix/.rw-store/work";
          };
        };
        "/nix/.rw-store" = {
          fsType = "tmpfs";
          options = [ "mode=0755" ];
          neededForBoot = true;
        };
      };

      system.image = {
        id = config.system.name;
        version = config.system.nixos.version;
      };

      system.build.espFiles = espFiles;

      boot = {
        initrd.availableKernelModules = [ "virtiofs" ];
        loader.timeout = 0;
        loader.efi.canTouchEfiVariables = true;
        lanzaboote = {
          enable = true;
          logLevel = "debug";
          publicKeyFile = "${keys}/keys/db/db.pem";
          privateKeyFile = "${keys}/keys/db/db.key";
        };
      };

      image.repart = {
        enable = true;
        name = config.system.name;
        mkfsOptions = {
          # Makes the build significantly faster by slimming down the images.
          erofs = [ "-z lz4" ];
        };
        partitions = {
          "esp" = {
            contents = {
              "/".source = espFiles;
            };
            repartConfig = {
              Type = "esp";
              Format = config.fileSystems."/boot".fsType;
              Label = espLabel;
              SizeMinBytes = if config.nixpkgs.hostPlatform.isx86_64 then "64M" else "128M";
              UUID = "a3c9c5a1-1a9a-451c-bdac-a80bacb4170b";
            };
          };
          "root" = {
            contents = {
              "/nix/var/nix".source = nixState;
            };
            repartConfig = {
              Type = "root";
              Format = "ext4";
              Label = "root";
              # To get enough inode for an evaluation :/
              SizeMinBytes = "10G";
            };
          };
        };
      };

      virtualisation = {
        directBoot.enable = false;
        mountHostNixStore = true;
        writableStore = true;
        memorySize = 4048;
        # The mkForce below discards the fileSystems entries that
        # qemu-vm.nix automatically generates from
        # virtualisation.sharedDirectories (one virtiofs mount per share,
        # mounted on its `target`). Re-add them here so that host
        # directories shared with the guest through
        # virtualisation.sharedDirectories are actually mounted inside
        # the VM (e.g. /tmp/shared used by copy_from_host/copy_from_machine).
        fileSystems = lib.mkForce (
          {
            "/" = {
              device = "/dev/disk/by-partlabel/root";
              fsType = "ext4";
            };
            "/boot" = {
              device = "/dev/disk/by-partlabel/${espLabel}";
              fsType = "vfat";
              options = [ "umask=077" ];
            };
            "/nix/store" = {
              overlay = {
                lowerdir = [ "/nix/.ro-store" ];
                upperdir = "/nix/.rw-store/upper";
                workdir = "/nix/.rw-store/work";
              };
            };
            "/nix/.rw-store" = {
              fsType = "tmpfs";
              options = [ "mode=0755" ];
              neededForBoot = true;
            };
          }
          // lib.mapAttrs' (tag: share: {
            name = share.target;
            value = {
              device = tag;
              fsType = "virtiofs";
              neededForBoot = true;
              # Same as qemu-vm.nix: when the share is writable, no "ro"
              # option is set and the option default ([ "defaults" ])
              # applies.
              options = lib.mkIf (!share.writable) [ "ro" ];
            };
          }) config.virtualisation.sharedDirectories
        );
        useDefaultFilesystems = false;

        useEFIBoot = true;
      };
    };

  # This script has to be used in the NixOS test_script to start the
  # VM from an image.
  lanzabooteTestStarter = { machine, ... }: ''
    import os
    import subprocess
    import tempfile

    tmp_disk_image = tempfile.NamedTemporaryFile()

    subprocess.run([
      "${machine.virtualisation.qemu.package}/bin/qemu-img",
      "create",
      "-f",
      "qcow2",
      "-b",
      "${machine.system.build.image}/${machine.image.fileName}",
      "-F",
      "raw",
      tmp_disk_image.name,
    ])

    # Set NIX_DISK_IMAGE so that the qemu script finds the right disk image.
    os.environ['NIX_DISK_IMAGE'] = tmp_disk_image.name

    # Enroll keys via systemd-boot by rebooting
    ${builtins.replaceStrings [ "-" ] [ "_" ] machine.networking.hostName}.start(allow_reboot=True)
    ${builtins.replaceStrings [ "-" ] [ "_" ] machine.networking.hostName}.connected = False
  '';
in
{
  inherit lanzabooteTestModule lanzabooteTestStarter;
}
