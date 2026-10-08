# SPDX-FileCopyrightText: 2026 Antoine Eiche <antoine.eiche@lewocorp.eu>
#
# SPDX-License-Identifier: MIT

{
  pkgs,
  lib,
  config,
  ...
}:
let
  cfg = config.securix.auto-updates;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
in
{
  options.securix.auto-updates = {
    mode = mkOption {
      type = types.enum [
        "legacy"
        "comin"
      ];
      default = "legacy";
      description = "The update mode, either the legacy one or with comin";
    };
  };
  config = mkIf (cfg.enable && cfg.mode == "comin") {
    boot.lanzaboote = {
      genlistPath = "/nix/var/nix/profiles/genlist.json";
    };

    services.comin = {
      enable = true;
      desktop.enable = true;
      repositoryType = "nix";
      repositorySubdir = cfg.repoSubdir;
      systemAttr = config.networking.hostName;
      remotes = [
        {
          name = "origin";
          url = cfg.repoUrl;
          branches.main = {
            name = cfg.branch;
            operation = "boot";
          };
          poller.period = 300;
          auth = {
            ssh_agent_sock_path = "/var/tmp/ssh-tpm-agent.sock";
            username = "root";
          };
        }
      ];
    };
  };
}
