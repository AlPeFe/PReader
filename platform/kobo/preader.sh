#!/bin/sh
# PReader launcher wrapper for Kobo Clara Colour
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
exec "${SCRIPT_DIR}/koreader.sh" "$@"
