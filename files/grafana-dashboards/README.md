# Vendored Grafana dashboards

Dashboard JSON that has **no grafana.com dashboard ID**, so it cannot use the
`grafana_dashboards:` (download-by-id) mechanism in
`group_vars/monitoring/main.yml`. The grafana.grafana role provisions every
`*.json` here via `grafana_dashboards_dir`.

| File | Source | Notes |
|---|---|---|
| `intel-gpu.json` | [mike1808/igpu-exporter](https://github.com/mike1808/igpu-exporter) `example/dashboard.json` (commit `db2dace`) | Intel iGPU engine/power/per-process metrics for valen's QuickSync. The datasource template variable's `current` is cleared (`{}`) so Grafana binds it to the default Prometheus datasource on load — do NOT hardcode a datasource uid (pinning a uid on the datasource crashes Grafana's provisioner on uid change). |

| `immich.json` | Hand-written (this repo) | Immich worker health, per-queue job activity/throughput/failures, API latency, and Immich container CPU/memory. Depends on the `immich` scrape job's `metric_relabel_configs` (`group_vars/monitoring/main.yml`) for the `immich_queue_*` / `immich_job_runs_total` names. Written instead of grafana.com 22555 because that one filters every query on Kubernetes `namespace`/`endpoint` labels and needs separate Redis/Postgres exporters. |

To update the Intel GPU dashboard: re-fetch upstream `example/dashboard.json`, clear the `datasource`
template variable's `current` to `{}`, and bump the pinned image commit in
`group_vars/media/main.yml` to match.
