#!/usr/bin/env bash
# SE-TS-001 restore: stops the lab services and removes only the files and services lab.sh created.
# Packages are not removed. To get the VM fully back to its state before the labs,
# run this and then restore the VM snapshot you took before setup.
#   sudo bash restore.sh        # lists what will be removed, asks before it continues
#   sudo bash restore.sh -y     # no question
exec bash "$(dirname "$(readlink -f "$0")")/lab.sh" cleanup "${1:-}"
