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
         # snapshot_retention_count = 7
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

Terraform rejects `postgres_database.enabled = true` when `ebs.enable_secondary` is not `true`, when `instance_count` is more than 1, or when autoscaling is on.

## What gets created

Terraform (`postgres_database.tf`), only for apps with `enabled = true`:

- A 32-character random password (`random_password`), kept in Terraform state.
- An SSM SecureString parameter holding it: `/deploy_ex/<env>/<project>/<app>/postgres_password`. The shared instance role can already read `/deploy_ex/<env>/*`.
- A `PostgresDatabase` tag on the app's instance (its value is the SSM parameter name). Ansible uses it to find the instances, and the snapshot policy uses it to find what to back up.
- A Data Lifecycle Manager policy that snapshots the `/data` volume daily at 03:00 UTC and keeps the last `snapshot_retention_count` (default 7). It also creates one IAM role for DLM per project and environment.
- An output `postgres_databases` with each app's SSM parameter name.

No security group rule is added. Postgres is never reachable from the network.

Ansible (the `postgres_database` role in every app's setup playbook, skipped on instances without the tag):

- Fails if `/data` is not a mounted volume, so the database never lands on the root volume.
- Installs `postgresql` from the Debian archive.
- On first setup, moves the new cluster to `/data/postgresql/<major>/main`. If `/data` already holds a cluster for that major version, it uses it as is.
- Sets `listen_addresses = 'localhost'`. Debian's default `pg_hba.conf` already allows only local socket and loopback connections, with a password for TCP.
- Adds a systemd drop-in so Postgres starts only after `/data` is mounted.
- Reads the password from SSM and creates the role and database (both named after the app) if they are missing. It re-applies the password on every run, so the role always matches SSM.

Override the names with `postgres_database_name` / `postgres_database_user` in `group_vars` if needed.

## Give the app its DATABASE_URL

Same as with RDS: you put the URL in the `__DEPLOY_EX__DATABASE_URL` GitHub secret (see [Deploying Releases](deploying_releases.md#secrets-convention)). The host is `localhost`:

```bash
aws ssm get-parameter --with-decryption \
  --name /deploy_ex/<env>/<project>/<app>/postgres_password \
  --query Parameter.Value --output text
```

```
ecto://<app>:<password>@localhost/<app>
```

The password is never written to a committed file.

## Reboots and instance replacement

- **Reboot:** `/data` is in `/etc/fstab`, and Postgres waits for it, so the database comes back with the instance.
- **Instance replacement:** the `/data` volume is a separate Terraform resource. It is re-attached to the new instance, and cloud-init keeps its existing filesystem. The new instance has no Postgres until `ansible.setup` runs (the `setup-new-nodes` workflow does this, or run it by hand). The role then finds the cluster on `/data` and uses it. Until then the app cannot connect.
- **PostgreSQL major version change:** if a newer base image ships a different major version, the role stops with an error instead of starting an empty cluster. Upgrade the cluster by hand (`pg_upgradecluster`) first.

## Backups

The daily DLM snapshots are crash-consistent copies of `/data`. Postgres keeps its WAL on the same volume, so a snapshot restores like a server that lost power. They are not point-in-time recovery: you can lose up to a day of writes.

Take an extra snapshot before risky changes:

```bash
mix terraform.create_ebs_snapshot my_app --description "before migration"
```

To restore, snapshot the current volume first, then set `ebs.secondary_snapshot_id = "snap-..."` and run `mix terraform.apply`. Terraform replaces the data volume (and, because the volume ID is in the user data, the instance) with one built from the snapshot. Run `mix ansible.setup --only my_app` afterwards.

If you need logical backups as well, run `pg_dump` on the instance (`mix deploy_ex.ssh my_app`). `mix terraform.dump_database` and `mix terraform.restore_database` work with RDS only.

## Warnings

- Removing `ebs.enable_secondary`, removing the app, or `terraform destroy` deletes the data volume and the database with it. DLM snapshots that already exist are kept.
- QA nodes do not get the tag, so a QA node of this app has no database.
- The identity that runs `terraform.apply` needs Data Lifecycle Manager permissions (`dlm:*`) and `ssm:PutParameter`, which an RDS-only setup did not use.

See also: [Terraform Variables](../reference/terraform_variables.md#postgres_database) | [Database Operations](database_operations.md)
