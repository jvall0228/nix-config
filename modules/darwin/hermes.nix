# Hermes Agent (Nous Research) on the Mac mini, running at boot.
#
# Upstream's Home Manager module (inputs.hermes-agent) owns Hermes's files:
# ~/.hermes/config.yaml from `settings`, ~/.hermes/.env from `environment`
# plus the secrets file, the state directories and the `hermes` CLI. Its own
# macOS service is a LaunchAgent, which only runs while that user is logged
# in to the GUI. So here its gateway stays off, and a LaunchDaemon runs the
# same command as the `hermes` user from boot, with nobody logged in.
#
#   hermes             hidden standard user (no password, no GUI login, not
#                      allowed over SSH). You reach it with `sudo -iu hermes`.
#                      The OS user boundary is the real sandbox: it can't read
#                      or write your account.
#   ~/hermes-work      the agent's working directory and file-write root
#   secrets            ~hermes/.config/hermes/secrets.env, 0600, made from a
#                      template on the first switch. Never in this repo.
#   logs               /var/log/hermes/gateway{,.err}.log (launchd output);
#                      Hermes's own logs are in ~hermes/.hermes/logs
#
# Settings follow the trial plan in shared_brain
# (05_Areas/ai/hermes-agent-trial-2026-12-02.md). Setup and first sign-ins:
# docs/mac-mini-hermes.md.
{ config, lib, pkgs, inputs, ... }:
let
  cfg = config.services.hermesGateway;
  home = "/Users/${cfg.user}";
  workDir = "${home}/hermes-work";
  logDir = "/var/log/hermes";
  label = "org.nixos.hermes-gateway"; # nix-darwin's default for launchd.daemons.hermes-gateway

  hcfg = config.home-manager.users.${cfg.user}.services.hermes-agent;

  # Upstream's own helpers, so the daemon starts Hermes exactly as its Home
  # Manager agent would: same command, PATH and HERMES_* variables. This is an
  # internal file of the pinned release; if an upgrade moves it, evaluation
  # fails here rather than the service drifting quietly.
  common = import "${inputs.hermes-agent}/nix/moduleCommon.nix" { inherit lib; };

  # Muse Spark 1.3 standard (not the -contributor tier, which Meta may train on).
  muse = { provider = "meta-ai"; model = "muse-spark-1.3"; };

  secretsTemplate = pkgs.writeText "hermes-secrets-template.env" ''
    # Hermes secrets for this Mac. Owned by ${cfg.user}, mode 0600. Never commit.
    # Edit:   sudo -u ${cfg.user} vi ${cfg.secretsFile}
    # Apply:  sudo darwin-rebuild switch --flake ~/nix-config#mac-mini
    #         (merges this into ~/.hermes/.env and restarts the gateway)
    # Uncomment and fill in each line.

    # Telegram bot token from @BotFather
    # TELEGRAM_BOT_TOKEN=

    # Your own numeric Telegram user ID: the only account the bot answers
    # TELEGRAM_ALLOWED_USERS=

    # Meta Model API key, with a monthly spend cap set on Meta's side first
    # MODEL_API_KEY=
  '';
