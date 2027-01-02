# standby

> **Project discontinued — January 2, 2027.**
>
> Standby was killed before launch because of GPU hosting costs. The launch model, DeepSeek V4.1 Flash, is a 763B-parameter MoE with ~475 GiB of weights: serving it takes 8× H100-class GPUs, which price out at roughly **$25,400/month** on-demand (DigitalOcean) — a ~$25K/month fixed risk before the first customer. At the planned pricing ($200–250 per queue/month), covering the GPU bill alone would have required ~105–131 paying queues on day one. The gateway software below is complete and verified; the supply economics were not. The code remains here for reference.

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
