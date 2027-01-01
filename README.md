# standby

Standby — unlimited background inference for coding agents, flat rate per work queue.

This repo holds the public landing page for [onstandby.dev](https://onstandby.dev), deployed with [Weft](https://weft.sh).

## The product

Unlimited tokens. No caps. No overages. During busy times, heavy queues may notice slower speeds than other customers — that's not fine print, that's the product. You rent a work queue; your agents pull inference as capacity frees up.

- $250 per queue/month (founding cohort: $200/month locked for 12 months)
- Guaranteed floor throughput, published live on the status page
- Serves open models (DeepSeek, GLM, Kimi, Qwen) through an OpenAI-compatible endpoint

## License

FSL-1.1-ALv2 — see [LICENSE.md](LICENSE.md).

## Development

The gateway app lives in [`gateway/`](gateway/) (Blood), with the product
and technical specs in [`docs/`](docs/). See [BUILDING.md](BUILDING.md) for
the layout and the one-command verify entry point (`gateway/check.sh`).
