# Operations

## Alerts

| Layer | Trigger | Goes to | Stops spending? |
|---|---|---|---|
| Uptime check | The health endpoint fails from more than one region for 15 minutes | Email | No |
| Budget | 20%, 50% and 100% of the monthly budget, whole project | Email | No |
| Spend cap | 50%, 80% and 100% of the cap, Cloud Run only | Email | **Yes, Cloud Run only** |

The health endpoint queries the database, so the uptime check covers a stopped VM, a Postgres that did not come back after a reboot, and a tripped spend cap. It runs every 15 minutes and is free within 1 million executions a month. It also keeps the app warm much of the time, which is a side effect and not a guarantee.

The earlier usage alerts (requests and bytes per hour) and the phone push channel were removed after the [review](design-review.md): their thresholds were guesses, they become chargeable from 2027-09-01, and the budget and spend cap already cover cost.

### Spend cap

Google can now pause Cloud Run at a set amount, so no custom kill-switch code is needed. In the console:

1. Open Billing > Budgets & alerts and create a **spend cap** budget.
2. Scope it to this project and the Cloud Run service.
3. Set a small monthly amount, about US$5 in the account's currency.

What to know:

- **It is not instant**, and any overshoot is billed.
- It counts gross estimated cost, before savings and credits, so it may trip while the real bill is still $0.
- It does **not** stop the VM, disks or other services. Those have fixed sizes.
- Once tripped, the app stays paused until next month or until lifted by hand. Recovery can take up to an hour.

Disabling billing on the whole project is the only broader stop. Google warns that resources may be lost for good, so it is not part of this plan.

### If an alert fires

**Uptime alert:**

1. Check whether the spend cap tripped (Billing > Budgets & alerts).
2. Check the VM: `gcloud compute ssh food-db --zone="$ZONE" --tunnel-through-iap`, then `systemctl status postgresql@17-main` and `findmnt /var/lib/postgresql`.
3. Read the Cloud Run logs for startup probe failures.

**Budget or spend cap alert:**

1. Block public access: set `app_public = false` and apply. Google rejects the requests and does not bill for them.
2. Read the Cloud Run request logs for the paths and addresses involved.
3. If sign-in may be compromised, change the app password and database password.
4. Reopen once the cause is understood.

## Backups

**VM:** create the script and a nightly timer. Replace `YOUR_PROJECT_ID`.

The dump is named locally and copied to the bucket root. Copying to a full object path would need `storage.objects.list`, which the VM's create-only role does not have.

```bash
sudo tee /usr/local/bin/food-backup <<'SH'
#!/bin/bash
set -euo pipefail
umask 077
d="$(mktemp -d /var/tmp/food-backup.XXXXXX)"
trap 'rm -rf "$d"' EXIT
f="$d/food-$(date -u +%Y%m%dT%H%M%SZ).dump"
runuser -u postgres -- pg_dump -Fc opennutrition > "$f"
pg_restore --list "$f" > /dev/null
gcloud storage cp "$f" "gs://YOUR_PROJECT_ID-food-backups/"
SH
sudo chmod 755 /usr/local/bin/food-backup
sudo tee /etc/systemd/system/food-backup.service <<'UNIT'
[Unit]
Description=Back up the food database
After=postgresql.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/food-backup
UNIT
sudo tee /etc/systemd/system/food-backup.timer <<'UNIT'
[Unit]
Description=Nightly food database backup
[Timer]
OnCalendar=*-*-* 12:00:00 UTC
Persistent=true
[Install]
WantedBy=timers.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now food-backup.timer
sudo systemctl start food-backup.service
```

**Mac:** confirm the file arrived.

```bash
gcloud storage ls -l "gs://${PROJECT_ID}-food-backups/"
```

Run the service at least once while the VM has **no** public address. With an address attached the upload takes a different network path, so a pass proves nothing about the nightly run. If the upload is refused, read the error with `journalctl -u food-backup.service` on the VM.

Dumps are deleted after 365 days, about 0.9 GB in total. **Nothing alerts if backups stop**, but the long retention means older dumps survive a failure that goes unnoticed: check monthly. All of them live in one GCP project, so also keep a monthly copy on the Mac. That copy is the only protection against losing the project or the billing account.

### Restore test

Do this before relying on GCP, then every three months. It uses a disposable local container:

