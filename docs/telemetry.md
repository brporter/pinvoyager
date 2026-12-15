# Production telemetry

The app exports OTLP/HTTP metrics to `shell-collector:4318` over `shell-pinvoyager`.
Select Prometheus job `pinvoyager`. The pinvoyager_photos_pending gauge counts photos waiting for processing. The local trace collector is development-only.

Update the [dashboard](https://github.com/brporter/shared/tree/main/telemetry/grafana/dashboards/pinvoyager)
and collector attribute filters in shared when changing instruments or label names.
Keep existing series available until the dashboard switches over.

## Release

CI publishes image candidates to GHCR. Copy the digest from the successful
workflow summary into `pinvoyager.api`, `pinvoyager.frontend` in [shared/images.json](https://github.com/brporter/shared/blob/main/images.json).
Merge a separate PR there to deploy. Publishing a tag leaves production unchanged.
[Shared](https://github.com/brporter/shared) owns production Compose files, routes and rollback.
