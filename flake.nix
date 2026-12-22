{
  description = "Reusable devenv module for project-controlled Android SDK metadata";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      devenvModules.default = import ./module.nix;

      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          androidSdkDefaults = import ./android-sdk-defaults.nix;
          sdkVersionReportConfiguredJson = pkgs.writeText "sdk-version-report-configured.json" (
            builtins.toJSON {
              platforms = androidSdkDefaults.platforms;
              buildTools = androidSdkDefaults.buildTools;
              platformTools = androidSdkDefaults.platformTools;
              emulator = androidSdkDefaults.emulator;
              ndk = androidSdkDefaults.ndk;
              cmdlineTools = androidSdkDefaults.cmdLineTools;
              cmake = androidSdkDefaults.cmake;
            }
          );

          androidRepoRuby = pkgs.ruby.withPackages (
            rubyPackages: with rubyPackages; [
              curb
              nokogiri
              slop
            ]
          );

          gradleIntegration = pkgs.callPackage ./tools/gradle-integration { };

          generateSdkVersionReport = pkgs.writeShellApplication {
            name = "generate-sdk-version-report";
            text = ''
              exec ${self.packages.${system}.check-sdk-versions}/bin/generate-sdk-version-report \
                --configured-json ${sdkVersionReportConfiguredJson} \
                "$@"
            '';
          };

          updateRepoJson = pkgs.writeShellApplication {
            name = "update-repo-json";
            runtimeInputs = [
              pkgs.coreutils
              androidRepoRuby
            ];
            text = ''
              repo_json="''${ANDROID_SDK_REPO_JSON:-repo.json}"

              if [ ! -f "$repo_json" ]; then
                echo "Android SDK repo metadata does not exist: $repo_json" >&2
                echo "Set ANDROID_SDK_REPO_JSON to update a different path." >&2
                exit 1
              fi

              mkdir -p "$(dirname "$repo_json")"
              chmod u+w "$repo_json"

              tmp="$(mktemp)"
              trap 'rm -f "$tmp"' EXIT

              echo "Updating Android SDK metadata from Google into $repo_json..."
              ruby -e 'load "${pkgs.path}/pkgs/development/mobile/androidenv/update.rb"' -- \
                --packages repo://repository#2-3 \
                --images image://google_apis_playstore#2-3 \
                --addons repo://addon#2-3 \
                --input "$repo_json" \
                --output "$tmp"

              mv "$tmp" "$repo_json"
              trap - EXIT

              echo "✓ Updated $repo_json"
            '';
          };
        in
        {
          repo-json = pkgs.runCommand "android-sdk-repo-json" { } ''
            cp ${./repo.json} $out
          '';

          check-sdk-versions = pkgs.callPackage ./tools/check-sdk-versions { };

          gradle-integration = gradleIntegration;

          generate-sdk-version-report = generateSdkVersionReport;

          update-repo-json = updateRepoJson;

          default = self.packages.${system}.repo-json;
        }
      );

      apps = forAllSystems (system: {
        update-repo-json = {
          type = "app";
          program = "${self.packages.${system}.update-repo-json}/bin/update-repo-json";
          meta.description = "Update repo.json from Google's Android SDK repository metadata";
        };

        generate-sdk-version-report = {
          type = "app";
          program = "${self.packages.${system}.generate-sdk-version-report}/bin/generate-sdk-version-report";
          meta.description = "Generate an Android SDK version report for metadata update PRs";
        };
      });

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          lib = nixpkgs.lib;

          evalAndroidSdkModule =
            modulePkgs: androidSdk:
            (lib.evalModules {
              specialArgs = {
                pkgs = modulePkgs;
              };
              modules = [
                (
                  { lib, ... }:
                  {
                    options = {
                      packages = lib.mkOption {
                        type = lib.types.anything;
                        default = [ ];
                      };
                      env = lib.mkOption {
                        type = lib.types.anything;
                        default = { };
                      };
                      scripts = lib.mkOption {
                        type = lib.types.anything;
                        default = { };
                      };
                      enterShell = lib.mkOption {
                        type = lib.types.lines;
                        default = "";
                      };
                    };
                  }
                )
                self.devenvModules.default
                { inherit androidSdk; }
              ];
            }).config;

          evalGradleIntegrationModule =
            enabled:
            (evalAndroidSdkModule pkgs {
              enable = true;
              addSdkPaths = false;
              gradleIntegration.enable = enabled;
            }).enterShell;

          checkSdkMetadata =
            name: settings:
            let
              evaluated = evalAndroidSdkModule pkgs settings;
              sdk = evaluated.androidSdk;
              repo = lib.importJSON sdk.repoJson;
              checker = pkgs.writeShellScript "check-sdk-versions" evaluated.scripts.check-sdk-versions.exec;
              # Exercise the generated config without invoking Nix from inside a build.
              realiseChecker = pkgs.writeShellScriptBin "nix-store" ''
                echo ${self.packages.${system}.check-sdk-versions}
              '';
              requirePackage =
                path:
                lib.assertMsg (lib.hasAttrByPath path repo) "Missing SDK metadata: ${lib.concatStringsSep "." path}";
            in
            assert
              sdk.tools == null
              || requirePackage [
                "packages"
                "tools"
                sdk.tools
              ];
            assert lib.all (
              extra:
              requirePackage [
                "extras"
                extra
              ]
            ) sdk.includeExtras;
            assert lib.all (
              platform:
              (
                !sdk.includeSources
                || requirePackage [
                  "packages"
                  "sources"
                  platform
                ]
              )
              && (
                !sdk.includeSystemImages
                || lib.all (
                  type:
                  lib.all (
                    abi:
                    requirePackage [
                      "images"
                      platform
                      type
                      abi
                    ]
                  ) sdk.abis
                ) sdk.systemImageTypes
              )
            ) sdk.platforms;
            pkgs.runCommand name { nativeBuildInputs = [ realiseChecker ]; } ''
              ${checker} --strict --google-url=""
              touch $out
            '';

          # androidenv adds 32-bit libraries to build-tools on x86_64-linux only.
          linuxPkgs = import nixpkgs {
            system = "x86_64-linux";
            config.allowUnfree = true;
          };
          evalLinuxBuildTools =
            buildTools:
            (evalAndroidSdkModule linuxPkgs {
              enable = true;
              inherit buildTools;
              tools = null;
            }).androidSdk.composition.build-tools;
          hasI686Ncurses5 =
            drv:
            lib.elem linuxPkgs.pkgsi686Linux.ncurses5.drvPath (
              map (input: input.drvPath or null) drv.buildInputs
            );
          modernLinuxBuildTools = evalLinuxBuildTools [ "37.0.0" ];
          latestSdk = evalAndroidSdkModule linuxPkgs {
            enable = true;
            buildTools = [ "latest" ];
            tools = null;
          };
          latestBuildTools = (lib.importJSON ./repo.json).latest.build-tools;
          legacyLinuxBuildTools = evalLinuxBuildTools [
            "37.0.0"
            "29.0.3"
          ];

          disabledGradleIntegrationEnterShell = evalGradleIntegrationModule false;
          enabledGradleIntegrationEnterShell = evalGradleIntegrationModule true;
          disabledGradleIntegrationScript = pkgs.writeShellScript "disabled-gradle-integration-enter-shell" disabledGradleIntegrationEnterShell;
          enabledGradleIntegrationScript = pkgs.writeShellScript "enabled-gradle-integration-enter-shell" enabledGradleIntegrationEnterShell;
        in
        {
          repo-json-valid =
            pkgs.runCommand "android-sdk-repo-json-valid" { nativeBuildInputs = [ pkgs.jq ]; }
              ''
                jq -e '
                  type == "object"
                  and has("addons")
                  and has("extras")
                  and has("images")
                  and has("latest")
                  and has("licenses")
                  and has("packages")
                ' ${./repo.json} > /dev/null

                cp ${./repo.json} $out
              '';

          check-sdk-versions = self.packages.${system}.check-sdk-versions;

          sdk-defaults = checkSdkMetadata "android-sdk-defaults" { enable = true; };

          latest-build-tools =
            assert lib.hasSuffix "/build-tools/${latestBuildTools}/aapt2" latestSdk.env.GRADLE_OPTS;
            assert lib.hasInfix "/build-tools/${latestBuildTools}/lib64/" latestSdk.enterShell;
            pkgs.runCommand "android-sdk-latest-build-tools" { } "touch $out";

          # build-tools >= 30 have no 32-bit host binaries, so the uncached i686
          # ncurses5 is dropped unless an older build-tools version is configured.
          build-tools-i686-ncurses =
            assert !lib.any hasI686Ncurses5 modernLinuxBuildTools;
            assert lib.all hasI686Ncurses5 legacyLinuxBuildTools;
            pkgs.runCommand "android-sdk-build-tools-i686-ncurses" { } "touch $out";

          gradle-integration =
            assert disabledGradleIntegrationEnterShell == "";
            assert lib.hasInfix "sync-android-gradle-integration" enabledGradleIntegrationEnterShell;
            pkgs.runCommand "android-sdk-gradle-integration-tests"
              {
                nativeBuildInputs = [
                  pkgs.coreutils
                  pkgs.gnugrep
                  self.packages.${system}.gradle-integration
                ];
              }
              ''
                project_root="$TMPDIR/project"
                android_home="$TMPDIR/fake-android-sdk"
                mkdir -p "$project_root" "$android_home"

                DEVENV_ROOT="$project_root" ANDROID_HOME="$android_home" \
                  ${disabledGradleIntegrationScript}
                test ! -e "$project_root/.devenv/android-sdk"
                test ! -e "$project_root/local.properties"

                DEVENV_ROOT="$project_root" ANDROID_HOME="$android_home" \
                  ${enabledGradleIntegrationScript}
                test -L "$project_root/.devenv/android-sdk"
                test "$(readlink "$project_root/.devenv/android-sdk")" = "$android_home"
                grep -Fx "sdk.dir=$project_root/.devenv/android-sdk" \
                  "$project_root/local.properties" > /dev/null

                touch $out
              '';

          workflows =
            pkgs.runCommand "github-workflows-valid"
              {
                nativeBuildInputs = [
                  pkgs.actionlint
                  pkgs.findutils
                  pkgs.shellcheck
                ];
              }
              ''
                mapfile -d "" workflow_files < <(
                  find ${./.github/workflows} -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z
                )

                if [ "''${#workflow_files[@]}" -eq 0 ]; then
                  echo "No GitHub Actions workflow files found." >&2
                  exit 1
                fi

                actionlint "''${workflow_files[@]}"
                touch $out
              '';
        }
        // lib.optionalAttrs (system == "x86_64-linux") {
          # Builds build-tools without the i686 ncurses5 and runs their dynamically linked tools.
          build-tools-x86_64-linux =
            let
              buildTools = builtins.head modernLinuxBuildTools;
              buildToolsDir = "${buildTools}/libexec/android-sdk/build-tools/37.0.0";
            in
            pkgs.runCommand "android-sdk-build-tools-x86_64-linux" { } ''
              ${buildToolsDir}/aapt2 version
              ${buildToolsDir}/llvm-rs-cc --version
              touch $out
            '';
        }
      );
    };
}
