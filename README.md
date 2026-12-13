# kboot-config

Part of [**KBoot**](https://github.com/kense-labs/kboot) — the full-stack DDD web framework for the [K programming language](https://github.com/kense-labs/klang) (inspired by Laravel for Rust).

## Overview

- **Module**: `kboot_config` (`kboot_config.k`)
- **Description**: Layered configuration (`.env` + OS env + overrides), secret-redacting structured JSON logger, and O(1) hash-indexed Prometheus counters/gauges/summaries for KBoot.

## Development & Testing

This repository is mounted as a Git submodule at `packages/kboot-config` inside [`kense-labs/kboot`](https://github.com/kense-labs/kboot):

```bash
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot/packages/kboot-config
k test --locked
```

## License

MIT © Kense Labs
