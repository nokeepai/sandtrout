# Sourced by the test scripts (bash and zsh) that run the app on a data folder of their own and delete it.

# refuse_own_folder FOLDER [SUFFIX]: says why and fails if FOLDER is, is in, or holds a data folder of the app or the
# home folder. Folders are compared, not spellings: a link to one counts, and so does another case on a Mac.
# SUFFIX ("-mem") is the one kind of folder the caller may use.
refuse_own_folder() {
  _folder=${1%/}
  case "$_folder/" in
    /) echo "refusing an empty data folder or /"; return 1 ;;
    */../*|*/./*) echo "refusing $1: write it without . and .."; return 1 ;;
    /*) ;;
    *) echo "refusing $1: it must be a whole path"; return 1 ;;
  esac
  if _holds "$_folder" "$HOME"; then echo "refusing $1: your home folder is in it"; return 1; fi
  for _name in .sandtrout .tako .hyperterm; do # rebrand:keep: old names are links to the data, or hold it still
    for _suffix in "" -dev -mem; do
      if [ -n "$_suffix" ] && [ "$_suffix" = "${2:-}" ]; then continue; fi
      if _holds "$_folder" "$HOME/$_name$_suffix" || _holds "$HOME/$_name$_suffix" "$_folder"; then
        echo "refusing $1: it is the app's own data (~/$_name$_suffix)"
        return 1
      fi
    done
  done
}

# Whether $2 is the folder $1 or somewhere in it.
_holds() {
  _outer=$(_real "$1") _inner=$(_real "$2")
  # For what doesn't exist yet, only the spelling is there to compare.
  case "$(printf '%s/' "$_inner" | tr '[:upper:]' '[:lower:]')" in
    "$(printf '%s/' "$_outer" | tr '[:upper:]' '[:lower:]')"*) return 0 ;;
  esac
  while [ -n "$_inner" ]; do
    [ "$_inner" -ef "$_outer" ] && return 0
    _inner=${_inner%/*}
  done
  return 1
}

# The path without links. The last parts may not exist yet; a link that leads nowhere is followed all the same.
_real() {
  if [ -d "$1" ]; then (cd -P "$1" && pwd -P); return; fi
  if [ -L "$1" ]; then
    _target=$(readlink "$1")
    case "$_target" in /*) ;; *) _target=$(dirname "$1")/$_target ;; esac
    # Once only: a link to itself would never end.
    if [ -L "$_target" ]; then printf '%s\n' "$_target"; else _real "$_target"; fi
    return
  fi
  if [ "$1" = / ]; then echo /; return; fi
  _parent=$(_real "$(dirname "$1")")
  printf '%s/%s\n' "${_parent%/}" "$(basename "$1")"
}
