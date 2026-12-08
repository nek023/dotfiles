#!/bin/bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  rex-settings.sh export [--file PATH]
  rex-settings.sh import [--file PATH] [--client LABEL_OR_ID] [--dry-run]

Default profile: home/.config/rex/settings.json in the dotfiles repository.
Export includes saved Rex for Mac GUI preferences. Import requires Remote Control
in the local Rex app. Use --dry-run to validate without applying anything.
EOF
}

fail() {
  printf 'rex-settings: %s\n' "$*" >&2
  exit 1
}

setting_specs() {
  cat <<'EOF'
interface.active_panes.active_border showsActivePaneBorder boolean
interface.active_panes.active_border_color activePaneBorderColor string
interface.toolbar.layout - string
notifications.overview.position notificationPosition string
themes.light.palette lightThemeID string
themes.dark.palette darkThemeID string
themes.light.extended_palette lightUsesExtendedThemePalette boolean
themes.dark.extended_palette darkUsesExtendedThemePalette boolean
interface.panes.density paneDensity string
terminal.typography.font terminalFontName string
terminal.typography.size terminalFontPointSize number
terminal.typography.style terminalFontStyle string
terminal.advanced_fonts.fallback_fonts terminalFallbackFontNames string
terminal.advanced_fonts.ligatures terminalAllowsLigatures boolean
terminal.advanced_fonts.smoothing terminalFontSmoothing boolean
terminal.keyboard.option terminalOptionKeyBehavior string
terminal.colors.contrast terminalImproveTextContrast boolean
terminal.colors.palette terminalUseThemePalette boolean
terminal.cursor.style terminalCursorStyle string
terminal.cursor.force terminalCursorStyleForced boolean
terminal.scrolling.smooth terminalSmoothScrolling boolean
terminal.selection.copy_on_select terminalCopyOnSelect boolean
terminal.selection.corners terminalSelectionRoundedCorners boolean
terminal.titles.prefer_generated prefersGeneratedTitles boolean
EOF
}

validate_settings() {
  jq -ces --argjson types "$setting_types" '
    def valid($kind):
      type == $kind and
      (if type == "number" then isfinite and . > 0
       elif type == "string" then test("\\S")
       else true end);

    if length != 1 or (.[0] | type) != "object" or (.[0] | length) == 0 then
      error("expected a non-empty JSON object of Rex settings")
    else
      .[0] | with_entries(
        .key as $key |
        ($types[$key] // error("unsupported Rex setting: \($key)")) as $kind |
        if .value | valid($kind) then .
        else error("invalid \($kind) value for \($key)") end
      )
    end
  ' "$@"
}

plist_value() {
  /usr/bin/plutil -extract "Workspace\\.$2" raw -n -o - "$1" 2>/dev/null
}

collect_settings() {
  local plist="$1" action preference kind stored_type value tab_style sidebar
  while read -r action preference kind; do
    # Keep theme keys valid on import for profiles exported before this filter.
    [[ "$preference" != "-" && "$action" != themes.* ]] || continue
    # Unrelated preference keys may contain plist data that JSON cannot represent.
    stored_type=$(/usr/bin/plutil -type "Workspace\\.$preference" "$plist" 2>/dev/null) || continue
    if [[ "$action" == terminal.advanced_fonts.fallback_fonts && "$stored_type" == array ]]; then
      /usr/bin/plutil -extract "Workspace\\.$preference" json -o - "$plist" |
        jq -c --arg key "$action" 'select(length > 0) | {key: $key, value: join(", ")}' || return 1
      continue
    fi
    value=$(plist_value "$plist" "$preference")
    [[ -n "$value" ]] || continue
    jq -cn --arg key "$action" --arg value "$value" --arg stored "$stored_type" --arg kind "$kind" '
      {key: $key, value: (
        if $stored == "string" and $kind == "number" then $value | tonumber
        elif $stored == "string" and $key == "notifications.overview.position" then $value | gsub("-"; "_")
        elif $stored == "string" and $key == "terminal.keyboard.option" then
          {
            automatic: "automatic",
            composesText: "composes_characters",
            actsAsAlt: "sends_alt",
            leftActsAsAlt: "left_sends_alt",
            rightActsAsAlt: "right_sends_alt"
          }[$value] // error("unrecognized Option key setting: \($value)")
        elif $stored == "string" then $value
        elif $stored == "bool" or $stored == "integer" or $stored == "float" then $value | fromjson
        else error("unsupported plist type for \($key): \($stored)") end
      )}
    '
  done <<< "$(setting_specs)"

  tab_style=$(plist_value "$plist" tabStyle || true)
  sidebar=$(plist_value "$plist" sidebarPosition || true)
  case "$tab_style:$sidebar" in
    horizontal:*) value=above ;;
    vertical:left|vertical:right) value=$sidebar ;;
    *) return 0 ;;
  esac
  jq -cn --arg value "$value" '{key: "interface.toolbar.layout", value: $value}'
}

