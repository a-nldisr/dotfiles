{
  description = "vLLM from the official ROCm wheels (wheels.vllm.ai, ROCm 10 / TheRock) for AMD Strix Halo, runnable on any Linux distro";

  # Usage (inside a git repository):
  #   git add flake.nix
  #   nix run .#lock                                  # resolve the official wheels into uv.lock
  #   nix run .#serve-qwen3-coder-30b                 # a tuned model profile (see settings.models)
  #   nix run . -- serve Qwen/Qwen3-0.6B              # plain vLLM CLI
  #   nix run .#vllm-python -- -c 'import torch; print(torch.cuda.get_device_name())'
  #   nix develop                                     # shell with vllm, vllm-python and serve-* on PATH
  # After changing `settings`, run `nix run .#lock` again; evaluation refuses a stale uv.lock.
  #
  # Everything above the kernel comes from the flake: Python, vLLM, torch, triton and the ROCm
  # runtime (TheRock pip SDK). Only the amdgpu kernel driver and GPU firmware come from the host.
  #
  # Strix Halo runtime settings, the amdsmi APU memory fix and the model profiles are ported from
  # kyuz0/amd-strix-halo-vllm-toolboxes (its ROCm 10 wheel image, Dockerfile.ubuntu-repoamd).

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Used as plain source for its maintained patch scripts.
    strix-halo-vllm-toolbox = {
      url = "github:kyuz0/amd-strix-halo-vllm-toolboxes";
      flake = false;
    };
  };

  outputs =
    {
      nixpkgs,
      pyproject-nix,
      strix-halo-vllm-toolbox,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      inherit (pyproject-nix.lib) pypa;

      settings = {
        # "nightly", or a release such as "0.33.0" once one is published for `rocmVariant`.
        # Release 0.32.0 only has rocm72 wheels, which need a system ROCm in /opt/rocm.
        vllm = "nightly";

        # rocm100: ROCm 10.0 delivered as pip wheels (TheRock), the vLLM default.
        rocmVariant = "rocm100";

        # vLLM's ROCm wheels are built for CPython 3.12 only.
        python = "3.12";

        # GPU kernel packages to install. Strix Halo (Ryzen AI Max+ 395) is gfx1151.
        gpuTargets = [ "gfx1151" ];

        # vLLM's ROCm wheels exist fo[118;1:3ur x86_64 only.
        systems = [ "x86_64-linux" ];

        # Additional PyPI requirements, for example [ "hf-transfer" ].
        extraPythonPackages = [ ];

        # amdsmi reports only the BIOS VRAM carve-out (e.g. 0.5 GiB) as an APU's total memory,
        # and vLLM sizes its memory budget from that. The toolbox's patch makes amdsmi report the
        # unified (GTT) pool instead. The build fails if the patch no longer applies.
        patchAmdsmiApuMemory = true;

        # Oldest kernel AMD supports for RDNA 3.5 APUs on distributions other than Ubuntu
        # (AMD "Strix Halo system optimization" guide). Older kernels only warn.
        minKernel = "6.18.4";

        # Device nodes ROCm compute needs read/write access to (group "render" on most distros).
        devices = [ "/dev/kfd" ];
        renderNodeGlob = "/dev/dri/renderD*";

        # Host variables that would load host libraries, pick a host compiler or ROCm, or make
        # ROCm pretend to be another GPU (a HSA_OVERRIDE_GFX_VERSION left from Ollama).
        # Variables the wrapper sets itself are replaced rather than cleared.
        hostEnvToClear = [
          "HSA_OVERRIDE_GFX_VERSION"
          "LD_LIBRARY_PATH"
          "LD_PRELOAD"
          "PYTHONPATH"
          "PYTHONHOME"
          "ROCM_PATH"
          "ROCM_HOME"
          "HIP_PATH"
          "CC"
          "CXX"
        ];

        # Runtime environment, as set by the toolbox image.
        env = {
          # vLLM's ROCm 10 image: torch's rocprofiler-sdk queue interposition hangs at teardown.
          ROCPROFILER_QUEUE_INTERPOSITION = "0";
          HIP_FORCE_DEV_KERNARG = "1";
          # MIOpen's exhaustive kernel search hangs on gfx1151 for some conv shapes.
          MIOPEN_FIND_MODE = "FAST";
          TORCH_ROCM_AOTRITON_ENABLE_EXPERIMENTAL = "1";
          # AITER is not installed here; keep vLLM from selecting it.
          VLLM_ROCM_USE_AITER = "0";
          VLLM_ROCM_USE_AITER_LINEAR = "0";
        };

        # Defaults for the serve-<name> profiles; flags after `--` on the command line override them.
        serve = {
          # The toolbox binds 0.0.0.0; set that to reach the API from other hosts.
          host = "127.0.0.1";
          port = "8000";
          # The toolbox caps this at 0.90: 0.95 often fails at startup on Strix Halo. Lower it
          # while Ollama or other GPU users run, since all of them share one memory pool.
          gpuMemoryUtilization = "0.90";
          maxNumSeqs = "64";
          # "auto" picks the largest context that fits.
          maxModelLen = "auto";
          # Fastest or equal on every MoE model in the toolbox benchmarks.
          attentionBackend = "TRITON_ATTN";
        };

        # Single-GPU profiles from the toolbox (scripts/models.py), each run as
        # `nix run .#serve-<name>`. Any setting from `serve` can be set per profile.
        # qwen3-coder-30b is from an earlier toolbox release, with the qwen3_coder tool-call
        # parser added.
        models = {
          qwen3-coder-30b = {
            model = "btbtyler09/Qwen3-Coder-30B-A3B-Instruct-gptq-4bit";
            trustRemoteCode = true;
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "qwen3_coder"
            ];
          };
          qwen3_6-35b-a3b = {
            model = "cyankiwi/Qwen3.6-35B-A3B-AWQ-4bit";
            trustRemoteCode = true;
            enforceEager = true;
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "qwen3_coder"
              "--reasoning-parser"
              "qwen3"
            ];
          };
          qwen3_5-122b-a10b = {
            model = "cyankiwi/Qwen3.5-122B-A10B-AWQ-4bit";
            trustRemoteCode = true;
            enforceEager = true;
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "qwen3_coder"
              "--reasoning-parser"
              "qwen3"
            ];
          };
          gpt-oss-20b = {
            model = "openai/gpt-oss-20b";
            trustRemoteCode = true;
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "openai"
              "--reasoning-parser"
              "openai_gptoss"
            ];
          };
          gpt-oss-120b = {
            model = "openai/gpt-oss-120b";
            trustRemoteCode = true;
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "openai"
              "--reasoning-parser"
              "openai_gptoss"
            ];
          };
          gemma-4-26b-a4b = {
            model = "google/gemma-4-26B-A4B-it";
            extraArgs = [
              "--enable-auto-tool-choice"
              "--tool-call-parser"
              "gemma4"
              "--reasoning-parser"
              "gemma4"
            ];
          };
        };
      };

      upstream = {
        # vLLM's ROCm wheel index, as in its install docs. It hosts vLLM, its triton, torch
        # repacked to require that triton and amdsmi patched to find the pip-installed ROCm SDK,
        # and links TheRock's ROCm SDK, GPU kernel packages and torchvision. Everything else comes
        # from PyPI. `pins` are the packages that also exist on PyPI as CUDA or generic builds and
        # may only come from this index.
        indexes = [
          {
            name = "vllm-rocm";
            url =
              if settings.vllm == "nightly" then
                "https://wheels.vllm.ai/rocm/nightly/${settings.rocmVariant}"
              else
                "https://wheels.vllm.ai/rocm/${settings.vllm}/${settings.rocmVariant}";
            pins = [
              "vllm"
              "torch"
              "triton"
              "torchvision"
              "amdsmi"
            ];
          }
        ];

        # As in vLLM's install docs for ROCm nightlies: take the best version across vLLM's
        # index and PyPI.
        indexStrategy = "unsafe-best-match";

        # GPU kernel packages, named like amd-torch-device-gfx1151 or, per GPU family,
        # amd-torch-device-gfx115x. vLLM requires them for every GPU it supports.
        devicePackagePattern = ".*-device-(gfx[0-9a-z]+)";

        # Percent-encodings in index URLs, decoded to get the file name.
        urlDecodes = {
          "%2B" = "+";
          "%21" = "!";
        };

        # Root of the pip-installed ROCm runtime; torch and triton locate the driver through it.
        sdkCore = "_rocm_sdk_core";

        # Unversioned names the toolbox image adds next to the SDK's versioned libraries:
        # amdsmi loads libamd_smi.so, hipcc --hip-link needs libamdhip64.so.
        unversionedSdkLibraries = [
          "libamd_smi"
          "libamdhip64"
        ];

        # Library directories inside the installed wheels, as vLLM's image and
        # hellas-ai/nix-strix-halo put them on the library path.
        siteLibDirs = [
          "_rocm_sdk_core/lib"
          "_rocm_sdk_core/lib64"
          "_rocm_sdk_core/lib/host-math/lib"
          "_rocm_sdk_core/lib/llvm/lib"
          "_rocm_sdk_core/lib/rocm_sysdeps/lib"
          "_rocm_sdk_libraries/lib"
          "torch/lib"
          "triton/backends/amd/lib"
        ];

        # Build backends for the few dependencies published only as sdists (TheRock's `rocm`).
        buildBackends = ps: [
          ps.pip
          ps.setuptools
          ps.wheel
          ps.setuptools-scm
          ps.hatchling
          ps.flit-core
          ps.poetry-core
        ];

        # System libraries manylinux and TheRock wheels expect from the host.
        runtimeLibraries =
          pkgs:
          pkgs.pythonManylinuxPackages.manylinux2014
          ++ (with pkgs; [
            stdenv.cc.cc.lib
            zlib
            zstd
            ncurses
            numactl
            libffi
            openssl
            libxml2
            expat
            libxcrypt
            libdrm
            pciutils
            ocl-icd
          ]);
      };

      versionTag = lib.replaceStrings [ "." ] [ "" ] settings.python;
      pythonAttr = "python${versionTag}";
      cpuOf = system: lib.head (lib.splitString "-" system);
      gpuTargetList = lib.concatStringsSep ";" settings.gpuTargets;

      fileNameOf =
        url:
        lib.replaceStrings (lib.attrNames upstream.urlDecodes) (lib.attrValues upstream.urlDecodes) (
          lib.last (lib.splitString "/" url)
        );

      # GPU kernel packages to install: each target (gfx1151) and its family (gfx115x).
      deviceSuffixes = lib.unique (
        lib.concatMap (target: [
          target
          "${lib.substring 0 (lib.stringLength target - 1) target}x"
        ]) settings.gpuTargets
      );

      isWantedPackage =
        name:
        let
          m = builtins.match upstream.devicePackagePattern name;
        in
        m == null || lib.elem (lib.head m) deviceSuffixes;

      # uv only applies index pins to direct dependencies, so every pinned package is listed
      # (without a version; vLLM's own requirements decide those).
      pinnedPackages = lib.concatMap (index: index.pins) upstream.indexes;

      # Where uv looks for packages. The lock app passes these settings as uv's config file.
      uvIndexSettings = {
        index-strategy = upstream.indexStrategy;
        index = map (index: { inherit (index) name url; }) upstream.indexes;
      };

      # The Python project uv resolves. `nix run .#lock` renders it to pyproject.toml.
      pythonProject = {
        project = {
          name = "vllm-rocm";
          version = "0.1.0";
          requires-python = "==${settings.python}.*";
          dependencies = [
            (if settings.vllm == "nightly" then "vllm" else "vllm==${settings.vllm}")
          ]
          ++ lib.remove "vllm" pinnedPackages
          ++ settings.extraPythonPackages;
        };
        tool.uv = uvIndexSettings // {
          package = false;
          environments = map (
            system: "sys_platform == 'linux' and platform_machine == '${cpuOf system}'"
          ) settings.systems;
          sources = lib.listToAttrs (
            lib.concatMap (
              index: map (package: lib.nameValuePair package { index = index.name; }) index.pins
            ) upstream.indexes
          );
        };
      };

      # Input for fillHashes: which locked files the flake installs.
      hashSettings = {
        devicePattern = upstream.devicePackagePattern;
        inherit deviceSuffixes;
        inherit (upstream) urlDecodes;
      };

      # vLLM's index publishes no hashes and uv records only the hashes an index publishes, so
      # the lock app adds a sha256 to every locked file this flake installs that lacks one. It
      # downloads them with `nix store prefetch-file` under the name fetchurl uses, so the build
      # finds them already in the Nix store. Hashes already in uv.lock are kept.
      fillHashes = builtins.toFile "fill-hashes.py" ''
        import base64
        import json
        import re
        import subprocess
        import sys
        import tomllib
        from pathlib import Path

        from packaging.tags import sys_tags
        from packaging.utils import InvalidWheelFilename, parse_wheel_filename

        lock_path, previous_path = Path(sys.argv[1]), Path(sys.argv[2])
        config = json.loads(Path(sys.argv[3]).read_text())
        device = re.compile(config["devicePattern"])
        supported = set(sys_tags())


        def file_name(url):
            name = url.rsplit("/", 1)[-1]
            for encoded, plain in config["urlDecodes"].items():
                name = name.replace(encoded, plain)
            return name


        def wanted(package):
            match = device.fullmatch(package["name"])
            return "virtual" not in package.get("source", {}) and (
                match is None or match.group(1) in config["deviceSuffixes"]
            )


        def compatible(wheel):
            try:
                tags = parse_wheel_filename(file_name(wheel["url"]))[3]
            except InvalidWheelFilename:
                return False
            return not tags.isdisjoint(supported)


        def installable(package):
            wheels = [w for w in package.get("wheels", []) if "url" in w and compatible(w)]
            sdist = package.get("sdist", {})
            return wheels or ([sdist] if "url" in sdist else [])


        def files(lock):
            for package in lock.get("package", []):
                yield from package.get("wheels", [])
                yield package.get("sdist", {})


        def known_hashes(path):
            if not path.is_file():
                return {}
            lock = tomllib.loads(path.read_text())
            return {f["url"]: f["hash"] for f in files(lock) if "url" in f and "hash" in f}


        def prefetch(url):
            print(f"lock: downloading {file_name(url)}", file=sys.stderr)
            result = subprocess.run(
                [
                    "nix", "--extra-experimental-features", "nix-command",
                    "store", "prefetch-file", "--json", "--hash-type", "sha256",
                    "--name", file_name(url), url,
                ],
                check=True,
                stdout=subprocess.PIPE,
                text=True,
            )
            sri = json.loads(result.stdout)["hash"]
            return "sha256:" + base64.b64decode(sri.removeprefix("sha256-")).hex()


        text = lock_path.read_text()
        lock = tomllib.loads(text)
        known = known_hashes(previous_path)
        for package in filter(wanted, lock.get("package", [])):
            for entry in installable(package):
                if "hash" not in entry:
                    url = entry["url"]
                    digest = known.get(url) or prefetch(url)
                    text = text.replace(f'url = "{url}"', f'url = "{url}", hash = "{digest}"', 1)
        lock_path.write_text(text)
      '';

      # `nix run .#lock` appends this line; evaluation refuses a uv.lock from other settings.
      fingerprintPrefix = "# flake-project-sha256: ";
      fingerprint = builtins.hashString "sha256" (
        builtins.toJSON { inherit pythonProject hashSettings; }
      );
      fingerprintLine = "${fingerprintPrefix}${fingerprint}";

      lockFile = ./uv.lock;
      hasLock = builtins.pathExists lockFile;
      uvLock =
        assert lib.assertMsg (lib.hasSuffix "${fingerprintLine}\n" (builtins.readFile lockFile))
          "uv.lock was not generated from the current `settings` in flake.nix (expected fingerprint ${fingerprint}); run `nix run .#lock`";
        lib.importTOML lockFile;

      pkgsFor = system: nixpkgs.legacyPackages.${system};

      pythonFor =
        pkgs:
        assert lib.assertMsg (pkgs ? ${pythonAttr}) "nixpkgs has no ${pythonAttr} for settings.python";
        pkgs.${pythonAttr};

      # Picks one distribution file per locked package for this system and Python: the most
      # specific compatible wheel, or the sdist when no wheel fits.
      lockedSourcesFor =
        pkgs:
        let
          python = pythonFor pkgs;
          platform = pkgs.stdenv.hostPlatform;
          libc = python.stdenv.cc.libc;
          # TheRock publishes plain linux_<cpu> wheels, which pyproject.nix does not accept.
          isPlatformCompatible =
            tag: tag == "linux_${platform.parsed.cpu.name}" || pypa.isPlatformTagCompatible platform libc tag;
          isCompatible =
            file:
            lib.any (pypa.isABITagCompatible python) file.abiTags
            && lib.any (pypa.isPythonTagCompatible python) file.languageTags
            && lib.any isPlatformCompatible file.platformTags;
          rank =
            file:
            if lib.elem "cp${versionTag}" file.abiTags then
              0
            else if lib.elem "abi3" file.abiTags then
              1
            else
              2;
          pick =
            package:
            let
              candidates = lib.filter (c: isCompatible c.parsed) (
                map (w: {
                  entry = w;
                  parsed = pypa.parseWheelFileName (fileNameOf w.url);
                }) (package.wheels or [ ])
              );
              best = lib.head (lib.sort (a: b: rank a.parsed < rank b.parsed) candidates);
              entry =
                if candidates != [ ] then
                  best.entry
                else
                  package.sdist
                    or (throw "uv.lock: no file of ${package.name} ${package.version} fits ${platform.system} with Python ${settings.python}");
              name = fileNameOf entry.url;
            in
            {
              inherit name;
              path = pkgs.fetchurl {
                inherit (entry) url;
                inherit name;
                sha256 = lib.removePrefix "sha256:" (
                  entry.hash or (throw "uv.lock: ${name} has no hash; run `nix run .#lock` to add it")
                );
              };
            };
        in
        map pick (lib.filter (p: !(p.source ? virtual) && isWantedPackage p.name) uvLock.package);

      lockedVersion =
        name: (lib.findFirst (p: p.name == name) (throw "uv.lock has no ${name}") uvLock.package).version;

      # All locked files installed into one site-packages, as pip would. The TheRock libraries
      # are $ORIGIN-linked across wheels and break under patchelf, so nothing is patched; system
      # libraries come from the wrapper's LD_LIBRARY_PATH instead.
      siteFor =
        pkgs:
        let
          python = pythonFor pkgs;
          installer = python.withPackages upstream.buildBackends;
          wheelhouse = pkgs.linkFarm "vllm-rocm-wheelhouse" (lockedSourcesFor pkgs);
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "vllm-rocm-site";
          version = lockedVersion "vllm";
          dontUnpack = true;
          dontConfigure = true;
          dontBuild = true;
          dontFixup = true;
          nativeBuildInputs = [ installer ];
          installPhase = ''
            runHook preInstall
            export HOME="$TMPDIR"
            site="$out/${python.sitePackages}"

            python -m pip install \
              --no-index --no-deps --no-build-isolation --disable-pip-version-check \
              --target "$site" \
              ${wheelhouse}/*
            test -f "$site/vllm/entrypoints/cli/main.py"

            for name in ${lib.escapeShellArgs upstream.unversionedSdkLibraries}; do
              dir="$site/${upstream.sdkCore}/lib"
              versioned="$(find "$dir" -maxdepth 1 -name "$name.so.*" -printf '%f\n' | sort | head -n1)"
              if [[ ! -e "$dir/$name.so" && -n "$versioned" ]]; then
                ln -s "$versioned" "$dir/$name.so"
              fi
            done
            ${lib.optionalString settings.patchAmdsmiApuMemory ''
              PYTHONPATH="$site" python ${strix-halo-vllm-toolbox}/scripts/patch_amdsmi.py
            ''}
            runHook postInstall
          '';
        };

      # Runs Python with the installed site, the host GPU and a hermetic environment.
      mkProgram =
        {
          pkgs,
          name,
          pythonArgs,
          args ? [ ],
        }:
        let
          python = pythonFor pkgs;
          site = "${siteFor pkgs}/${python.sitePackages}";
          sdkCore = "${site}/${upstream.sdkCore}";
          cc = pkgs.stdenv.cc;
          runtimeEnv = {
            PYTHONPATH = site;
            PYTHONNOUSERSITE = "1";
            CC = "${cc}/bin/cc";
            CXX = "${cc}/bin/c++";
            ROCM_PATH = sdkCore;
            HIP_PATH = sdkCore;
            HIP_DEVICE_LIB_PATH = "${sdkCore}/lib/llvm/amdgcn/bitcode";
            PYTORCH_ROCM_ARCH = gpuTargetList;
            GPU_ARCHS = gpuTargetList;
            LD_LIBRARY_PATH = lib.concatStringsSep ":" (
              map (dir: "${site}/${dir}") upstream.siteLibDirs
              ++ [ (lib.makeLibraryPath (upstream.runtimeLibraries pkgs)) ]
            );
          }
          // settings.env;
        in
        pkgs.writeShellApplication {
          inherit name runtimeEnv;
          runtimeInputs = [
            pkgs.coreutils
            cc
            pkgs.ninja
          ];
          # Variables in runtimeEnv already replace the host's values; clear the rest.
          text = ''
            unset ${lib.escapeShellArgs (lib.subtractLists (lib.attrNames runtimeEnv) settings.hostEnvToClear)}

            for device in ${lib.escapeShellArgs settings.devices} ${settings.renderNodeGlob}; do
              if [[ ! -r "$device" || ! -w "$device" ]]; then
                echo "${name}: no read/write access to $device; add your user to the group that owns it (usually render) and log in again" >&2
                exit 1
              fi
            done

            kernel="$(uname -r)"
            kernel="''${kernel%%-*}"
            if [[ "$(printf '%s\n' ${settings.minKernel} "$kernel" | sort -V | head -n1)" != ${settings.minKernel} ]]; then
              echo "${name}: kernel $kernel is older than ${settings.minKernel}; AMD does not support ROCm on RDNA 3.5 APUs below it" >&2
            fi

            exec ${lib.getExe python} ${pythonArgs} ${lib.escapeShellArgs args} "$@"
          '';
        };

      vllmModule = "-m vllm.entrypoints.cli.main";

      # `vllm serve` arguments for a profile in settings.models.
      serveArgs =
        profile:
        let
          option = name: profile.${name} or settings.serve.${name};
        in
        [
          "serve"
          profile.model
          "--host"
          settings.serve.host
          "--port"
          settings.serve.port
          "--gpu-memory-utilization"
          (option "gpuMemoryUtilization")
          "--max-num-seqs"
          (option "maxNumSeqs")
          "--max-model-len"
          (option "maxModelLen")
          "--attention-backend"
          (option "attentionBackend")
        ]
        ++ lib.optional (profile.trustRemoteCode or false) "--trust-remote-code"
        ++ lib.optional (profile.enforceEager or false) "--enforce-eager"
        ++ profile.extraArgs or [ ];

      # Renders pythonProject to pyproject.toml, runs `uv lock` in a scratch directory, adds the
      # missing hashes and writes uv.lock (plus the fingerprint) next to flake.nix. Extra
      # arguments go to `uv lock`, for example `nix run .#lock -- --upgrade` for a newer nightly.
      # The index settings are passed as uv's config file: uv then ignores the user's and system
      # uv.toml, and other UV_* variables from the host are cleared. (UV_NO_CONFIG would also
      # drop the index list from pyproject.toml, leaving only PyPI for unpinned packages.)
      mkLockApp =
        pkgs:
        let
          python = pythonFor pkgs;
          toml = pkgs.formats.toml { };
          lockEnv = {
            UV_PYTHON = lib.getExe python;
            UV_PYTHON_DOWNLOADS = "never";
            UV_CONFIG_FILE = toml.generate "uv.toml" uvIndexSettings;
          };
          hashPython = python.withPackages (ps: [ ps.packaging ]);
        in
        pkgs.writeShellApplication {
          name = "lock";
          runtimeInputs = [
            pkgs.uv
            pkgs.git
            pkgs.gnugrep
            pkgs.coreutils
          ];
          runtimeEnv = lockEnv;
          text = ''
            root="$PWD"
            if [[ ! -f "$root/flake.nix" ]]; then
              echo "lock: run this from the directory that contains flake.nix" >&2
              exit 1
            fi
            if ! command -v nix > /dev/null; then
              echo "lock: the nix command must be on PATH to download and hash the wheels" >&2
              exit 1
            fi

            for var in $(compgen -e); do
              case "$var" in
                ${lib.concatStringsSep "|" (lib.attrNames lockEnv)}) ;;
                UV_*) unset "$var" ;;
              esac
            done

            work="$(mktemp -d)"
            trap 'rm -rf "$work"' EXIT

            install -m 0644 ${toml.generate "pyproject.toml" pythonProject} "$work/pyproject.toml"
            previous=/dev/null
            if [[ -f "$root/uv.lock" ]]; then
              previous="$root/uv.lock"
              grep -v '^${fingerprintPrefix}' "$previous" > "$work/uv.lock" || true
            fi

            (cd "$work" && uv lock "$@")
            ${hashPython}/bin/${python.executable} ${fillHashes} "$work/uv.lock" "$previous" \
              ${builtins.toFile "hash-settings.json" (builtins.toJSON hashSettings)}

            { cat "$work/uv.lock"; echo "${fingerprintLine}"; } > "$root/uv.lock"
            if git -C "$root" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
              git -C "$root" add uv.lock
            fi
            echo "lock: wrote $root/uv.lock"
          '';
        };

      # Stand-in for every program until uv.lock exists, so `nix run .#vllm` and friends say what
      # to do instead of reporting a missing attribute.
      mkMissingLock =
        pkgs: name:
        pkgs.writeShellApplication {
          inherit name;
          text = ''
            echo "${name}: no uv.lock next to flake.nix yet; run \`nix run .#lock\` in that directory first" >&2
            exit 1
          '';
        };

      # Programs the flake provides, as arguments to the Python interpreter.
      programs = {
        vllm.pythonArgs = vllmModule;
        vllm-python.pythonArgs = "";
      }
      // lib.mapAttrs' (
        name: profile:
        lib.nameValuePair "serve-${name}" {
          pythonArgs = vllmModule;
          args = serveArgs profile;
        }
      ) settings.models;

      perSystem = lib.genAttrs settings.systems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          inherit pkgs;
          lock = mkLockApp pkgs;
          programs = lib.mapAttrs (
            name: program:
            if hasLock then mkProgram ({ inherit pkgs name; } // program) else mkMissingLock pkgs name
          ) programs;
        }
        // lib.optionalAttrs hasLock { site = siteFor pkgs; }
      );
    in
    {
      packages = lib.mapAttrs (
        _: sys:
        sys.programs
        // {
          default = sys.programs.vllm;
        }
        // lib.optionalAttrs hasLock { inherit (sys) site; }
      ) perSystem;

      apps = lib.mapAttrs (_: sys: {
        lock = {
          type = "app";
          program = lib.getExe sys.lock;
          meta.description = "Resolve vLLM's official ROCm wheels and write uv.lock";
        };
      }) perSystem;

      devShells = lib.mapAttrs (_: sys: {
        default = sys.pkgs.mkShell { packages = lib.attrValues sys.programs; };
      }) perSystem;
    };
}
