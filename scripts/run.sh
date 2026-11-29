#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/runtime.sh"

ensure_junimo_stopped() {
  stop_junimo_instances || return 1
  if [[ -n "$(backend_listeners)" ]]; then
    echo "Port 44832 is still occupied; refusing to reuse an unknown backend." >&2
    return 1
  fi

}

start_junimo() {
  local app_dir="$1" attempt
  open -n "$app_dir" || return 1
  for ((attempt = 0; attempt < 100; attempt++)); do
    if verify_junimo_runtime "$app_dir"; then
      echo "Junimo restarted:"
      junimo_processes
      return 0
    fi
    sleep 0.1
  done
  echo "Junimo restart failed: expected one app and its bundled backend on port 44832." >&2
  junimo_processes >&2
  return 1
}

install_junimo() {
  local built_app="$1" installed_app="$2" stage
  if [[ -e "$installed_app" ]] &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$installed_app/Contents/Info.plist" 2>/dev/null)" != local.junimo.shell ]]; then
    echo "Refusing to replace an unrelated bundle at $installed_app." >&2
    return 1
  fi
  stage="$(mktemp -d "$(dirname "$installed_app")/.junimo-install.XXXXXX")"
  if ! ditto "$built_app" "$stage/Junimo.app" ||
    ! codesign --verify --deep --strict "$stage/Junimo.app" ||
    ! ensure_junimo_stopped; then
    rm -rf "$stage"
    return 1
  fi
  if [[ -e "$installed_app" ]]; then
    if ! mv "$installed_app" "$stage/Previous.app"; then
      echo "Could not move the previous installation. Staged files are in $stage." >&2
      return 1
    fi
  fi
  if mv "$stage/Junimo.app" "$installed_app" && start_junimo "$installed_app"; then
    rm -rf "$stage"
    return 0
  fi
  if ensure_junimo_stopped; then
    if [[ ! -e "$installed_app" ]] || mv "$installed_app" "$stage/Failed.app"; then
      if [[ -d "$stage/Previous.app" ]] && mv "$stage/Previous.app" "$installed_app"; then
        echo "Restored the previous installation." >&2
        start_junimo "$installed_app" || true
      elif [[ -d "$stage/Previous.app" ]]; then
        echo "Could not restore the previous installation automatically." >&2
      fi
    fi
  fi
  echo "Installation failed. Staged files are in $stage." >&2
  return 1
}

main() {
  local app_dir
  if [[ "$#" -gt 1 || ("$#" -eq 1 && "$1" != --install) ]]; then
    echo "Usage: scripts/run.sh [--install]" >&2
    return 2
  fi
  app_dir="$("$ROOT_DIR/scripts/build_app.sh")"
  if [[ "$#" -eq 1 ]]; then
    install_junimo "$app_dir" /Applications/Junimo.app
  else
    ensure_junimo_stopped && start_junimo "$app_dir"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
