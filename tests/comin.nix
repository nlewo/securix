# SPDX-FileCopyrightText: 2026 Antoine Eiche <antoine.eiche@lewocorp.eu>
#
# SPDX-License-Identifier: MIT

# The goal of this test is to validate the system update
# - a repository is fetched by authenticate with the TPM
# - comin fetched, built and applied the remote configuration
# - a new generation is installed in the Lanzaboote bootloader
#
# This tests starts a Securix VM from a image, in order to provide a
# real bootloader. The git-server VM serves a Git repository, which is
# fetched by comin to run a deployment.
#
# WARNING: this test currently only works in interactive mode because Internet is required by the rebuild.

{
  pkgs,
  libSecurix,
  sources,
}:
let
  testLib = pkgs.callPackages ./lib.nix { };
  sourceTarballs = builtins.map (e: e.outPath) (
    builtins.filter builtins.isAttrs (builtins.attrValues sources)
  );
  testConfig = { lib, ... }: {
    # This user can be used to login into KDE in the interactive VM
    users.users.user = {
      password = "user";
      isNormalUser = true;
    };
    virtualisation = {
      cores = 2;
      tpm.enable = true;
      # Do not start the graphical qemu for any machine of the test
      graphics = false;
    };
    system.switch.enable = true;
    securix.filesystems.enable = lib.mkForce false;
    services.comin.systemAttr = lib.mkForce "tests.comin.nodes.securix-unbranded-0";
    environment.systemPackages = [ pkgs.jq ];
    system.extraDependencies = sourceTarballs;
    environment.variables = {
      # This is to SSH the git-server from the securix machine.
      # Instead, we should start two SSH server on the git-server machine,
      # one for interactive access while the other one to fetch Git commits.
      "SSH_AUTH_SOCK" = "/var/tmp/ssh-tpm-agent.sock";
    };
  };
  # Use the securix repository itself as the git repository fetched by comin,
  # restricted to git-versioned files (untracked files are excluded).
  gitRepository = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.gitTracked ../.;
  };
  git-server = {
    virtualisation.graphics = false;
    system.extraDependencies = [ gitRepository ];
    environment.systemPackages = [
      pkgs.git
      pkgs.emacs-nox
    ];
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        ChallengeResponseAuthentication = false;
        PubkeyAuthentication = true;
      };
    };
  };
  terminal = libSecurix.mkTerminal {
    name = "comin";
    userSpecificModule = { };
    vpnProfiles = { };
    modules = [
      {
        securix = {
          ssh.tpm-agent.hostKeys = true;
          self = {
            mainDisk = "/dev/nvme0n1";
            machine = {
              hardwareSKU = "x280";
              inventoryId = 0;
            };
          };
          auto-updates = {
            enable = true;
            mode = "comin";
            repoUrl = "ssh://root@git-server/root/repository";
            repoSubdir = ".";
          };
        };
      }
    ];
  };
in
pkgs.testers.nixosTest {
  name = "comin";
  interactive.sshBackdoor.enable = true;
  nodes = {
    inherit git-server;
    securix-unbranded-0 = { lib, ... }: {
      imports = terminal.modules ++ [
        testConfig
        testLib.lanzabooteTestModule
      ];
    };
  };
  testScript = { nodes, ... }: ''
    ${testLib.lanzabooteTestStarter { machine = nodes."securix-unbranded-0"; }}
    securix_unbranded_0.wait_for_unit("default.target")
    securix_unbranded_0.succeed("cat /etc/os-release | grep securix")

    # vmStarter set NIX_DISK_IMAGE for securix-unbranded-0; a second qemu
    # cannot lock the same disk image, so unset it for git-server to make
    # its start script create its own disk image.
    del os.environ["NIX_DISK_IMAGE"]
    git_server.start()
    git_server.wait_for_unit("default.target")

    securix_unbranded_0.wait_for_file("/etc/ssh/ssh_tpm_host_ecdsa_key.pub", 120)
    # # I tried to provision swtpm but i didn't succeed. It seems pretty
    # # hard because the private key is not only in the TPM but IIUC,
    # # encrypted by the TPM and store on the disk in /etc/ssh.
    securix_unbranded_0.copy_from_machine("/etc/ssh/ssh_tpm_host_ecdsa_key.pub")
    git_server.wait_for_unit("default.target")
    git_server.succeed("mkdir -p /root/.ssh")
    # copy_from_machine stores the file in the driver output directory, so
    # copy_from_host needs the absolute path (a relative path would be
    # resolved against the test build directory).
    git_server.copy_from_host(f"{driver.out_dir}/ssh_tpm_host_ecdsa_key.pub", "/root/.ssh/authorized_keys")

    git_server.succeed("mkdir -p /root/repository")
    git_server.succeed("cp -r ${gitRepository}/* /root/repository/")
    git_server.succeed("git config --global user.email 'alice@example.com'")
    git_server.succeed("git config --global user.name 'Alice'")
    git_server.succeed("git -C /root/repository/ init -b main")
    git_server.succeed("git -C /root/repository/ add .")
    git_server.succeed("git -C /root/repository/ commit -a -m init")

    # In real world deployments, the git server host key should be declared in the comin option.
    securix_unbranded_0.succeed("rm /etc/ssh/ssh_known_hosts")
    securix_unbranded_0.succeed("ssh-keyscan -t ed25519 git-server > /etc/ssh/ssh_known_hosts")

    # This only works when executed in interactive mode.
    # Unfortunately, i don't see how you could evaluate offline since
    # we need to prefill the store with evaluation tarballs which are not transitively exposed by npins.
    # securix_unbranded_0.succeed("comin fetch")
    # securix_unbranded_0.wait_until_succeeds("bootctl list --json pretty | jq -e '.[] | select(.title | test(\"commit\"))'")
  '';
}
