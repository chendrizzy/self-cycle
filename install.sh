#!/usr/bin/env bash
# Link this checkout so Claude Code (and, when their skill dirs already exist,
# agents / Cursor) see /self-cycle, /self-compact, and /self-refresh.
#
# Idempotent: a correct link or an already-installed copy of this package is
# left alone. A foreign file is not overwritten.
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
rc=0

same_path() {
  local a b
  a="$(realpath "$1" 2>/dev/null)" || return 1
  b="$(realpath "$2" 2>/dev/null)" || return 1
  [[ -n "$a" && "$a" == "$b" ]]
}

# dest -> src. Replaces a dangling symlink; never replaces a live foreign path.
link_skill() {
  local dest="$1" src="$2"
  if [[ -L "$dest" && ! -e "$dest" ]]; then
    rm -f "$dest"
  fi
  if [[ -e "$dest" || -L "$dest" ]]; then
    if same_path "$dest" "$src"; then
      echo "ok $dest"
      return 0
    fi
    echo "skip $dest — already exists and is not this checkout" >&2
    return 1
  fi
  ln -s "$src" "$dest"
  echo "linked $dest -> $src"
}

# One skills root. If self-cycle is already a copy of this package (npx dump),
# leave that tree and point the slash wrappers at IT so the root stays one version.
install_root() {
  local root="$1"
  local dest="$root/self-cycle"
  local engine="$REPO"
  mkdir -p "$root" || { echo "cannot create $root" >&2; return 1; }

  if [[ -L "$dest" && ! -e "$dest" ]]; then
    rm -f "$dest"
  fi
  if [[ -e "$dest" || -L "$dest" ]]; then
    if same_path "$dest" "$REPO"; then
      echo "ok $dest"
    elif [[ -f "$dest/selfcycle.sh" && -d "$dest/self-compact" && -d "$dest/self-refresh" ]]; then
      engine="$(realpath "$dest")"
      echo "ok $dest (existing package)"
    else
      echo "skip $dest — already exists and is not this checkout" >&2
      return 1
    fi
  else
    ln -s "$REPO" "$dest"
    echo "linked $dest -> $REPO"
  fi
  link_skill "$root/self-compact" "$engine/self-compact" || return 1
  link_skill "$root/self-refresh" "$engine/self-refresh" || return 1
}

install_root "$HOME/.claude/skills" || rc=1

for extra in "$HOME/.agents/skills" "$HOME/.cursor/skills"; do
  if [[ -d "$extra" ]]; then
    install_root "$extra" || rc=1
  fi
done

echo "slash skills: $HOME/.claude/skills/{self-cycle,self-compact,self-refresh}"
exit "$rc"
