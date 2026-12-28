# openNutrition on Google Cloud

Terraform and operating documents for running [openNutrition](https://github.com/DuarteSantos8/openNutrition) 0.3.3, a self-hosted food diary, for one user on Google Cloud at about $0 a month.

**Status: designed and statically checked, not deployed.** The Terraform passes `terraform validate`. No `terraform plan` or `apply` has been run, and the commands for the database VM are untested.

| Path | Contents |
|---|---|
| [infra/](infra/) | Terraform |
| [docs/infrastructure.md](docs/infrastructure.md) | Notes on each Terraform file |
| [docs/runbook.md](docs/runbook.md) | Deployment, data migration, acceptance tests, rollback |
| [docs/operations.md](docs/operations.md) | Alerts, spend cap, backups, restore, upgrades, teardown |
| [docs/design-review.md](docs/design-review.md) | Design review and the changes made because of it |

## Goal and scope

The app currently runs in Docker on a laptop, so it is available only while the laptop is awake. The goal is to remove that dependency using Google Cloud only.

- **In scope:** openNutrition for a single user.
- **Not solved:** food search and new barcode lookups with no phone signal. Both need the server.

This repository contains no application code. It runs the author's prebuilt image, unmodified and pinned by digest.

## Architecture

```text
iPhone PWA --HTTPS--> Cloud Run "food" (0-1 instances) --private VPC--> e2-micro "food-db"
                          |                                             Postgres 17, no public IP
                          +--HTTPS--> Open Food Facts                        |
                                                                             +--nightly dump--> Cloud Storage
```

| Decision | Choice | Reason |
|---|---|---|
| App | Cloud Run, request-based billing, 0-1 instances | Scales to zero; HTTPS and outbound IPv4 included |
| Database | Postgres 17 on the free `e2-micro` | Cloud SQL has no permanent free tier |
| VM address | Private only | A public IPv4 costs about US$44 a year |
| Region | `us-west1` | A free-tier region. Latency from the user's location is higher than a nearer region |
| Image | Author's image from GHCR, pinned by digest | Cloud Run pulls public GHCR images directly, so no Artifact Registry |
| Secret | Secret Manager, value added by CLI | Keeps the password out of Terraform state |
| Hard spending stop | Native Cloud Run spend cap | No custom kill-switch function to maintain |
| Public access | App login, registration closed | No VPN client needed on the phone |

## Cost

| Item | Expected use | Free allowance | Cost |
|---|---|---|---|
| Cloud Run CPU | ~17,000 vCPU-s/month | 180,000 | $0 |
| Cloud Run memory | ~8,500 GiB-s/month | 360,000 | $0 |
| Cloud Run requests | ~20,000/month | 2 million | $0 |
| VM and 30 GB standard disk | One `e2-micro` | One, in a US free-tier region | $0 |
| Backups | ~2.4 MB x 365, about 0.9 GB | 5 GB-months | $0 |
| Secrets | 1 version | 6 | $0 |
| Temporary IPv4 for patching | A few hours | | Cents |
| Internet egress | ~60 MB/month | 1 GiB, possibly only within North America | $0 to a few cents |
| Cloud Run to VM traffic | Small | None between zones | Under a cent |
| Uptime check | ~17,000 executions/month | 1 million | $0 |
| Uptime alert policy | 1 | Uptime-metric alerts are not charged | $0 |

Usage figures are estimates, and prices were read on 2026-12-28. Most Cloud Run use comes from the uptime check, which wakes the app every 15 minutes from several regions. Free allowances are shared across the whole billing account, so another project's `e2-micro` would use up the VM allowance.

## Data

| Data | Location | Notes |
|---|---|---|
| Account, diary and other app records | Postgres disk on `food-db` | |
| Reference foods and barcode results | Same database | |
| Meal photos | Not kept | Cloud Run's disk is temporary |
| Backups | Cloud Storage, kept 365 days | Plus a monthly copy on the laptop |

Anyone with access to the Google Cloud project can read the data, and Google hosts it. Disks and buckets are encrypted at rest, but the diary is not end-to-end encrypted. Barcode numbers and online food searches go to Open Food Facts. AI features and supplement label lookup are switched off.

## Security decisions

### Infrastructure

| Decision | Trade-off |
|---|---|
| The database VM has no public address | Patching needs a temporary address and a manual step; automatic updates do not work otherwise |
| Firewall allows only Postgres from the Cloud Run subnet and SSH through Identity-Aware Proxy | Anything added to that subnet could reach Postgres |
| Separate service accounts for the app and the VM, each with one narrow grant | The VM can write backups but cannot read them, so a restore goes through the operator's machine |
| The database password is added to Secret Manager by hand | One manual step, in exchange for no secret value in Terraform state |
| Traffic to Postgres stays in the VPC without TLS | Simpler, but relies on the network boundary |
| The login page is public | The app's password and passkey sign-in is the only barrier. A shared rate limit lets a stranger block sign-in for 15 minutes at a time |
| No VPC flow logs and default Google-managed encryption keys | Avoids log and key charges; less forensic detail |

### Repository

| Control | Purpose |
|---|---|
| CI runs static checks only and holds no cloud credentials | A compromised workflow cannot reach Google Cloud |
| Actions pinned to commit SHAs; tools downloaded at fixed versions and verified by checksum | Limits supply-chain changes. Tool versions are updated by hand |
| gitleaks in a pre-commit hook and in CI over the full history | Catches secrets before and after they are committed. The hook can be bypassed, CI cannot |
| `.gitignore` covers state, plans, variable files, `.env` files and dumps | Guards against accidental commits |

If CI ever needs cloud access, it should use [Workload Identity Federation](https://docs.cloud.google.com/iam/docs/best-practices-for-using-service-accounts-in-deployment-pipelines), not a [service account key](https://docs.cloud.google.com/iam/docs/best-practices-for-managing-service-account-keys).

## Risks

| Risk | Effect | Response |
|---|---|---|
| Slow cold starts | Private networking can delay a new instance's connections | Measured first, as a go/no-go test |
| Public login page | Password guessing, or an app vulnerability | Generated password, closed registration, one instance, release and advisory notifications |
| VM or disk failure | App down; up to a day of data lost | Uptime alert, nightly dumps, rehearsed restore |
| Backups stop silently | The newest dump gets older and nothing alerts | Long retention; monthly check and local copy |
| Loss of the project or billing account | Database and bucket are gone | The monthly local copy is the only protection |
| Self-managed Postgres | Missed patches | Monthly routine |
| No reminders | Nothing runs between requests | Reminders are switched off |
| Spend cap trips | App pauses until lifted | Acceptable for a food diary |

## Go/no-go

Proceed past the initial spike only if all are true:

1. Median cold start of five is under 10 seconds, and none exceeds 30.
2. Search feels usable from where it is used.
3. A barcode scan works from the iPhone.
4. An entry made offline from Recent arrives exactly once.
5. A backup restores with matching row counts, locally and onto the VM.
6. The app recovers by itself after a VM reboot.

Items 1 and 6 are tested in the [spike](docs/runbook.md#spike-test-the-design-before-moving-data), before any data moves.

## Development

Requirements: Terraform 1.17.3, [gitleaks](https://github.com/gitleaks/gitleaks) 8.30.1 and [pre-commit](https://pre-commit.com/#installation), all on `PATH`.

Set up the hooks once per clone:

```bash
pre-commit install
```

Run the same Terraform checks as CI:

```bash
terraform fmt -check -recursive infra && terraform -chdir=infra init -backend=false -lockfile=readonly && terraform -chdir=infra validate
```

CI also runs [tflint](https://github.com/terraform-linters/tflint), [Trivy](https://github.com/aquasecurity/trivy) and gitleaks.

## Sources

- [Cloud Run pricing](https://cloud.google.com/run/pricing) and [Free Tier limits](https://docs.cloud.google.com/free/docs/free-cloud-features)
- [Deploying images, including GHCR](https://docs.cloud.google.com/run/docs/deploying)
- [Direct VPC egress and its startup delay](https://docs.cloud.google.com/run/docs/configuring/vpc-direct-vpc)
- [Spend cap budgets](https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps)
- [Monitoring notification channels](https://docs.cloud.google.com/monitoring/support/notification-options) and [alerting prices](https://cloud.google.com/stackdriver/pricing)
- [Network pricing](https://cloud.google.com/vpc/network-pricing)
- [GitHub Actions secure use](https://docs.github.com/en/actions/reference/security/secure-use)
- [Terraform dependency lock file](https://developer.hashicorp.com/terraform/language/files/dependency-lock) and [version constraints](https://developer.hashicorp.com/terraform/language/expressions/version-constraints)

## Licence

[MIT](LICENSE), for the contents of this repository. openNutrition is licensed separately under the AGPL by its author and is not included here.