```bash
umask 077
LATEST="$(gcloud storage ls "gs://${PROJECT_ID}-food-backups/" | sort | tail -1)"
gcloud storage cp "$LATEST" ./restore-test.dump
docker run -d --name food-restore-test --network none -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17-alpine
sleep 10
docker exec food-restore-test createuser -U postgres opennutrition
docker exec food-restore-test createdb -U postgres -O opennutrition opennutrition
docker exec -i food-restore-test pg_restore -U opennutrition -d opennutrition --no-owner --no-privileges --no-comments --exit-on-error < ./restore-test.dump
docker exec food-restore-test psql -U opennutrition -d opennutrition -Atc "select (select count(*) from foods),(select count(*) from diary_entries)"
docker rm -fv food-restore-test
rm ./restore-test.dump
```

### Restore onto the VM

Use this after data loss, or to undo an upgrade. **Untested: rehearse it once during the [acceptance tests](runbook.md#8-acceptance-tests), before real data depends on it.** The VM cannot read its own bucket, so the dump travels through the Mac.

1. **Mac:** stop the app so nothing writes during the restore. Set `app_enabled = false` in `terraform.tfvars`, then plan and apply. The address does not change when the service is recreated.
2. **Mac:** fetch the dump and send it to the VM.

   ```bash
   umask 077
   LATEST="$(gcloud storage ls "gs://${PROJECT_ID}-food-backups/" | sort | tail -1)"
   gcloud storage cp "$LATEST" ./food-restore.dump
   gcloud compute scp ./food-restore.dump food-db:/tmp/ --zone="$ZONE" --tunnel-through-iap
   rm ./food-restore.dump
   ```

3. **VM:** keep the current database under another name, then restore into a new one.

   ```bash
   sudo chown postgres /tmp/food-restore.dump
   sudo -u postgres psql -c 'ALTER DATABASE opennutrition RENAME TO opennutrition_old'
   sudo -u postgres createdb -O opennutrition -T template0 -E UTF8 --locale=C.UTF-8 opennutrition
   sudo -u postgres pg_restore -d opennutrition --role=opennutrition --no-owner --no-privileges --no-comments --exit-on-error /tmp/food-restore.dump
   sudo -u postgres psql -d opennutrition -Atc "select (select count(*) from foods),(select count(*) from users),(select count(*) from diary_entries)"
   sudo rm /tmp/food-restore.dump
   ```

4. **Mac:** set `app_enabled = true`, plan and apply, then check sign-in and the diary.
5. **VM:** once the app is confirmed working, remove the old copy with `sudo -u postgres dropdb opennutrition_old`.

If the rename in step 3 reports that the database is in use, an app instance is still connected: wait a minute after step 1 and retry.

## Monthly routine

About 15 minutes:

1. Confirm last night's backup exists, and copy it to the Mac.
2. Patch the VM. It has no route to Debian's servers, so automatic updates only work while an address is attached:
   - Apply with `-var db_vm_external_ip=true`.
   - **VM:** `sudo apt-get update && sudo apt-get upgrade`, then reboot if required.
   - Apply again without the variable, and confirm the address is gone.
3. Check the billing report and disk use (`df -h`).

Do not rely on this routine to hear about app releases. The app is a public Next.js server pinned to one version, so watch the [repository](https://github.com/DuarteSantos8/openNutrition) on GitHub (Watch > Custom > Releases and Security alerts) and upgrade promptly when a security fix ships.

## Upgrades

The app migrates its database when it starts, so an old image may not work with a migrated database.

1. Read the release notes.
2. Run `sudo systemctl start food-backup.service` on the VM and confirm the upload.
3. Get the new digest with `docker buildx imagetools inspect ghcr.io/duartesantos8/opennutrition:VERSION`.
4. Change `image` and the version in `OFF_USER_AGENT`, then plan, review and apply.
5. Check sign-in, the diary, search and a barcode.

**To undo an upgrade,** set `image` back to the old digest and follow [Restore onto the VM](#restore-onto-the-vm) with the backup taken in step 2. Entries logged in between are lost.

## Changing the database password

1. **VM:** `sudo -u postgres psql -c '\password opennutrition'`
2. Add a new secret version, as in [step 4 of the runbook](runbook.md#4-prepare-the-database).
3. Restart the app so it reads the new version:

   ```bash
   gcloud run services update food --region="$REGION" --update-labels="restarted=$(date +%s)"
   ```

4. Destroy the old secret version once the app works.

Expect a short outage between steps 1 and 3. Terraform will later offer to remove that label, which is harmless.

## Teardown

**This permanently deletes the diary.** Download a dump and test it first.

The VM and data disk are protected on purpose, so `terraform destroy` will refuse. Deleting the whole project is simpler and leaves nothing billing. Because the project is used only for this, nothing else is affected.
