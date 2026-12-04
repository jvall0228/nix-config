# Options shared by the NixOS module (homelab VM, the later target) and the
# Darwin module (your Mac, for now). Same names on both, so moving the broker
# is a change of host, not of config.
{ config, lib, pkgs, unstable, ... }:
let
  cfg = config.services.fleetAdmin;
in
{
  options.services.fleetAdmin = {
    enable = lib.mkEnableOption "the fleet-admin broker (fa) and its agent user";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.writeScriptBin "fa" (
        "#!${pkgs.python3}/bin/python3 -I\n" + builtins.readFile ./fa.py
      );
      defaultText = lib.literalExpression "fa.py wrapped with python3 -I";
      description = "The fa broker and client (one stdlib Python file).";
    };

    agentUser = lib.mkOption {
      type = lib.types.str;
      default = "fleetagent";
      description = "User the admin agent runs as. It gets no sudo and never sees a token.";
    };

    clientGroup = lib.mkOption {
      type = lib.types.str;
      default = "fa-clients";
      description = "Group allowed to use the broker socket.";
    };

    agentPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ unstable.claude-code ];
      defaultText = lib.literalExpression "[ unstable.claude-code ]";
      description = "Agent harness installed system-wide for the agent user.";
    };

    policy = lib.mkOption {
      type = lib.types.attrsOf (lib.types.enum [ "auto" "ask" "never" ]);
      default = lib.genAttrs (import ./ops.nix) (_: "auto");
      defaultText = lib.literalExpression ''every op in ops.nix set to "auto"'';
      description = ''
        Tier per op: auto runs and logs, ask refuses until approvals exist,
        never refuses. Ops not listed are refused. Changing this is a rebuild
        you run yourself, so the agent can't widen its own policy.
      '';
    };

    policyFile = lib.mkOption {
      type = lib.types.path;
      internal = true;
      readOnly = true;
      default = pkgs.writeText "fleet-admin-policy.json" (builtins.toJSON {
        version = 1;
        default = "never";
        ops = cfg.policy;
      });
    };
  };
}
