# How to Run Postgres on the App Instance (No RDS)

By default deploy_ex gives your project a separate RDS Postgres. For a small app that runs on a single instance, you can run PostgreSQL on that app's own EC2 instance instead, and skip RDS entirely.

This fits single-node apps that do not need RDS's managed failover, point-in-time recovery or separate scaling. If you need any of those, keep RDS.

## Enable it

1. Build without RDS (new projects), or set `resource_databases = {}` in an existing `variables.tf`:

   ```bash
   mix terraform.build --no-database
   ```

2. In `deploys/terraform/variables.tf`, turn the option on for the app. The app needs a secondary EBS volume (the database lives on it) and a single instance:

   ```hcl
   my_app_project = {
     my_app = {
       name = "My App"

       ebs = {
         enable_secondary = true
         secondary_size   = 20
       }

       postgres_database = {
         enabled = true
         # snapshot_interval_hours  = 24   # 1, 2, 3, 4, 6, 8, 12 or 24
         # snapshot_retention_count = 7    # 1 to 1000 snapshots
       }
     }
   }
   ```

3. Apply, regenerate the Ansible files, and run setup:

   ```bash
   mix terraform.apply
   mix ansible.build          # adds the inventory variables and the role to setup playbooks
   mix ansible.setup --only my_app
   ```

**Turning it on for an instance that already exists.** Terraform adds the `PostgresDatabase` tag in place; the instance is not replaced. The same apply also sets the instance's `SetupComplete` tag back to `false`, because Terraform manages that tag and the setup workflow changed it to `true` outside Terraform (this happens on every apply, not only this one). The `setup-new-nodes` workflow then runs `mix ansible.setup --only my_app` within about 15 minutes, using the `./deploys` committed in your repository, and tags the node complete again.

- Commit the files `mix ansible.build` regenerated (the new role, the setup playbooks and `aws_ec2.yaml`) before or right after the apply. With the old files, the workflow's run cannot install Postgres: an old `aws_ec2.yaml` makes the role stop with "the inventory is out of date", and old setup playbooks do not include the role at all, so that run does nothing for Postgres and still marks the node complete.
- Running step 3's `mix ansible.setup --only my_app` yourself right after the apply is the direct way, and does no harm if the workflow runs it again.

**Upgrading deploy_ex in a project that already has `./deploys`.** `mix ansible.build` asks before overwriting each file it would change. Accept `aws_ec2.yaml` and the setup playbooks, or use `mix deploy_ex.upgrade_priv`; otherwise the role is not wired in.

