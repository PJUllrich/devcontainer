#!/bin/sh
set -eu

# Apply the network policy before the devcontainer's long-running command starts.
# Running this from the entrypoint makes the firewall independent of whether a
# Dev Containers client runs its lifecycle hooks after a create or restart.
sudo /usr/local/bin/init-firewall.sh

# Docker may invoke the image without a CMD outside the Dev Containers client.
# Stay alive after applying the firewall instead of exiting successfully.
if [ "$#" -eq 0 ]; then
  set -- sleep infinity
fi

exec "$@"
