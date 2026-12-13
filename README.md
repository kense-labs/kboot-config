# kboot-config

Configuration, structured logging, and observability primitives for [**KBoot**](https://github.com/kense-labs/kboot) — the 100% Pure-K full-stack web and microservices framework for the [K programming language](https://github.com/kense-labs/klang).

## Core Capabilities

- **Module**: `kboot_config` (`kboot_config.k`) — zero internal KBoot dependencies.
- **Layered Config & Fail-Fast Boot**: `.env` file parsing, OS environment layering, runtime overrides, and `ConfigReport` (`config_require`, `config_report_ok`, `config_report_format`) to catch missing required keys at startup.
- **Observability**: Secret-redacting structured JSON `Logger`, O(1) open-addressed Prometheus counters/gauges, 8-bucket `LatencyHistogram` (`hist_observe_us`, `hist_render_prometheus`), and AOP `@Traced` / `@TracedAsync` decorators.

## Development & Testing

Mounted as a Git submodule at `packages/kboot-config` inside [`kense-labs/kboot`](https://github.com/kense-labs/kboot):

```bash
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot/packages/kboot-config
k test --locked
```

## License

MIT © Kense Labs
