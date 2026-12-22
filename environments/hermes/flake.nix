{
  description = "My hermes wrapper";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    hermes-agent.url = "github:NousResearch/hermes-agent/v1.0.8";
    # Honcho memory provider, pinned to the commit the Hermes plugin catalog reviewed.
    honcho-src = {
      url = "github:plastic-labs/honcho/e2d2aba182862deeb846e5cd4a30a41bce0ed82a";
      flake = false;
    };
  };
  outputs =
    {
      self,
      nixpkgs,
      hermes-agent,
      honcho-src,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib nixfmt;

      hermesBase = hermes-agent.packages.${system}.default;
      # Build plugin packages against the interpreter Hermes itself runs on.
      py = hermesBase.python.pkgs;

      honchoProvider = {
        # Value of memory.provider in config.yaml.
        name = "honcho";
        # Import name for the plugin. Must not be "honcho": that is the SDK's
        # top-level package, and a clash breaks `from honcho import Honcho`.
        module = "hermes_plugin_honcho";
        pluginDir = "${honcho-src}/hermes-plugin-honcho";
        sdkDir = "${honcho-src}/sdks/python";
      };

      projectMeta = dir: (lib.importTOML "${dir}/pyproject.toml").project;
      sdkMeta = projectMeta honchoProvider.sdkDir;
      pluginMeta = projectMeta honchoProvider.pluginDir;

      # httpx and pydantic already live in the sealed Hermes venv. Neither
      # package below propagates them, which keeps the Hermes collision check green.
      honcho-ai = py.buildPythonPackage {
        pname = sdkMeta.name;
        inherit (sdkMeta) version;
        pyproject = true;
        src = honchoProvider.sdkDir;
        build-system = [
          py.setuptools
          py.wheel
        ];
        dontCheckRuntimeDeps = true;
        doCheck = false;
      };

      # Upstream ships the plugin as a flat directory without build config.
      # Package it under its own import name and register the entry point
      # Hermes uses to discover pip-installed memory providers.
      honchoPluginPyproject = (pkgs.formats.toml { }).generate "pyproject.toml" {
        build-system = {
          requires = [ "setuptools" ];
          build-backend = "setuptools.build_meta";
        };
        project = {
          inherit (pluginMeta) name version;
          entry-points."hermes_agent.memory_providers".${honchoProvider.name} = honchoProvider.module;
        };
        tool.setuptools = {
          packages = [ honchoProvider.module ];
          package-data.${honchoProvider.module} = [ "plugin.yaml" ];
        };
      };

      honchoPluginSrc = pkgs.runCommand "${pluginMeta.name}-src" { } ''
        mkdir -p $out/${honchoProvider.module}
        cp ${honchoProvider.pluginDir}/*.py ${honchoProvider.pluginDir}/plugin.yaml $out/${honchoProvider.module}/
        cp ${honchoPluginPyproject} $out/pyproject.toml
      '';

      hermes-plugin-honcho = py.buildPythonPackage {
        pname = pluginMeta.name;
        inherit (pluginMeta) version;
        pyproject = true;
        src = honchoPluginSrc;
        build-system = [ py.setuptools ];
        doCheck = false;
      };

      hermesWithPlugins = hermesBase.override {
        extraPythonPackages = [
          honcho-ai
          hermes-plugin-honcho
        ];
      };

      # Per-agent toolsets. A Hermes profile is only a config directory; this
      # is where an agent gets the binaries it may run. Every agent gets
      # commonTools; agentTools adds extras per profile name (the directory
      # under ~/.hermes/profiles, and under ./agents).
      #
      # This decides what is on PATH. It is not an isolation boundary: an
      # agent can still call any absolute path on the host.
      #
      # Upstream's wrapper puts its own ffmpeg *after* the inherited PATH
      # (--suffix), so a host ffmpeg wins or, in a stripped environment, none
      # is found. Putting it in front makes every agent use the same pinned,
      # complete build (ffmpeg + ffprobe) on every host.
      #
      # Every agent also gets Rust lint (`cargo clippy`) for repos whose
      # pre-commit gate runs it: clippy works only through cargo, with the
      # rustc it was built against.
      commonTools = [
        pkgs.ffmpeg
        pkgs.ripgrep
        pkgs.cargo
        pkgs.rustc
        pkgs.clippy
      ];
      agentTools = {
        # Headless use: `blender -b file.blend --python script.py`. Cycles on
        # the CPU works anywhere; Eevee and GPU rendering need the host's
        # GL/EGL drivers, which Nix's Blender cannot see on a non-NixOS host.
        graphicsdesigner = [
          pkgs.blender
          pkgs.imagemagick
          pkgs.inkscape
        ];
        # Asset QA re-runs the documented renderer to check reproducibility
        # and measures sprites with ImageMagick.
        assetqa = [
          pkgs.blender
          pkgs.imagemagick
        ];
        # The Art Director never makes art: ImageMagick only, to inspect
        # renders and build side-by-side comparison sheets. No Blender.
        artdirector = [
          pkgs.imagemagick
        ];
      };
      toolPath = name: lib.makeBinPath (commonTools ++ (agentTools.${name} or [ ]));

      # Agent catalog: one entry per ./agents/<profile>/agent.toml, plus the
      # tools that profile really gets from the wrapper below. Routing (the
      # architect, agent-dispatch) reads this instead of guessing profile
      # names. The build fails on a manifest error, so a bad catalog never
      # ships. Shipped as share/hermes-agents/agents.json and exported to
      # every agent as $HERMES_AGENT_CATALOG.
      agentManifests = lib.mapAttrs (name: _: lib.importTOML (./agents + "/${name}/agent.toml")) (
        lib.filterAttrs (
          name: type: type == "directory" && builtins.pathExists (./agents + "/${name}/agent.toml")
        ) (builtins.readDir ./agents)
      );
      manifestKeys = [
        "description"
        "routable"
        "good_for"
        "avoid"
      ];
      checkManifest =
        name: m:
        let
          unknown = lib.subtractLists manifestKeys (lib.attrNames m);
        in
        assert lib.assertMsg (
          unknown == [ ]
        ) "agents/${name}/agent.toml: unknown keys ${toString unknown} (allowed: ${toString manifestKeys})";
        assert lib.assertMsg (lib.isString (
          m.description or null
        )) "agents/${name}/agent.toml: description must be a string";
        assert lib.assertMsg (lib.isBool (
          m.routable or null
        )) "agents/${name}/agent.toml: routable must be true or false";
        m;
      toolInfo = p: {
        name = lib.getName p;
        version = lib.getVersion p;
      };
      agentCatalog =
        let
          withoutManifest = lib.subtractLists (lib.attrNames agentManifests) (lib.attrNames agentTools);
        in
        assert lib.assertMsg (
          withoutManifest == [ ]
        ) "agentTools has profiles without agents/<name>/agent.toml: ${toString withoutManifest}";
        pkgs.writeTextDir "share/hermes-agents/agents.json" (
          builtins.toJSON {
            schema = 1;
            agents = lib.mapAttrs (
              name: m:
              {
                good_for = [ ];
                avoid = [ ];
              }
              // checkManifest name m
              // {
                tools = map toolInfo (commonTools ++ (agentTools.${name} or [ ]));
              }
            ) agentManifests;
          }
        );
      agentCatalogFile = "${agentCatalog}/share/hermes-agents/agents.json";

      # `hermes` that resolves the profile it runs as (-p/--profile, else the
      # profile in HERMES_HOME) and puts that profile's tools in front of PATH.
      # Agents spawn each other as `hermes -p <agent> ...` from their shell,
      # and Hermes's own dispatcher runs $HERMES_BIN, so both routes come back
      # through this wrapper and every child gets its own toolset. The block a
      # parent prepended is removed first, so a child never inherits Blender
      # from a graphicsdesigner parent.
      hermesAgentWrapper = pkgs.writeShellApplication {
        name = "hermes";
        text = ''
          profile=""
          case "''${HERMES_HOME:-}" in
            */profiles/*) profile="''${HERMES_HOME##*/profiles/}"; profile="''${profile%%/*}" ;;
          esac
          prev=""
          for arg in "$@"; do
            case "$prev" in -p|--profile) profile="$arg" ;; esac
            case "$arg" in --profile=*) profile="''${arg#--profile=}" ;; esac
            prev="$arg"
          done

          case "$profile" in
          ${
            lib.concatStrings (
              lib.mapAttrsToList (name: _: "  ${name}) tools=${toolPath name} ;;\n") agentTools
            )
          }  *) tools=${toolPath ""} ;;
          esac

          self_bin="$(dirname "$(readlink -f "''${BASH_SOURCE[0]}")")"
          if [ -n "''${HERMES_AGENT_PATH:-}" ]; then
            PATH=":$PATH:"
            PATH="''${PATH//:$HERMES_AGENT_PATH:/:}"
            PATH="''${PATH#:}"
            PATH="''${PATH%:}"
          fi
          HERMES_AGENT_PATH="$self_bin:$tools"
          export HERMES_AGENT_PATH
          export PATH="$HERMES_AGENT_PATH''${PATH:+:$PATH}"
          export HERMES_BIN="$self_bin/hermes"
          export HERMES_AGENT_CATALOG=${agentCatalogFile}
          exec ${hermesWithPlugins}/bin/hermes "$@"
        '';
      };

      # The package everything installs: the wrapper's bin/hermes first, the
      # rest (hermes-acp, share/, ui-tui) from the plugin build.
      hermes = pkgs.symlinkJoin {
        name = "hermes-agents";
        paths = [
          hermesAgentWrapper
          agentCatalog
          hermesWithPlugins
        ];
      };

      # `nix run .#<agent> -- <args>` runs that profile with its toolset;
      # `nix develop .#<agent>` opens a shell with the same tools to try them.
      agentApps = lib.mapAttrs (name: _: {
        type = "app";
        program = "${pkgs.writeShellScript "hermes-${name}" ''
          exec ${hermes}/bin/hermes -p ${name} "$@"
        ''}";
      }) agentTools;
      agentShells = lib.mapAttrs (
        name: _:
        pkgs.mkShell {
          packages = [ hermes ] ++ commonTools ++ agentTools.${name};
        }
      ) agentTools;

      # The gateway's drop-in (10-nix-wrapper.conf) runs
      # ~/.local/state/nix/profiles/<nixProfile>/bin/hermes. Nothing updates that
      # profile on its own: `nix run .#switch` points it at this build and
      # restarts the unit. Earlier builds stay as profile generations for rollback.
      gateway = rec {
        nixProfile = "hermes";
        hermesProfile = "architect";
        unit = "hermes-gateway-${hermesProfile}.service";
      };

      # Uses the host's nix and systemctl on purpose: the profile and the
      # systemd user manager belong to the host, not to nixpkgs.
      gatewaySwitch = pkgs.writeShellApplication {
        name = "hermes-gateway-switch";
        text = ''
          profile="$HOME/.local/state/nix/profiles/${gateway.nixProfile}"
          nix build --no-link --profile "$profile" ${hermes}
          systemctl --user daemon-reload
          systemctl --user restart ${gateway.unit}
          echo "${gateway.unit} now runs $(readlink -f "$profile")"
        '';
      };

      # `nix fmt` formats only the tracked .nix files of this flake. The flake
      # lives inside the dotfiles repo, so formatting from the git root would
      # touch unrelated files. Explicit file arguments are passed straight through.
      formatter = pkgs.writeShellApplication {
        name = "nix-fmt";
        runtimeInputs = [
          nixfmt
          pkgs.git
          pkgs.findutils
        ];
        text = ''
          if [ "$#" -gt 0 ]; then
            exec nixfmt "$@"
          fi
          cd "''${PRJ_ROOT:-.}"
          git ls-files -z -- '*.nix' | xargs -0 --no-run-if-empty nixfmt
        '';
      };
    in
    {
      apps.${system} = agentApps // {
        # Points at the overridden package; upstream's app would bypass the plugin.
        default = {
          type = "app";
          program = "${hermes}/bin/hermes";
        };
        hermes-skills = {
          type = "app";
          program = "${pkgs.writeShellScriptBin "hermes-skills-setup" ''
            export PATH="${hermes}/bin:$PATH"
            exec ${pkgs.bash}/bin/bash ${./scripts/hermes-skills-setup.sh}
          ''}/bin/hermes-skills-setup";
        };
        switch = {
          type = "app";
          program = lib.getExe gatewaySwitch;
        };
      };
      packages.${system} = {
        default = hermes;
        inherit honcho-ai hermes-plugin-honcho hermesWithPlugins;
        agent-catalog = agentCatalog;
      };
      formatter.${system} = formatter;
      devShells.${system} = agentShells // {
        default = pkgs.mkShell {
          packages = [
            hermes
            nixfmt
            pkgs.tmux
            pkgs.neovim
            pkgs.pass
          ]
          ++ commonTools;
        };
      };
    };
}
