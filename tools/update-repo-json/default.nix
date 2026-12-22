{
  writeShellApplication,
  coreutils,
  jq,
  ruby,
  path,
  lib,
  bootstrap ? null,
  repoRuby ? ruby.withPackages (gems: [
    gems.curb
    gems.nokogiri
    gems.slop
  ]),
}:
writeShellApplication {
  name = "update-repo-json";
  runtimeInputs = [
    coreutils
    jq
    repoRuby
  ];
  text = ''
    repo_json="''${ANDROID_SDK_REPO_JSON:-repo.json}"
    if [[ -L "$repo_json" ]]; then
      repo_json="$(realpath -e -- "$repo_json")"
    fi
    input="$repo_json"
    ${lib.optionalString (bootstrap != null) ''
      if [[ ! -e "$input" ]]; then
        input=${lib.escapeShellArg "${bootstrap}"}
        mkdir -p -- "$(dirname -- "$repo_json")"
      fi
    ''}
    if [[ ! -f "$input" ]]; then
      echo "Android SDK repo metadata does not exist or is not a file: $input" >&2
      exit 1
    fi

    tmp="$(mktemp -- "$repo_json.tmp.XXXXXXXX")"
    trap 'rm -f -- "$tmp"' EXIT
    echo "Updating Android SDK metadata from Google into $repo_json..."
    ruby -e 'load "${path}/pkgs/development/mobile/androidenv/update.rb"' -- \
      --packages repo://repository#2-3 \
      --images image://google_apis_playstore#2-3 \
      --addons repo://addon#2-3 \
      --input "$input" \
      --output "$tmp"

    if ! jq -es -f ${./validate.jq} -- "$tmp" >/dev/null; then
      echo "Invalid Android SDK metadata; leaving $repo_json unchanged." >&2
      exit 1
    fi
    chmod --reference="$input" -- "$tmp"
    chmod u+w -- "$tmp"
    mv -T -- "$tmp" "$repo_json"
    trap - EXIT
    echo "Updated $repo_json"
  '';
}
