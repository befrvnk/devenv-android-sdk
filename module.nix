{
  pkgs,
  config,
  lib,
  ...
}:

let
  cfg = config.androidSdk;
  androidSdkDefaults = import ./android-sdk-defaults.nix;
  full = cfg.preset == "full";
  withNative = full || cfg.preset == "native";
  withEmulator = full || cfg.preset == "emulator";

  updateRepoJson = pkgs.callPackage ./tools/update-repo-json { bootstrap = cfg.repoJson; };

  # Google occasionally publishes Android SDK source ZIPs with duplicate entries
  # (for example source-37.0_r01.zip). nixpkgs' unzip setup hook uses
  # `unzip -qq`, which prompts before replacing existing files and fails in
  # non-interactive Nix builds. Scope a tiny unzip wrapper to androidenv so
  # deploy-androidpackages.nix still uses nixpkgs unchanged, but its unpackFile
  # calls overwrite duplicate ZIP entries non-interactively with `unzip -oqq`.
  androidEnvUnzip = pkgs.runCommand "${pkgs.unzip.name}-androidenv" { preferLocalBuild = true; } ''
    mkdir -p "$out/bin" "$out/nix-support"
    ln -s ${pkgs.unzip}/bin/* "$out/bin/"

    cat > "$out/nix-support/setup-hook" <<'EOF'
    unpackCmdHooks+=(_tryUnzip)
    _tryUnzip() {
        if ! [[ "$curSrc" =~ \.zip$ ]]; then return 1; fi

        # Keep nixpkgs' UTF-8 handling, but add -o so duplicate entries in
        # Google's Android SDK source ZIPs do not trigger an interactive prompt.
        LANG=en_US.UTF-8 unzip -oqq "$curSrc"
    }
    EOF
  '';

  latest = (lib.importJSON cfg.repoJson).latest;
  resolve = key: version: if version == "latest" then latest.${key} else version;
  versions = {
    platforms = map (resolve "platforms") cfg.platforms;
    buildTools = map (resolve "build-tools") cfg.buildTools;
    platformTools = resolve "platform-tools" cfg.platformTools;
    emulator = resolve "emulator" cfg.emulator;
    ndk = resolve "ndk" cfg.ndk;
    cmdlineTools = resolve "cmdline-tools" cfg.cmdLineTools;
    cmake = map (resolve "cmake") cfg.cmake;
  };
  primaryBuildTools = builtins.head versions.buildTools;
  sdkPaths =
    lib.optionals (cfg.tools != null) [
      "$ANDROID_HOME/tools"
      "$ANDROID_HOME/tools/bin"
    ]
    ++ [ "$ANDROID_HOME/platform-tools" ];
  sdkLibraries = [
    (lib.makeLibraryPath [
      pkgs.vulkan-loader
      pkgs.libGL
    ])
  ]
  ++ lib.optional (versions.buildTools != [ ]) "$ANDROID_HOME/build-tools/${primaryBuildTools}/lib64/"
  ++ lib.optional (
    cfg.includeNDK && pkgs.stdenv.hostPlatform.system == "x86_64-linux"
  ) "$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/lib/";

  # nixpkgs' androidenv adds 32-bit glibc, zlib and ncurses5 to every build-tools
  # package on x86_64-linux. Only build-tools <= 29 ship 32-bit host binaries;
  # newer releases only contain 32-bit Android device libraries, which
  # autoPatchelf never inspects. The i686 ncurses5 is not in cache.nixos.org, so
  # it would otherwise be compiled from source just to be ignored.
  buildToolsNeed32BitNcurses = lib.any (
    version: lib.toInt (lib.versions.major version) < 30
  ) versions.buildTools;
  include32BitNcurses =
    if cfg.buildTools32BitNcurses == null then
      buildToolsNeed32BitNcurses
    else
      cfg.buildTools32BitNcurses;
  drop32BitNcurses =
    pkgs.stdenv.hostPlatform.isLinux && pkgs.stdenv.hostPlatform.isx86_64 && !include32BitNcurses;

  androidEnvScopeOverrides =
    lib.optionalAttrs (cfg.fixDuplicateZipEntries && cfg.includeSources) {
      unzip = androidEnvUnzip;
    }
    # Only build-tools.nix uses pkgsi686Linux.ncurses5; stdenv ignores null inputs.
    // lib.optionalAttrs drop32BitNcurses {
      pkgsi686Linux = pkgs.pkgsi686Linux // {
        ncurses5 = null;
      };
    };

  androidEnvCallPackage = pkgs.newScope (
    androidEnvScopeOverrides
    // {
      callPackage = androidEnvCallPackage;
    }
  );

  androidEnvPkgs =
    pkgs
    // androidEnvScopeOverrides
    // {
      callPackage = androidEnvCallPackage;
    };

  androidEnv = pkgs.androidenv.override (
    {
      licenseAccepted = cfg.licenseAccepted;
    }
    // lib.optionalAttrs (androidEnvScopeOverrides != { }) {
      pkgs = androidEnvPkgs;
    }
  );

  androidSdkArgs = {
    repoJson = cfg.repoJson;
    cmdLineToolsVersion = versions.cmdlineTools;
    toolsVersion = resolve "tools" cfg.tools;
    platformToolsVersion = versions.platformTools;
    buildToolsVersions = versions.buildTools;
    includeEmulator = cfg.includeEmulator;
    emulatorVersion = versions.emulator;
    platformVersions = versions.platforms;
    includeSources = cfg.includeSources;
    includeSystemImages = cfg.includeSystemImages;
    systemImageTypes = cfg.systemImageTypes;
    abiVersions = cfg.abis;
    cmakeVersions = versions.cmake;
    includeNDK = cfg.includeNDK;
    ndkVersions = lib.optional cfg.includeNDK versions.ndk;
    useGoogleAPIs = cfg.useGoogleAPIs;
    useGoogleTVAddOns = cfg.useGoogleTVAddOns;
    includeExtras = cfg.includeExtras;
    extraLicenses = cfg.extraLicenses;
  };

  androidComposition = androidEnv.composeAndroidPackages androidSdkArgs;
  androidSdk = androidComposition.androidsdk;
  platformTools = androidComposition.platform-tools;

  repoJsonForChecks =
    if cfg.repoJsonWritablePath != null then cfg.repoJsonWritablePath else "${cfg.repoJson}";

  enterMetadataRoot =
    lib.optionalString (cfg.repoJsonWritablePath != null && !lib.hasPrefix "/" cfg.repoJsonWritablePath)
      ''
        cd -- "''${DEVENV_ROOT:?DEVENV_ROOT is required for relative Android SDK metadata paths}"
      '';

  repoJsonMetadataMode =
    if cfg.repoJsonWritablePath != null then "project-local writable" else "bundled/pinned read-only";

  # Tests run in this repository's flake checks, not in every consuming shell.
  checkSdkVersions = pkgs.callPackage ./tools/check-sdk-versions { doCheck = false; };
  gradleIntegration = pkgs.callPackage ./tools/gradle-integration { doCheck = false; };

  # Reference only the pinned .drv so shells do not build the checker until it is used.
  checkSdkVersionsDrv = builtins.unsafeDiscardOutputDependency checkSdkVersions.drvPath;

  checkSdkVersionsConfig = pkgs.writeText "check-sdk-versions-config.json" (
    builtins.toJSON {
      usedRepoJson = repoJsonForChecks;
      nixpkgsRepoJson = "${pkgs.path}/pkgs/development/mobile/androidenv/repo.json";
      metadataMode = repoJsonMetadataMode;
      metadataWritable = cfg.repoJsonWritablePath != null;
      configured = removeAttrs versions (
        lib.optional (!cfg.includeNDK) "ndk" ++ lib.optional (!cfg.includeEmulator) "emulator"
      );
    }
  );

  updateRepoScript =
    if cfg.repoJsonWritablePath == null then
      ''
        echo "This shell uses bundled/pinned Android SDK metadata (repoJsonWritablePath = null)."
        echo "The bundled repo.json comes from the pinned android-sdk input and is read-only."
        echo ""
        echo "To update this workflow, update this module's bundled repo.json upstream,"
        echo "then update the consuming project's pinned android-sdk input and reload the shell."
        echo ""
        echo "If you intentionally want project-local writable metadata instead, configure:"
        echo ""
        echo "  androidSdk.repoJson = ./nix/android-sdk/repo.json;"
        echo "  androidSdk.repoJsonWritablePath = \"nix/android-sdk/repo.json\";"
        exit 1
      ''
    else
      ''
        set -euo pipefail

        ${enterMetadataRoot}
        REPO_JSON=${lib.escapeShellArg cfg.repoJsonWritablePath}
        ANDROID_SDK_REPO_JSON="$REPO_JSON" ${updateRepoJson}/bin/update-repo-json
        echo ""
        echo "Commit the changed $REPO_JSON, then reload your devenv shell so Nix composes"
        echo "the SDK from the updated metadata."
        echo ""
        check-sdk-versions
      '';
in
{
  options.androidSdk = {
    enable = lib.mkEnableOption "project-controlled Android SDK from androidenv metadata";

    preset = lib.mkOption {
      type = lib.types.enum [
        "full"
        "minimal"
        "native"
        "emulator"
      ];
      default = "full";
      description = ''
        Default SDK components. Minimal provides platform, build, platform-tools
        and command-line packages. Native adds NDK and CMake; emulator adds the
        emulator and system images. Full retains the original module defaults.
        Explicit component options override the preset.
      '';
    };

    repoJson = lib.mkOption {
      type = lib.types.path;
      default = ./repo.json;
      description = ''
        Android SDK repository metadata used by androidenv.

        For project-local metadata, set this to a committed file such as
        ./nix/android-sdk/repo.json and set repoJsonWritablePath to the same
        path as a string.
      '';
    };

    repoJsonWritablePath = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      example = "nix/android-sdk/repo.json";
      description = ''
        Writable repository metadata path, relative to the project root, used by
        the update-android-sdk-repo script. Leave null to use the module's
        bundled read-only repo.json.
      '';
    };

    platforms = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = androidSdkDefaults.platforms;
      description = "Android platform versions to install.";
    };

    buildTools = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = androidSdkDefaults.buildTools;
      description = "Android build-tools versions to install.";
    };

    buildTools32BitNcurses = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      description = ''
        Whether build-tools on x86_64-linux depend on the 32-bit ncurses5 that
        nixpkgs' androidenv adds. It is not available from cache.nixos.org and
        is only needed by build-tools versions below 30, which ship 32-bit host
        binaries. null enables it only when such a version is configured.
      '';
    };

    platformTools = lib.mkOption {
      type = lib.types.str;
      default = androidSdkDefaults.platformTools;
      description = "Android platform-tools version to install.";
    };

    emulator = lib.mkOption {
      type = lib.types.str;
      default = androidSdkDefaults.emulator;
      description = "Android emulator version to install.";
    };

    ndk = lib.mkOption {
      type = lib.types.str;
      default = androidSdkDefaults.ndk;
      description = "Android NDK version to install.";
    };

    cmdLineTools = lib.mkOption {
      type = lib.types.str;
      default = androidSdkDefaults.cmdLineTools;
      description = "Android command line tools version to install.";
    };

    tools = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if full then androidSdkDefaults.tools else null;
      description = ''
        Legacy Android SDK tools version to install. Set to null to skip the
        deprecated tools package (and its JDK 8 and 32-bit library dependencies)
        when nothing uses $ANDROID_HOME/tools.
      '';
    };

    cmake = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optionals withNative androidSdkDefaults.cmake;
      description = "CMake versions to install.";
    };

    includeEmulator = lib.mkOption {
      type = lib.types.bool;
      default = withEmulator;
      description = "Whether to include the Android emulator.";
    };

    includeNDK = lib.mkOption {
      type = lib.types.bool;
      default = withNative;
      description = "Whether to include the Android NDK.";
    };

    includeSources = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to include Android platform sources.";
    };

    fixDuplicateZipEntries = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to patch androidenv's unzip setup hook when sources are enabled
        so Android SDK ZIPs with duplicate entries (such as Google's
        source-37.0_r01.zip) are unpacked non-interactively.
      '';
    };

    includeSystemImages = lib.mkOption {
      type = lib.types.bool;
      default = withEmulator;
      description = "Whether to include Android system images.";
    };

    systemImageTypes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "google_apis_playstore" ];
      description = "Android system image types to install.";
    };

    abis = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "x86_64" ];
      description = "Android system image ABIs to install.";
    };

    useGoogleAPIs = lib.mkOption {
      type = lib.types.bool;
      default = full;
      description = "Whether to include Google APIs add-ons.";
    };

    useGoogleTVAddOns = lib.mkOption {
      type = lib.types.bool;
      default = full;
      description = "Whether to include Google TV add-ons.";
    };

    includeExtras = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optional full "extras;google;gcm";
      description = "Android extras to install.";
    };

    extraLicenses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "android-sdk-preview-license"
        "android-googletv-license"
        "android-sdk-arm-dbt-license"
        "google-gdk-license"
        "intel-android-extra-license"
        "intel-android-sysimage-license"
        "mips-android-sysimage-license"
      ];
      description = "Additional Android SDK licenses to accept.";
    };

    licenseAccepted = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to accept Android SDK licenses for androidenv.";
    };

    setGradleAapt2Override = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to set Gradle's aapt2 override to the Nix-provided aapt2.";
    };

    addSdkPaths = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to add Android SDK tools to PATH in enterShell.";
    };

    composition = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      internal = true;
      default = androidComposition;
      defaultText = lib.literalMD "the androidenv composition built from these options";
      description = "The androidenv composition built from these options.";
    };

    gradleIntegration = {
      enable = lib.mkEnableOption "Gradle local.properties synchronization through a stable project-local SDK symlink";

      localPropertiesPath = lib.mkOption {
        type = lib.types.str;
        default = "local.properties";
        example = "android/local.properties";
        description = ''
          Path to the Gradle local.properties file. Relative paths are resolved
          from the devenv project root; absolute paths are also supported.
        '';
      };

      sdkLinkPath = lib.mkOption {
        type = lib.types.str;
        default = ".devenv/android-sdk";
        example = ".android/android-sdk";
        description = ''
          Path for the stable symlink to ANDROID_HOME. Relative paths are
          resolved from the devenv project root; absolute paths are also
          supported.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    packages = [
      androidSdk
      platformTools
    ];

    env = {
      ANDROID_HOME = "${androidSdk}/libexec/android-sdk";
      ANDROID_SDK_ROOT = "${androidSdk}/libexec/android-sdk";
    }
    // lib.optionalAttrs cfg.includeNDK {
      ANDROID_NDK_ROOT = "${androidSdk}/libexec/android-sdk/ndk-bundle";
    }
    // lib.optionalAttrs (cfg.setGradleAapt2Override && versions.buildTools != [ ]) {
      GRADLE_OPTS = lib.mkDefault "-Dorg.gradle.project.android.aapt2FromMavenOverride=${androidSdk}/libexec/android-sdk/build-tools/${primaryBuildTools}/aapt2";
    };

    scripts.check-sdk-versions.exec = ''
      set -euo pipefail
      ${enterMetadataRoot}

      if ! command -v nix-store >/dev/null 2>&1; then
        echo "check-sdk-versions: nix-store is required to build the pinned checker on first use." >&2
        exit 127
      fi

      realise_args=(--realise ${checkSdkVersionsDrv} --quiet --no-build-output)
      if [ -n "''${DEVENV_STATE:-}" ]; then
        mkdir -p "$DEVENV_STATE"
        realise_args+=(--add-root "$DEVENV_STATE/check-sdk-versions")
      fi

      check_sdk_versions_out="$(nix-store "''${realise_args[@]}")"
      exec "$check_sdk_versions_out/bin/check-sdk-versions" --config ${checkSdkVersionsConfig} "$@"
    '';

    scripts.update-android-sdk-repo.exec = updateRepoScript;

    enterShell = lib.mkMerge [
      (lib.mkIf cfg.addSdkPaths ''
        export PATH="$PATH:${lib.concatStringsSep ":" sdkPaths}"
        export LD_LIBRARY_PATH="''${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}${lib.concatStringsSep ":" sdkLibraries}"
        export ANDROID_USER_HOME="$(pwd)/.android"
        mkdir -p "$ANDROID_USER_HOME"
      '')
      (lib.mkIf (cfg.addSdkPaths && cfg.includeEmulator) ''
        export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
        mkdir -p "$ANDROID_AVD_HOME"
      '')
      (lib.mkIf cfg.gradleIntegration.enable ''
        ${gradleIntegration}/bin/sync-android-gradle-integration ${lib.escapeShellArg cfg.gradleIntegration.localPropertiesPath} ${lib.escapeShellArg cfg.gradleIntegration.sdkLinkPath}
      '')
    ];
  };
}
