# Gufo inference servers: one systemd unit per entry in `profiles` below.
#
# Up and running, from this directory as a sudo-capable user (not root; the
# dotfiles repo must be owned by you for nix to read it):
#
#   task setup     build, install the units and host files, download the
#                  models, start every server and check them (Taskfile.yaml)
#
# or by hand, the same steps:
#
#   nix run .#gufo-activate                  host files + units, enables autostart
#   sudo systemctl start gufo-model-sync     download models (first time / new model)
#   sudo systemctl start gufo-inkling gufo-inkling-review
#   nix run .#gufo-check                     unit state, port, busy/total sessions
#
# After changing a profile: `task deploy` (activate + restart the servers).
# Hermes points its roles at these ports in
# environments/hermes/scripts/hermes-config-setup.sh (BACKEND_URL,
# PROFILE_BACKEND, PROFILE_FALLBACK); keep ports, model and context in step.
{
  description = "Gufo inference servers for the Strix Halo homelab";

  inputs = {
    # Pinned to a release tag: tagged builds are the ones pushed to gufo.cachix.org.
    gufo.url = "github:gufo-org/gufo/v0.39.0";
    # Gufo's own nixpkgs, so every store path matches gufo.cachix.org.
    nixpkgs.follows = "gufo/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      gufo,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      # Host settings shared by every profile.
      settings = rec {
        package = gufo.packages.${system}.release;
        prefix = "gufo";
        host = "127.0.0.1";
        modelsDir = "/var/lib/gufo/models";
        cacheDir = "/var/cache/gufo";
        cacheDiskBytes = 64 * 1024 * 1024 * 1024;
        # The servers and the model download run as this user.
        serviceUser = "agents";
        # Users allowed to start, stop and restart the Gufo units without sudo
        # (polkit rule below): the service account and the admin account.
        controllers = [
          serviceUser
          "tgif"
        ];
        # Users that join the shared group and get GPU access (for gufo bench and diagnose).
        users = [
          serviceUser
          "tgif"
        ];
        group = "gufo";
        deviceGroups = [
          "video"
          "render"
        ];
        # Both profiles below run at once (each loads its own copy of the
        # weights), so the units must not conflict. Watch the 124 GiB unified pool.
        exclusive = false;
      };

      # One server per model. Hermes roles that use the same model share its
      # server, each request in its own session. The attribute name becomes the
      # program name (gufo-<name>), the systemd unit and the disk cache directory.
      profiles = {
        # Serves the architect and coder roles, and is the fallback for qa and
        # investigator. Each server loads the model (17.3 GiB: 16.4 weights +
        # 0.6 mmproj (vision) + 0.3 dflash2) with N sessions of 131072 tokens each.
        # Keep both within the unified pool: the host needs ~4 GiB on top, so
        # ~116 GiB is the practical ceiling, and session state grows with the
        # conversation (up to roughly 9 GiB per 131072-token session).
        inkling = {
          model = "inkling-2-mini";
          port = 8081;
          speculative = "dflash2";
          # Load the vision projector (mmproj) so requests may carry images.
          vision = true;
          context = 131072;
          sessions = 8;
          # Explicit, so the two servers don't each claim half the free RAM.
          # An Inkling checkpoint costs 32 KiB per token: 4 GiB at 131072.
          cacheRamBytes = 8 * 1024 * 1024 * 1024;
          autostart = true;
        };
        # Serves the qa and investigator roles, and is the fallback for the
        # architect and coder roles (and inkling theirs), so work continues
        # when one server is down. Keep the model and context equal to inkling:
        # Hermes' PROFILE_CONTEXT assumes both serve the same window.
        inkling-review = {
          model = "inkling-2-mini";
          port = 8082;
          speculative = "dflash2";
          vision = true;
          context = 131072;
          sessions = 4;
          cacheRamBytes = 8 * 1024 * 1024 * 1024;
          autostart = true;
        };
      };

      programName = name: "${settings.prefix}-${name}";
      unitName = name: "${programName name}.service";
      confName = "${settings.prefix}.conf";

      # Upstream model manifests: drafter files and their flags come from Gufo itself.
      subdirectories =
        dir:
        lib.optionals (builtins.pathExists dir) (
          map (name: "${dir}/${name}") (
            lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir))
          )
        );
      manifests = map lib.importJSON (
        lib.filter builtins.pathExists (
          map (root: "${root}/extension.json") (
            subdirectories "${gufo}/src/models"
            ++ lib.concatMap subdirectories (subdirectories "${gufo}/src/families")
          )
        )
      );
      catalog = lib.listToAttrs (
        lib.concatMap (
          manifest:
          map (
            model:
            lib.nameValuePair model.id (
              model
              // {
                provider = lib.findFirst (p: p.id == (model.provider or null)) { } (manifest.providers or [ ]);
              }
            )
          ) (manifest.models or [ ])
        ) manifests
      );

      # "--dflash-model" becomes "dflashModel", the argument name mkGufoServe expects.
      argName =
        flag:
        let
          words = lib.splitString "-" (lib.removePrefix "--" flag);
        in
        lib.head words
        + lib.concatMapStrings (word: lib.toUpper (lib.substring 0 1 word) + lib.substring 1 (-1) word) (
          lib.tail words
        );

      # The drafter path for a profile's speculative mode, inside the models directory.
      draftArgs =
        profile:
        let
          entry = catalog.${profile.model};
          mode = profile.speculative or "off";
          flag =
            entry.provider.serving.draft_options.${mode}
              or (throw "gufo-env: ${profile.model} has no draft model for speculative mode '${mode}'");
          component = lib.findFirst (
            c: c.option == flag
          ) (throw "gufo-env: ${profile.model} declares no file for ${flag}") (entry.components or [ ]);
        in
        lib.optionalAttrs (mode != "off") (
          assert lib.assertMsg (
            component.install != "optional"
          ) "gufo-env: ${flag} of ${profile.model} is optional, so gufo model install skips it";
          {
            ${argName flag} = "${settings.modelsDir}/${profile.model}/${
              component.entry or (lib.head component.include)
            }";
          }
        );

      # --mmproj for profiles with `vision = true`: the model's projector file,
      # from the same manifest, inside the models directory. mkGufoServe has no
      # argument for it, so it goes through extraArgs.
      visionArgs =
        profile:
        let
          entry = catalog.${profile.model};
          component = lib.findFirst (
            c: (c.role or null) == "mmproj"
          ) (throw "gufo-env: ${profile.model} has no vision projector (mmproj)") (entry.components or [ ]);
        in
        lib.optionals (profile.vision or false) (
          assert lib.assertMsg (
            component.install != "optional"
          ) "gufo-env: the mmproj of ${profile.model} is optional, so gufo model install skips it";
          [
            component.option
            "${settings.modelsDir}/${profile.model}/${component.entry or (lib.head component.include)}"
          ]
        );

      serveArgs =
        name: profile:
        assert lib.assertMsg (builtins.hasAttr profile.model catalog)
          "gufo-env: Gufo ships no model '${profile.model}'";
        {
          gufo = settings.package;
          inherit (settings) host cacheDiskBytes;
          inherit (profile)
            model
            port
            context
            sessions
            ;
          servedModelName = profile.servedModelName or profile.model;
          speculative = profile.speculative or null;
          cacheDisk = "${settings.cacheDir}/${name}";
          extraArgs =
            lib.optionals (profile ? cacheRamBytes) [
              "--cache-ram-bytes"
              (toString profile.cacheRamBytes)
            ]
            ++ visionArgs profile;
        }
        // draftArgs profile;

      servers = lib.mapAttrs (
        name: profile:
        pkgs.writeShellApplication {
          name = programName name;
          runtimeEnv.GUFO_MODELS_DIR = settings.modelsDir;
          text = ''exec ${gufo.lib.${system}.mkGufoServe (serveArgs name profile)} "$@"'';
        }
      ) profiles;

      modelSync = gufo.lib.mkModelSync {
        inherit pkgs;
        gufo = settings.package;
        models = lib.unique (lib.mapAttrsToList (_: profile: profile.model) profiles);
        directory = settings.modelsDir;
      };

      # System units that run as settings.serviceUser. Only units with an
      # Install section start at boot.
      systemUnits =
        lib.mapAttrs' (
          name: profile:
          lib.nameValuePair (unitName name) (
            {
              Unit = {
                Description = "Gufo ${name} server (${profile.model}, port ${toString profile.port})";
                Conflicts = map unitName (
                  lib.optionals settings.exclusive (lib.remove name (lib.attrNames profiles))
                );
              };
              Service = {
                User = settings.serviceUser;
                Group = settings.group;
                ExecStart = lib.getExe servers.${name};
                Restart = "on-failure";
                LimitMEMLOCK = "infinity";
              };
            }
            // lib.optionalAttrs (profile.autostart or false) { Install.WantedBy = "multi-user.target"; }
          )
        ) profiles
        // {
          # Started by hand only: activation must never trigger a download.
          "${modelSync.name}.service" = {
            Unit = {
              Description = "Download the Gufo models the profiles use";
              Wants = "network-online.target";
              After = "network-online.target";
            };
            Service = {
              Type = "oneshot";
              User = settings.serviceUser;
              Group = settings.group;
              UMask = "0027";
              ExecStart = lib.getExe modelSync;
              TimeoutStartSec = "infinity";
            };
          };
        };
      unitNames = lib.attrNames systemUnits;
      autostartUnits = lib.attrNames (lib.filterAttrs (_: unit: unit ? Install) systemUnits);
      unitDir = "etc/systemd/system";
      # Units are copied, not linked: systemctl disable deletes linked unit files.
      # The marker lets activation remove units the flake no longer defines.
      unitMarker = "# Generated by the ${settings.prefix} environment flake; ${activateName} replaces this file.";
      unitFiles = lib.mapAttrs' (
        unit: sections:
        lib.nameValuePair "${unitDir}/${unit}" (
          "${unitMarker}\n" + lib.generators.toINI { listsAsDuplicateKeys = true; } sections
        )
      ) systemUnits;
      activateName = "${settings.prefix}-activate";

      # Linked host files: the shared group, the model and cache directories,
      # unlimited locked memory for interactive use, Gufo's binary cache (read
      # from Gufo's flake) and a polkit rule so controllers can manage the units.
      upstreamNixConfig = (import "${gufo}/flake.nix").nixConfig;
      hostFiles = {
        "etc/sysusers.d/${confName}" =
          "g ${settings.group} -\n"
          + lib.concatMapStrings (
            user:
            lib.concatMapStrings (group: "m ${user} ${group}\n") ([ settings.group ] ++ settings.deviceGroups)
          ) settings.users;
        "etc/tmpfiles.d/${confName}" =
          lib.concatMapStrings (dir: "d ${dir} 2775 ${settings.serviceUser} ${settings.group} -\n")
            [
              settings.modelsDir
              settings.cacheDir
            ];
        "etc/security/limits.d/${confName}" = "@${settings.group} - memlock unlimited\n";
        "etc/nix/${confName}" = lib.concatStrings (
          lib.mapAttrsToList (key: values: "${key} = ${lib.concatStringsSep " " values}\n") upstreamNixConfig
        );
        "etc/polkit-1/rules.d/50-${settings.prefix}.rules" = ''
          polkit.addRule(function (action, subject) {
            if (action.id === "org.freedesktop.systemd1.manage-units" &&
                ${builtins.toJSON settings.controllers}.indexOf(subject.user) >= 0 &&
                ${builtins.toJSON unitNames}.indexOf(action.lookup("unit")) >= 0 &&
                ["start", "stop", "restart"].indexOf(action.lookup("verb")) >= 0) {
              return polkit.Result.YES;
            }
          });
        '';
      };
      hostConfig = pkgs.symlinkJoin {
        name = "${settings.prefix}-host-config";
        paths = lib.mapAttrsToList pkgs.writeTextDir (hostFiles // unitFiles);
      };
      # Not every distro ships these directories (Arch has no /etc/security/limits.d).
      hostDirs = lib.unique (map (file: "/${dirOf file}") (lib.attrNames (hostFiles // unitFiles)));

      # Links the host files into /etc, copies the units, removes units the flake
      # no longer defines, applies everything and enables the autostart units.
      # Safe to rerun.
      activate = pkgs.writeShellApplication {
        name = activateName;
        meta.description = "Install and apply Gufo's host files and system units";
        text = ''
          root=/nix/var/nix/gcroots/${settings.prefix}-host-config
          marker=${lib.escapeShellArg unitMarker}
          known=${lib.escapeShellArg (lib.concatStringsSep " " unitNames)}
          sudo ln -sfn ${hostConfig} "$root"
          sudo mkdir -p ${lib.escapeShellArgs hostDirs}
          ${lib.concatMapStrings (file: "sudo ln -sfn \"$root/${file}\" /${file}\n") (
            lib.attrNames hostFiles
          )}
          for unit in /${unitDir}/${settings.prefix}-*.service; do
            if [ ! -f "$unit" ] || [ -L "$unit" ]; then
              continue
            fi
            grep -qxF "$marker" "$unit" || continue
            case " $known " in
              *" ''${unit##*/} "*) continue ;;
            esac
            sudo systemctl disable --now "''${unit##*/}" >/dev/null 2>&1 || true
            sudo rm "$unit"
          done
          ${lib.concatMapStrings (file: "sudo install -m 0644 \"$root/${file}\" /${file}\n") (
            lib.attrNames unitFiles
          )}
          include='!include ${confName}'
          grep -qxF "$include" /etc/nix/nix.conf || echo "$include" | sudo tee -a /etc/nix/nix.conf >/dev/null
          sudo systemd-sysusers
          sudo systemd-tmpfiles --create /etc/tmpfiles.d/${confName}
          sudo systemctl daemon-reload
          ${lib.concatMapStrings (unit: "sudo systemctl enable ${unit}\n") autostartUnits}
          ${lib.concatMapStrings (unit: "sudo systemctl disable ${unit} >/dev/null 2>&1 || true\n") (
            lib.subtractLists autostartUnits unitNames
          )}
          sudo systemctl restart nix-daemon
        '';
      };

      # Unit state, port and session use of every server, from its /slots.
      check = pkgs.writeShellApplication {
        name = "${settings.prefix}-check";
        meta.description = "Show each Gufo server's unit state, port and busy sessions";
        runtimeInputs = [
          pkgs.curl
          pkgs.jq
        ];
        text = ''
          failed=0
          printf '%-28s %-9s %-6s %s\n' UNIT STATE PORT SESSIONS
          ${lib.concatStrings (
            lib.mapAttrsToList (name: profile: ''
              unit=${unitName name}
              state=$(systemctl is-active "$unit" || true)
              if slots=$(curl -sf --max-time 5 http://${settings.host}:${toString profile.port}/slots); then
                sessions=$(jq -r '"\(map(select(.is_processing)) | length)/\(length) busy"' <<<"$slots")
              else
                sessions="not answering"
                failed=1
              fi
              printf '%-28s %-9s %-6s %s\n' "$unit" "$state" ${toString profile.port} "$sessions"
            '') profiles
          )}
          exit "$failed"
        '';
      };

      programs = lib.mapAttrs' (name: server: lib.nameValuePair (programName name) server) servers // {
        ${modelSync.name} = modelSync;
        ${activate.name} = activate;
        ${check.name} = check;
      };
    in
    {
      packages.${system} = programs // {
        default = pkgs.buildEnv {
          name = "${settings.prefix}-env";
          paths = [ settings.package ] ++ lib.attrValues programs;
        };
        gufo = settings.package;
        host-config = hostConfig;
      };

      apps.${system} = lib.mapAttrs (name: program: {
        type = "app";
        program = lib.getExe program;
        meta.description = program.meta.description or "Run ${name}";
      }) programs;

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          self.packages.${system}.default
          pkgs.go-task
        ];
        env.GUFO_MODELS_DIR = settings.modelsDir;
      };
    };
}