export_settings() (
  local destination="$1" preferences temporary_output=
  if [[ -L "$destination" ]]; then
    destination=$(/bin/realpath "$destination") || fail "cannot resolve the profile symlink"
  fi
  [[ ! -d "$destination" ]] || fail "profile path is a directory: $destination"
  preferences=$(mktemp "${TMPDIR:-/tmp}/rex-settings.XXXXXXXX")
  trap 'rm -f -- "$preferences"; if [[ -n "$temporary_output" ]]; then rm -f -- "$temporary_output"; fi' EXIT
  /usr/bin/defaults export com.superlogical.rex - > "$preferences"
  /usr/bin/plutil -lint -s "$preferences"
  mkdir -p -- "$(dirname "$destination")"
  temporary_output=$(mktemp "$(dirname "$destination")/.rex-settings.XXXXXXXX")
  collect_settings "$preferences" | jq -s 'from_entries' | validate_settings |
    jq -S . > "$temporary_output"
  mv -f -- "$temporary_output" "$destination"
  printf 'Exported %s settings to %s\n' "$(jq 'length' "$destination")" "$destination"
)

find_rex() {
  local helper='Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex' executable
  for executable in "/Applications/$helper" "$HOME/Applications/$helper"; do
    if [[ -x "$executable" ]]; then
      printf '%s\n' "$executable"
      return
    fi
  done
  command -v rex || fail "Rex CLI not found. Install Rex for Mac first."
}

import_settings() {
  local settings executable client client_id actions plan action arguments
  settings=$(validate_settings "$file")
  executable=$(find_rex)
  local -a rex=("$executable" --autostart=false -S "$HOME/Library/Application Support/rex/server.sock")
  client=$("${rex[@]}" client ls --json | jq -ce --arg selector "$client_selector" '
    [.clients[] | select(
      .connection_state == "connected" and .info.kind == "app" and
      .info.platform == "macos" and .principal.transport == "unix" and
      ($selector == "" or .info.label == $selector or .client_id == $selector)
    )] |
    if length == 1 then .[0]
    elif length == 0 then error("no matching local Mac Rex client; open Rex and check the client label")
    else error("more than one local Mac Rex client; select one with --client") end
  ')
  client_id=$(jq -er '.client_id' <<< "$client")
  rex+=(-C "$client_id")
  actions=$("${rex[@]}" actions --json)
  plan=$(jq -ner --argjson settings "$settings" --argjson actions "$actions" '
    ($actions.actions | map({key: .name, value: .args.properties.value}) | from_entries) as $schemas |
    $settings | to_entries | map(
      ("client.setting." + .key) as $name |
      $schemas[$name] as $schema |
      .value as $value |
      ($value | type) as $kind |
      if $schema.type == $kind or
         ($schema.type == "integer" and $kind == "number" and ($value | floor) == $value) then
        if $schema.enum and ($schema.enum | index($value)) == null then
          error("target Rex does not accept \($value | tojson) for \(.key)")
        else "\($name)\t\({value: $value} | tojson)" end
      else error("target Rex does not support setting \(.key) to a \($kind)") end
    ) | .[]
  ')

  printf 'Target: %s\n' "$(jq -r '.info.label // .client_id' <<< "$client")"
  while IFS=$'\t' read -r action arguments; do
    if [[ "$dry_run" == true ]]; then
      printf 'Would set %s %s\n' "$action" "$arguments"
    else
      "${rex[@]}" do "$action" --args "$arguments" >/dev/null ||
        fail "could not apply $action; any settings already applied are listed above"
      printf 'Applied %s\n' "$action"
    fi
  done <<< "$plan"
}

case "${1:-}" in
  export|import) operation=$1; shift ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 1 ;;
esac

file=
client_selector=
dry_run=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --file)
      [[ $# -ge 2 && -n "$2" ]] || fail "--file requires a path"
      file=$2
      shift 2
      ;;
    --client)
      [[ "$operation" == import && $# -ge 2 && -n "$2" ]] || fail "--client requires a label or ID for import"
      client_selector=$2
      shift 2
      ;;
    --dry-run)
      [[ "$operation" == import ]] || fail "--dry-run is for import"
      dry_run=true
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done

[[ "$(uname -s)" == Darwin ]] || fail "Rex for Mac is required"
command -v jq >/dev/null || fail "jq is required"
if [[ -z "$file" ]]; then
  script=$(/bin/realpath "$0")
  repo=$(cd "$(dirname "$script")/.." && pwd -P)
  file="$repo/home/.config/rex/settings.json"
elif [[ "$file" == "~/"* ]]; then
  file="$HOME/${file:2}"
fi
[[ "$file" == /* ]] || file="$PWD/$file"

setting_types=$(setting_specs | jq -Rn '
  reduce inputs as $line ({}; ($line | split(" ")) as $fields | .[$fields[0]] = $fields[2])
')
case "$operation" in
  export) export_settings "$file" ;;
  import) import_settings ;;
esac
