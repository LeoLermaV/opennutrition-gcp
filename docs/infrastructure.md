# Infrastructure notes

The Terraform is in [infra/](../infra/). It passes `terraform validate`; nothing has been planned or applied.

Scanner findings that are accepted rather than fixed are suppressed inline in the `.tf` files, each with its reason.

No secret values appear in the code or in state. The database password is added with the CLI in the [runbook](runbook.md#4-prepare-the-database).

## [versions.tf](../infra/versions.tf)

State lives in a versioned bucket created by hand in the runbook. Terraform and the Google provider are pinned to exact versions, and `.terraform.lock.hcl` records the provider checksums.

## [variables.tf](../infra/variables.tf)

`app_enabled` and `app_public` start false, so nothing is reachable until the data is in place.

## [network.tf](../infra/network.tf)

No ingress is allowed except Postgres from the Cloud Run subnet and SSH through IAP. Anything in that subnet can reach Postgres, so keep other services out of it.

## [database.tf](../infra/database.tf)

The 10 GB boot disk plus the 20 GB data disk equals the 30 GB free allowance. The VM can add backups but not read or delete them. Dumps are kept for a year, so a backup job that fails unnoticed does not empty the bucket.

## [app.tf](../infra/app.tf)

The startup probe allows about three minutes, because the health check needs the database and private networking can be slow to start.

## [alerts.tf](../infra/alerts.tf)

One uptime check calls the health endpoint, which queries the database, so it catches a stopped VM, a Postgres that did not come back after a reboot, and a tripped spend cap. It exists only while the app is public, because a private service answers `403`. Budget alerts use the billing account's own currency. The spend cap is configured separately in the console.

## terraform.tfvars

Start from [terraform.tfvars.example](../infra/terraform.tfvars.example). The real file is ignored by git.