Terraform rejects `postgres_database.enabled = true` when `ebs.enable_secondary` is not `true`, when `instance_count` is more than 1, when autoscaling is on, or when `use_latest_ami` is on (see [Warnings](#warnings)).

## What gets created

Terraform (`postgres_database.tf`), only for apps with `enabled = true`:

- A 32-character random password (`random_password`), kept in Terraform state.
- An SSM SecureString parameter holding it: `/deploy_ex/<env>/<project>/<app>/postgres_password`. The existing instance role, shared by every app in the environment, can already read it (see [Warnings](#warnings)).
- A `PostgresDatabase` tag on the app's instance (its value is the SSM parameter name). Ansible uses it to find the instances, and the snapshot policy uses it to find what to back up.
- A Data Lifecycle Manager policy that snapshots the `/data` volume every `snapshot_interval_hours` (default 24, starting at 03:00 UTC) and keeps the last `snapshot_retention_count` (default 7). It also creates one IAM role for DLM per project and environment.
- An output `postgres_databases` with each app's SSM parameter name.

No security group rule is added. Postgres is never reachable from the network.

Ansible (the `postgres_database` role in every app's setup playbook, skipped on instances without the tag):

- Fails if `/data` is not a mounted volume, so the database never lands on the root volume.
- Installs `postgresql` from the Debian archive.
- On first setup, moves the new cluster to `/data/postgresql/<major>/main`. If `/data` already holds a cluster for that major version, it uses it as is.
- Sets `listen_addresses = 'localhost'`. Debian's default `pg_hba.conf` already allows only local socket and loopback connections, with a password for TCP.
- Adds a systemd drop-in so Postgres starts only after `/data` is mounted.
- Reads the password from SSM and creates the role and database (both named after the app) if they are missing. It re-applies the password on every run, so the role always matches SSM.
- Writes `DATABASE_URL=ecto://<app>:<password>@localhost/<app>` to `/etc/deploy_ex/<app>/postgres_database.env` (root only, mode 0600). It loads that file into the app's systemd unit through a drop-in, `/etc/systemd/system/<app>.service.d/postgres-database.conf`, and restarts the app if the file changed and the app is running. The drop-in also orders the app after the Postgres cluster (`After=`/`Wants=postgresql@<major>-main.service`), so at boot the app starts once Postgres is up.
- The `save_ami` role skips instances with the tag, so no AMI is ever made of an instance running Postgres. Such an AMI would contain the env file with the password and a copy of `/data`.

Override the names with `postgres_database_name` / `postgres_database_user` (1-63 letters, digits, `_` or `-`; the role refuses anything else), and the variable name with `postgres_database_env_var` (default `DATABASE_URL`), in `group_vars` if needed.

## Give the app its DATABASE_URL

The role gives the app its URL at runtime. The app's systemd unit gets `DATABASE_URL=ecto://<app>:<password>@localhost/<app>` from a root-only env file, so an app that reads it in `config/runtime.exs` needs no other setup:

```elixir
# config/runtime.exs
config :my_app, MyApp.Repo, url: System.fetch_env!("DATABASE_URL")
```

Things to know:

- **The URL exists only after `ansible.setup` has run** on the instance. This is the same moment the database itself appears. Until then, including on a freshly replaced instance, the app has no `DATABASE_URL` and cannot connect.
- **Deploys keep it.** The URL lives in a systemd drop-in. `ansible.deploy` and the instance's boot script rewrite only the main unit file, so they leave the drop-in alone. Nothing needs to change in CI.
- **If a build-time `DATABASE_URL` also exists** (for example a `__DEPLOY_EX__DATABASE_URL` secret read in `config/config.exs` or `config/prod.exs`), whichever config the app reads last wins. `config/runtime.exs` runs at boot, after the compile-time config, so a `runtime.exs` that reads `DATABASE_URL` uses the instance's value. A URL read only at compile time is baked into the release, and the instance's value is ignored. Set it in one place only.
- **The password is alphanumeric.** Terraform generates it without special characters, and the role refuses any other SSM value, so the URL needs no encoding.
To read the password yourself:

```bash
aws ssm get-parameter --with-decryption \
  --name /deploy_ex/<env>/<project>/<app>/postgres_password \
  --query Parameter.Value --output text
```

The password is never written to a committed file.

## Turn it off

Set `enabled = false` (or remove `postgres_database`) and apply. Then:

- Terraform destroys the password, the SSM parameter and the snapshot policy, and removes the `PostgresDatabase` tag. **Backups stop.** Snapshots already taken are kept.
- PostgreSQL keeps running on the instance with its data and its current password. The `/data` volume stays.
- The app keeps the URL it started with until it restarts. Nothing restarts it.
- The next `ansible.setup --only my_app` removes the env file and the drop-in, and reloads systemd. It does not restart the app. After the app's next restart it has no `DATABASE_URL` from the instance, so give it a URL another way first.
- Uninstall PostgreSQL and clear `/data` by hand when you no longer need them.
- `save_ami` stays off for this instance while `/data/postgresql` exists, even without the tag, because an AMI would copy the `/data` volume. Delete `/data/postgresql` (after moving the data elsewhere) to allow AMIs again.

## Reboots and instance replacement

- **Reboot:** `/data` is in `/etc/fstab`, and Postgres waits for it, so the database comes back with the instance. The app waits for Postgres.
- **If `/data` does not mount** (the volume is missing or slow to attach): cloud-init's `prepare-ebs-volume.sh` gives up after 120 s and still exits successfully, and the fstab entry is `nofail`, so the instance boots anyway. Postgres does not start, because it requires `/data`. The app still starts, with a URL pointing at a database that is down, and fails to connect. Check `systemctl status data.mount postgresql@*` and `/var/log/cloud-init-output.log`.
- **Instance replacement:** the `/data` volume is a separate Terraform resource. While that resource is unchanged, it is re-attached to the new instance, and cloud-init keeps its existing filesystem. The new instance has no Postgres until `ansible.setup` runs (the `setup-new-nodes` workflow does this, or run it by hand). The role then finds the cluster on `/data` and uses it. Until then the app cannot connect.
- **Volume replacement deletes the database.** The volume has no `prevent_destroy`. Terraform replaces it, and the old volume with the database is deleted, when any of these change: `ebs.secondary_snapshot_id`, the instance's availability zone (`instance_availability_zone`, or the subnet Terraform picked when it is unset), or `ebs.enable_secondary` (turning it off destroys the volume). Check every plan for `aws_ebs_volume` replacement and snapshot first.
- **PostgreSQL major version change:** if a replacement instance boots a newer base image with a different PostgreSQL major version, the role stops with an error instead of starting an empty cluster. The role does not upgrade clusters, and `pg_upgradecluster` cannot run on the new image (it needs the old version's binaries). Either:
  - keep the old major version: set `instance_ami` on the app to an image that ships it, apply, and run setup; or
  - move the data: on an instance with the old version, `pg_dump` the database to a file off the volume (for example S3). Then on the new version, move the old `/data/postgresql/<old major>` out of the way, run setup to create the new cluster, and restore the dump with `pg_restore` or `psql`.
- **The postgres user's ID** can differ on an image built later. When the cluster on `/data` is owned by another user ID, the role gives it to the `postgres` user before starting it.
- **An interrupted setup** can leave Debian's default cluster in `/var/lib` running. Before any SQL, the role reads the running server's `data_directory`, restarts PostgreSQL if it is not the `/data` cluster, and stops with an error if it still is not.

## Backups

The DLM snapshots are crash-consistent copies of `/data`. Postgres keeps its WAL on the same volume, so a snapshot restores like a server that lost power. They are not point-in-time recovery: you can lose the writes since the last snapshot, up to `snapshot_interval_hours`.

The default is one snapshot a day, kept for 7 days. For about an hour of worst-case loss, take one every hour and keep 72 (three days):

```hcl
postgres_database = {
  enabled                  = true
  snapshot_interval_hours  = 1
  snapshot_retention_count = 72
}
```

`snapshot_retention_count` counts snapshots, not days, so keep `interval × count` equal to how far back you want to go. EBS snapshots are incremental: each one stores only the blocks that changed since the previous one. More frequent snapshots cost more when the database changes a lot (vacuum and index rebuilds rewrite blocks too), and little when it is mostly idle. AWS bills for snapshot storage, and keeps it in S3.

Take an extra snapshot before risky changes:

```bash
mix terraform.create_ebs_snapshot my_app --description "before migration"
```

### Restore from a snapshot

This runbook has been checked against the Terraform and Ansible code only. It has not been run against AWS yet. Expect the app to be down from step 3 until step 7 completes.

1. **Find the snapshot.** DLM tags its snapshots with the policy ID. With hourly snapshots there can be dozens; pick the newest one taken before the problem. List the newest ones for the app:

   ```bash
   aws ec2 describe-snapshots --owner-ids self \
     --filters "Name=tag:PostgresDatabase,Values=/deploy_ex/<env>/<project>/<app>/postgres_password" \
     --query 'reverse(sort_by(Snapshots,&StartTime))[].[SnapshotId,StartTime,VolumeSize]' --output table
   ```

   If the filter returns nothing, filter on `tag:aws:dlm:lifecycle-policy-id` instead. Find the ID with `aws dlm get-lifecycle-policies`.

2. **Snapshot the current volume**, so the restore itself can be undone:

   ```bash
   mix terraform.create_ebs_snapshot my_app --description "before restore"
   ```

3. **Stop writes and release the volume.** Terraform detaches the current volume during the apply, and AWS can hang on a volume that is still mounted. On the instance (`mix deploy_ex.ssh my_app`):

   ```bash
   systemctl stop my_app
   systemctl stop postgresql
   umount /data
   ```

   The app is down from here.

4. **Point the volume at the snapshot.** In `variables.tf`:

   ```hcl
   ebs = {
     enable_secondary      = true
     secondary_size        = 20                 # at least the snapshot's size
     secondary_snapshot_id = "snap-0123456789abcdef0"
   }
   ```

5. **Plan, then apply.**

   ```bash
   mix terraform.plan
   mix terraform.apply
   ```

   The plan must show these replacements and nothing unexpected:
   - the app's `aws_ebs_volume` (a new `snapshot_id` forces a new volume)
   - its `aws_volume_attachment`
   - its `aws_instance`, because the volume ID is part of the instance's user data

   The old data volume is **deleted**, which is why step 2 matters. The password, SSM parameter and snapshot policy do not change.

6. **Wait for the new instance to boot.** cloud-init mounts the restored volume on `/data` (it keeps the existing filesystem), then starts the app from the release bucket. Postgres is not installed yet, so the app cannot connect and systemd keeps restarting it.

7. **Run setup.** The `setup-new-nodes` workflow picks up the new instance within 15 minutes, or run it yourself:

   ```bash
   mix ansible.setup --only my_app
   ```

   If the role stops with "/data is not mounted", the volume attached after cloud-init stopped waiting for it (120 s). Run `/usr/local/sbin/prepare-ebs-volume.sh` on the instance, then run setup again.

   The role finds the cluster on `/data` and uses it. It also writes the app's `DATABASE_URL` drop-in again. It re-applies the password from SSM, so the restored role matches the current password. Postgres replays its WAL on start, as after a power loss. The app connects on its next restart.

8. **Check the data,** for example with `psql` on the instance (`sudo -u postgres psql my_app`). If the restore is wrong, repeat from step 3 with the snapshot from step 2.

9. **Leave `secondary_snapshot_id` in place.** Removing it later changes the volume's `snapshot_id` again, so Terraform would replace the volume with an empty one. The new instance carries the `PostgresDatabase` tag, so scheduled snapshots continue on the restored volume.

If you need logical backups as well, run `pg_dump` on the instance (`mix deploy_ex.ssh my_app`). `mix terraform.dump_database` and `mix terraform.restore_database` work with RDS only.

## Warnings

- Removing `ebs.enable_secondary`, removing the app, or `terraform destroy` deletes the data volume and the database with it. DLM snapshots that already exist are kept.
- QA nodes do not get the tag, so a QA node of this app has no database.
- **No AMIs.** `save_ami` skips instances running Postgres, and Terraform rejects `use_latest_ami` together with the option. A saved AMI would include the env file with the password and a snapshot of `/data`. Instances of this app always boot from the base image and need `ansible.setup`.
- **Terraform state holds the password.** Both `random_password` and the SSM parameter's value are stored in plain text in the Terraform state. Anyone who can read the state bucket can read the password.
- **Encryption at rest** depends on your account's EBS default encryption setting: the data volume does not set `encrypted`. Turning it on for an existing volume means replacing it (snapshot, then restore into an encrypted volume).
- **Instance tags are not protected.** The shared instance role has `ec2:CreateTags` on all resources (pre-existing). Any instance in the environment can change another instance's tags, including `PostgresDatabase`. The snapshot policy would then stop matching that instance, and its next `ansible.setup` would read a different SSM parameter. The next `terraform apply` puts the tag back.
- **Reading the password is not isolated per app.** All instances in an environment share one IAM role with `ssm:GetParameter` on `/deploy_ex/<env>/*`, so any instance in the environment can read every app's Postgres password. Postgres listens on localhost only, so a read password is usable only from that app's own instance. Treat every instance in the environment as trusted with these passwords. **Overwriting it is blocked:** the role has an explicit `Deny` on `ssm:PutParameter` for `/deploy_ex/<env>/*/postgres_password`. Only Terraform, running as your own AWS identity, writes it. Other writes under `/deploy_ex/<env>/` (such as `save_ami`'s `latest_ami`) are unchanged.
- The identity that runs `terraform.apply` needs Data Lifecycle Manager permissions (`dlm:*`) and `ssm:PutParameter`, which an RDS-only setup did not use.

See also: [Terraform Variables](../reference/terraform_variables.md#postgres_database) | [Database Operations](database_operations.md)