in
{
  options.services.hermesGateway = {
    enable = lib.mkEnableOption "Hermes Agent's messaging gateway as a boot-time LaunchDaemon";

    user = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = "The hidden macOS user that owns Hermes's state and runs the gateway.";
    };

    uid = lib.mkOption {
      type = lib.types.int;
      default = 452;
      description = ''
        uid for the Hermes user, and gid for its own group of the same name.
        Below 500 keeps it off the login window. 452 leaves room for
        fleet-admin's 450/451 on the same Mac. Check both are free first:
        `dscl . -list /Users UniqueID` and `dscl . -list /Groups PrimaryGroupID`.
      '';
    };

    secretsFile = lib.mkOption {
      type = lib.types.str;
      default = "${home}/.config/hermes/secrets.env";
      defaultText = lib.literalExpression ''"/Users/''${user}/.config/hermes/secrets.env"'';
      description = ''
        KEY=value file merged into ~/.hermes/.env on every switch. Lives only on
        the Mac; the first switch writes a commented template here.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Its own group, not staff: macOS homes are group-readable by staff
    # (drwxr-x---), so staff would let the agent read the admin's top-level files.
    users.knownGroups = [ cfg.user ];
    users.groups.${cfg.user} = {
      gid = cfg.uid;
      description = "Hermes Agent";
    };
    users.knownUsers = [ cfg.user ];
    users.users.${cfg.user} = {
      uid = cfg.uid;
      gid = cfg.uid;
      isHidden = true;
      home = home;
      createHome = true;
      shell = "/bin/zsh"; # nix-darwin's /etc/zshenv puts the nix profile on PATH
      description = "Hermes Agent";
    };

    # ── Hermes's files, through upstream's Home Manager module ──
    home-manager.users.${cfg.user} = { config, ... }: {
      imports = [ inputs.hermes-agent.homeManagerModules.default ];

      home = {
        username = cfg.user;
        homeDirectory = home;
        stateVersion = "25.05";
      };

      # `sudo -iu hermes` gets the hermes CLI and HERMES_HOME.
      programs.zsh.enable = true;
      programs.hermes-agent.enable = true;

      services.hermes-agent = {
        enable = true;
        gateway.enable = false; # the LaunchDaemon below runs it instead
        workingDirectory = workDir; # also becomes terminal.cwd

        environmentFiles = [ cfg.secretsFile ];
        environment = {
          # write_file/patch only land in the work folder and in Hermes's own
          # skills (so skill learning still works). Shell commands aren't
          # covered by this; the approvals below and the OS user are.
          HERMES_WRITE_SAFE_ROOT = "${workDir}:${config.services.hermes-agent.hermesHome}/skills";
          # Only the IDs in TELEGRAM_ALLOWED_USERS (secrets file) get answers.
          GATEWAY_ALLOW_ALL_USERS = "false";
        };

        settings = {
          # Main model: your ChatGPT/Codex subscription. The sign-in is a
          # one-time device code (docs/mac-mini-hermes.md). No model pinned:
          # Hermes uses the account's Codex catalog. To pin one, add e.g.
          # model.default = "gpt-6.2-sol".
          model.provider = "openai-codex";

          # When Codex fails (limits, outage), fall back to Muse Spark.
          fallback_providers = [ muse ];

          # Side work goes to Muse Spark instead of using Codex limits.
          auxiliary = {
            background_review = muse;
            curator = muse;
            compression = muse;
          };

          approvals = {
            mode = "smart";
            cron_mode = "deny";
            unattended_mode = "deny";
            deny = [
              "git push*"
              "*curl*|*sh*"
              "sudo *"
            ];
          };

          # Only you create scheduled jobs; the agent can't.
          cron.allow_agent_scheduling = false;

          gateway.allow_all_users = false;

          # Later (not built yet): the event router's webhook platform on
          # 127.0.0.1:8644, and the fleet admin sandbox (modules/darwin/
          # fleet-admin.nix) beside it. See docs/mac-mini-hermes.md.
        };
      };
    };

    # ── The gateway, from boot ──
    launchd.daemons.hermes-gateway.serviceConfig = {
      ProgramArguments = common.gatewayArgv hcfg;
      UserName = cfg.user;
      GroupName = cfg.user;
      WorkingDirectory = hcfg.workingDirectory;
      EnvironmentVariables =
        common.processEnvironment {
          inherit (hcfg) hermesHome;
          managedSystem = "home-manager";
        }
        // {
          PATH = "${lib.makeBinPath (common.processPath { inherit pkgs; cfg = hcfg; })}:/usr/bin:/bin:/usr/sbin:/sbin";
          # launchd gives a daemon none of a login's environment.
          HOME = home;
          USER = cfg.user;
          LOGNAME = cfg.user;
          LANG = "en_US.UTF-8";
          SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
        };
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 10;
      ProcessType = "Standard"; # this is the box's main job, so no background throttling
      Umask = 63; # 0077
      StandardOutPath = "${logDir}/gateway.log";
      StandardErrorPath = "${logDir}/gateway.err.log";
    };

    # Runs as root on every switch, after users exist. Home Manager's activation
    # (which writes config.yaml and .env) runs between these two pieces.
    system.activationScripts.postActivation.text = lib.mkMerge [
      (lib.mkBefore ''
        echo "setting up hermes..." >&2
        mkdir -p ${logDir}
        chown ${cfg.user}:admin ${logDir}; chmod 0750 ${logDir}

        # Done as the hermes user, never as root, so nothing in its home can
        # redirect a root write. Never overwrites an existing secrets file.
        if [ -d ${home} ]; then
          /usr/bin/sudo -u ${cfg.user} /bin/sh -c '
            umask 077
            mkdir -p "$(dirname ${cfg.secretsFile})"
            [ -e ${cfg.secretsFile} ] || install -m 0600 ${secretsTemplate} ${cfg.secretsFile}
          ' || echo "hermes: couldn't write the secrets template" >&2
        fi

        hermes_before="$(cat ${hcfg.hermesHome}/config.yaml ${hcfg.hermesHome}/.env 2>/dev/null | /usr/bin/shasum -a 256 || true)"
      '')
      (lib.mkAfter ''
        # Restart only when config.yaml or .env changed (a new Hermes package
        # changes the daemon's plist, and nix-darwin reloads it itself).
        hermes_after="$(cat ${hcfg.hermesHome}/config.yaml ${hcfg.hermesHome}/.env 2>/dev/null | /usr/bin/shasum -a 256 || true)"
        if [ "$hermes_before" != "$hermes_after" ]; then
          echo "restarting hermes gateway (config or secrets changed)..." >&2
          launchctl kickstart -k system/${label} 2>/dev/null || true
        fi
      '')
    ];
  };
}
