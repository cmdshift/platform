#!/bin/sh

set -eu

status_code() {
  wget -S -q -O /dev/null -T 2 "http://$1/" 2>&1 | awk '/HTTP\//{print $2; exit}'
}

healthcheck() {
  for target in "$@"; do
    case "$(status_code "$target")" in
      [1-4][0-9][0-9]) ;;
      *) echo "unhealthy: $target" >&2; exit 1 ;;
    esac
  done
}

healthcheck "$@"
