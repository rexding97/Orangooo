#!/bin/sh
# Ensure the mounted data directory is writable by the unprivileged runtime user,
# then drop privileges and start ledgerd. This makes bind mounts such as ./data:/data
# work on Linux even when Docker created the directory as root.
set -eu
if [ "$(id -u)" = "0" ]; then
  mkdir -p /data
  chown ledger:ledger /data
  exec su-exec ledger:ledger ledgerd "$@"
fi
exec ledgerd "$@"
