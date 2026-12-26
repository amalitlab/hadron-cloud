# Traefik dynamic config on alpha

`dynamic.yaml` is a copy of `/root/komodo/traefik/dynamic.yaml` on alpha (bind-mounted into
`komodo-traefik-1` as `/etc/traefik/dynamic.yaml`; the file provider watches it, so a change takes
effect without a restart). TLS is Cloudflare Full (strict) with Cloudflare Origin certificates in
`/root/komodo/certs` (`*.baragaun.com` + `baragaun.com` is the default certificate).

Edit the host file in place (`cat new > dynamic.yaml`, never `mv`: a rename breaks the single-file
bind mount), keep a `.bak-<date>-<who>` copy, and mirror the change here.

2026-12-25: routers `amalit-api` (amalit-api.baragaun.com -> hadron-server) and `amalit-portal`
(amalit.baragaun.com -> hadron-portal) added next to the hadronmemory.com routers, step 3 of the
team's move to amalit.baragaun.com
(`hrn:node:hadronmemory.com:hadron-dev-team-otto:plans:alpha-to-amalit-baragaun`). 2026-12-26 ~00:33Z, in the move's window: the old routers (`hc` srv.hadronmemory.com, `hcmcp`
mcp.hadronmemory.com, `hadron-portal` hadronmemory.com) removed; those names now answer 404 from
alpha. `hadron-cms` (cms-admin.hadronmemory.com) stays.
