#!/bin/zsh
# Copies ffmpeg and every non-system library it needs into an app bundle and rewrites
# the load paths, so the app runs without Homebrew.   bundle_ffmpeg.sh <ffmpeg> <App>/Contents
set -euo pipefail
src=${1:A}; contents=$2
helpers=$contents/Helpers; libs=$contents/Frameworks
mkdir -p "$helpers" "$libs"

deps() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -v -e '^/usr/lib/' -e '^/System/' || true; }

typeset -A copied          # library file name → 1
add() {                    # $1 = original file, $2 = its copy, $3 = path prefix used to load its libraries
  local dep real name
  chmod u+w "$2"
  for dep in $(deps "$1"); do
    name=${dep:t}
    [[ $name == ${2:t} ]] && continue          # a library's first entry is its own id
    case $dep in
      @*) real=${1:h}/$name ;;                 # @rpath / @loader_path: Homebrew keeps these side by side
      *)  real=$dep ;;
    esac
    [[ -f $real ]] || { echo "missing library: $dep (needed by $1)" >&2; exit 1; }
    install_name_tool -change "$dep" "$3/$name" "$2" 2>/dev/null
    if [[ -z ${copied[$name]:-} ]]; then
      copied[$name]=1
      cp -L "$real" "$libs/$name"
      chmod u+w "$libs/$name"
      install_name_tool -id "@loader_path/$name" "$libs/$name" 2>/dev/null
      add "${real:A}" "$libs/$name" "@loader_path"
    fi
  done
}
cp -L "$src" "$helpers/ffmpeg"
add "$src" "$helpers/ffmpeg" "@loader_path/../Frameworks"

# Any path still pointing outside the system or the bundle is a packaging bug.
for f in "$helpers/ffmpeg" "$libs"/*.dylib; do
  if bad=$(deps "$f" | grep -v '^@loader_path/'); then echo "unresolved in ${f:t}: $bad" >&2; exit 1; fi
  codesign --force --sign - "$f" 2>/dev/null
done
echo "Bundled $("$helpers/ffmpeg" -version | head -1 | cut -d' ' -f1-3) with ${#copied} libraries"
