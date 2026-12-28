# Design review

> A record of the review made before this repository existed. Statements that the Terraform had not been re-validated were true then; it has since passed `terraform validate`.

Reviewed 2026-12-28, against the plan as written that day and the local Docker Compose setup. The review was read-only: no Terraform, `gcloud` or containers were run.

- **Confirmed** means read in Google's current documentation or the v0.3.3 source.
- **Suspected** means reasoned from documented behaviour, not observed.

The corrections listed under each finding have been applied to the other documents. **They are untested**, and the changed Terraform has not been through `terraform validate`.

## Verdict

**Build it with changes.** The architecture is the smallest one that meets the constraints (GCP only, about $0, one user), and most of the GCP claims hold. Two steps would probably have failed as written (the backup upload and the first `terraform apply`), and the plan had no way to notice a dead database or dead backups.

## Findings

### F1. Blocker: the nightly backup upload lacks a required permission

- **Where:** the backup script in [operations.md](operations.md#backups); `google_storage_bucket_iam_member.db_writes_backups` in [infrastructure.md](infrastructure.md#databasetf).
- **What goes wrong:** `gcloud storage cp` to `gs://BUCKET/food-<timestamp>.dump` needs `storage.objects.list` when the destination contains an object path. `roles/storage.objectCreator` does not include it. Every nightly run would fail.
- **Evidence:** confirmed in the [gcloud storage permissions table](https://docs.cloud.google.com/storage/docs/access-control/iam-gcloud) (`cp`, footnote 4) and the [role definition](https://docs.cloud.google.com/storage/docs/access-control/iam-roles). The 403 itself is suspected.
- **Related gap:** the runbook ran the first backup while the VM still had its public address. Traffic to Google APIs then bypasses Private Google Access, so the real path was never tested.
- **Applied:** the script names the dump locally and copies it to the bucket root, which keeps the role create-only. The runbook runs the backup again after the address is removed, in the spike and in step 6.

### F2. Blocker: the first apply would probably fail

- **Where:** `google_project_service.apis`, both service accounts and `google_compute_disk.data` in [infrastructure.md](infrastructure.md).
- **What goes wrong:** `iam.googleapis.com` was not enabled, so service accounts could not be created. The two service accounts and the data disk also had no dependency on API enablement, so they raced it.
- **Evidence:** confirmed that IAM is not in the [default-enabled list](https://docs.cloud.google.com/service-usage/docs/enabled-service). The failure is suspected.
- **Applied:** `iam.googleapis.com` added to the list; `depends_on = [google_project_service.apis]` added to the three resources; the runbook says to plan again after a partial apply.

### F3. Important: a VM reboot could leave Postgres down or unreachable, with no alert

- **Where:** step 4 of [runbook.md](runbook.md#4-prepare-the-database).
- **What goes wrong:** `listen_addresses = 'localhost,10.10.1.2'` binds only the addresses present at start. If Postgres starts before DHCP assigns the address, it runs on localhost only and the app cannot connect. Separately, `nofail` in `/etc/fstab` lets Postgres start before the data disk mounts, and it then fails to start.
- **Evidence:** suspected. Standard Postgres and systemd behaviour, untested here.
- **Applied:** `listen_addresses = '*'` (the firewall and `pg_hba.conf` already restrict access); a systemd drop-in with `RequiresMountsFor=/var/lib/postgresql`; a reboot test in the spike and the acceptance tests; go/no-go item 6.
- **Detection, applied:** one uptime check on `/api/v1/health`, which [queries the database](https://github.com/DuarteSantos8/openNutrition/blob/v0.3.3/src/app/api/v1/health/route.ts). It is free: 1 million executions a month, and uptime-metric alerts are not charged ([pricing](https://cloud.google.com/stackdriver/pricing)).

### F4. Important: backups could stop silently and then expire

- **Where:** the bucket lifecycle rule in [infrastructure.md](infrastructure.md#databasetf); [operations.md](operations.md#backups).
- **What goes wrong:** the plan acknowledged that nothing alerts when backups stop. With 30-day deletion, a month of unnoticed failures empties the bucket.
- **Applied:** retention raised to 365 days. At 2.4 MB a day that is about 0.9 GB, inside the 5 GB allowance. A failure now costs recency, not everything.
- **Not fixed:** there is still no alert on a failed backup, and every dump lives in one project. The manual monthly Mac copy is the only protection against losing the project or the billing account. Both are now listed as risks in the README.

### F5. Important: restoring onto the VM was neither written nor rehearsed

- **Where:** [operations.md](operations.md#upgrades) ("restore the old image and the backup"); the rollback section of the runbook.
- **What goes wrong:** the restore test used a local container only. The VM cannot read its own bucket, so a real restore goes through the Mac, and the app has to be stopped first. Cloud Run has no "stop". The upgrade rollback depended on all of this.
- **Applied:** a [Restore onto the VM](operations.md#restore-onto-the-vm) procedure that stops the app with `app_enabled = false` and keeps the old database under another name until the new one is verified. It is an acceptance test and part of go/no-go item 5.

### F6. Important: nothing forced a strong app password before going public

- **Where:** steps 5 and 7 of [runbook.md](runbook.md#5-move-the-data).
- **What goes wrong:** the dump carries the Mac-era password to a public login page. The app's minimum is 10 characters ([service.ts](https://github.com/DuarteSantos8/openNutrition/blob/v0.3.3/src/modules/account/service.ts)), and the shared limit allows 960 guesses a day ([ratelimit.ts](https://github.com/DuarteSantos8/openNutrition/blob/v0.3.3/src/server/ratelimit.ts)).
- **Applied:** step 5 changes the password to a generated one before the dump.
- **Related, applied:** the app is a public Next.js 16 server pinned by digest, and a monthly check for releases is too slow for a security fix. The operations document now says to watch the repository's releases and security advisories.

### F7. Minor: the cost table omitted egress

- **Where:** the Cost section of [README.md](../README.md#cost).
- **Evidence:** [Cloud Run pricing](https://cloud.google.com/run/pricing) says the free gigabyte is "within North America"; the [Free Tier page](https://docs.cloud.google.com/free/docs/free-cloud-features) says "from North America". Which applies to traffic leaving North America could not be determined.
- **Worst case:** [US$0.12 to US$0.19 per GiB](https://cloud.google.com/vpc/network-pricing) from the first byte. At an estimated 60 MB a month that is a few cents. Traffic between Cloud Run and the VM is charged at US$0.01 per GiB across zones.
- **Applied:** both rows added to the cost table.

### F8. Minor: "what leaves GCP" was incomplete

- **Where:** the Data section of [README.md](../README.md#data).
- **What goes wrong:** `DSLD_ENABLED` defaults to true ([config.ts](https://github.com/DuarteSantos8/openNutrition/blob/v0.3.3/src/server/config.ts)), so supplement searches would go to the NIH.
- **Applied:** `DSLD_ENABLED = "false"` in the app's environment, and the README corrected. Remove that line if you want supplement label search.

## The five items checked closely

| Item | Result |
|---|---|
| Direct VPC egress, startup probe, cold start | Sound. The probe tests the database path, as [Google recommends](https://docs.cloud.google.com/run/docs/configuring/vpc-direct-vpc). The 2 s / 2 s / 90 values are within [limits](https://docs.cloud.google.com/run/docs/configuring/healthchecks), `/26` is the minimum subnet, and firewalling by subnet range is the documented method. The actual cold-start time is unknown. |
| Backup with `objectCreator` and no public IP | The network path is sound: Private Google Access is on, the default route exists, and gcloud is preinstalled on [Debian 13](https://docs.cloud.google.com/compute/docs/images/os-details). The permission was not: see F1. |
| Mounting the data disk before installing Postgres | Sound. `postgresql-common` is believed to take ownership of an existing home directory; this was not verified, so the runbook now checks ownership after the install. |
| Toggling the public IP through Terraform | The cost is confirmed: US$0.005 an hour, with one free hour a month. Whether the change is applied in place was not verified: check that the plan says "update in-place". `deletion_protection` blocks a replacement in any case. |
| Private and public with `invoker_iam_disabled` | Sound and [documented](https://docs.cloud.google.com/run/docs/authenticating/public). Whether the Owner role includes `run.routes.invoke` was not verified; the spike gives the command to grant `roles/run.invoker` if the token request returns 403. |

## Sections found sound

- **Cost:** about $0 confirmed. The Cloud Run allowances, the `e2-micro`, the 30 GB of disk, the spend cap and the alerting charge from 2027-09-01 all match Google's documentation.
- **`TRUST_PROXY=false`:** correct. With true, [`clientIp()`](https://github.com/DuarteSantos8/openNutrition/blob/v0.3.3/src/server/http.ts) trusts `cf-connecting-ip` and the first `X-Forwarded-For` entry, both of which the caller controls on Cloud Run. A stranger can lock sign-in either way, because a second limit is keyed on the email address.
- **Secrets, Terraform state, firewall and IAM:** sound. No secret reaches state.
- **Migration:** sound. `pg_trgm` is a [trusted extension](https://www.postgresql.org/docs/17/pgtrgm.html), so the restore as a non-superuser works.
- **Image:** Cloud Run pulls public GHCR images [directly](https://docs.cloud.google.com/run/docs/deploying). The pinned digest matches the `0.3.3` tag and includes `linux/amd64`.
- **Spend cap:** [exists](https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps), covers Cloud Run, and behaves as the plan describes.

## Removed or simplified

- **Removed:** the three usage alert policies, the phone push setup and the `extra_notification_channels` variable. The thresholds were guesses, the policies cost about US$1.20 a month from 2027-09-01, and the budget and spend cap already cover cost. The uptime check replaces them.
- **Removed:** `unattended-upgrades` from the install command. The Debian image already has it.
- **Kept:** everything else. A design with only a VM needs a paid public IP and a domain for TLS. Cloud SQL has no free tier. The app's in-process database on a Cloud Storage mount is not safe for real data.

## Cheapest early test

The runbook now has this as the [spike](runbook.md#spike-test-the-design-before-moving-data), run with an empty database before any data moves:

1. Start the app privately and time five cold starts from the Mac.
2. Reboot the VM and check that the app recovers unaided.
3. Run the backup with the public address removed.

It covers F1 to F3, the image pull, the secret, Direct VPC egress and go/no-go items 1 and 6, with no personal data in GCP.

## Not verified

- Anything running in GCP.
- The corrected Terraform, including the new uptime check and its alert policy. Run `terraform validate` before the first plan.
- The corrected VM commands: the systemd drop-in, the backup script and the restore procedure.
- The uptime check's effect on Cloud Run usage. The new estimates in the README assume a wake-up every 15 minutes.
