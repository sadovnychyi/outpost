# outpost

Always Free GCP `e2-micro` (`us-east1-b`, Standard Network Tier, 30 GB
`pd-standard`, 2 GB swap, Tailscale exit node + SSH).

## Setup

```bash
make create
make tailscale-up
make dns
make secrets
make deploy
make matrix
make agy
```
