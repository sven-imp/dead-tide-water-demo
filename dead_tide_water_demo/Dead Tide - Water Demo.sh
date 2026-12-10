#!/bin/sh
printf '\033c\033]0;%s\a' Dead Tide - Water Demo
base_path="$(dirname "$(realpath "$0")")"
"$base_path/Dead Tide - Water Demo.x86_64" "$@"
