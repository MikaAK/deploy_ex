defmodule DeployEx.PostgresDatabaseTest do
  use ExUnit.Case, async: true

  # `postgres_database = { enabled = true }` on an app in the `<app>_project`
  # map runs PostgreSQL on that app's own instance instead of RDS. Whether a
  # given app has it on is decided by Terraform at plan time (for_each over
  # the enabled apps), so the rendered templates are the same for every
  # consumer; these tests pin the rendered wiring. Role files are Ansible
  # content, asserted raw like test/deploy_ex/mimir_role_test.exs.

  alias DeployEx.PrivRenderer

  @role_dir Path.expand("../../priv/ansible/roles/postgres_database", __DIR__)

  setup_all do
    {:ok, default_dir} = PrivRenderer.render_to_temp(app_name: "my_app", kebab_app_name: "my-app")

    {:ok, no_db_dir} =
      PrivRenderer.render_to_temp(app_name: "my_app", kebab_app_name: "my-app", no_database: true)

    on_exit(fn ->
      File.rm_rf!(default_dir)
      File.rm_rf!(no_db_dir)
    end)

    %{default_dir: default_dir, no_db_dir: no_db_dir}
  end

  defp read_rendered(dir, path), do: File.read!(Path.join(dir, path))
  defp role_tasks, do: File.read!(Path.join(@role_dir, "tasks/main.yaml"))

  # SECTION: Terraform variable shape

  describe "variables.tf — postgres_database option" do
    test "adds an optional postgres_database object, disabled by default", %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "postgres_database = optional(object({"
      assert variables =~ ~r/enabled\s+= optional\(bool, false\)/
      assert variables =~ "snapshot_retention_count = optional(number, 7)"
    end

    test "refuses an enabled app without a secondary EBS data volume", %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "postgres_database.enabled requires ebs.enable_secondary = true"
    end

    test "refuses an enabled app with more than one instance or autoscaling", %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "postgres_database.enabled requires a single instance"
    end
  end

  # SECTION: Terraform resources

  describe "postgres_database.tf" do
    test "creates every resource only for apps with postgres_database.enabled", %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      assert resources =~ "for key, project in var.my_app_project : key => project"
      assert resources =~ "if try(project.postgres_database.enabled, false) == true"
      assert resources =~ ~s(resource "random_password" "postgres_database")
      assert resources =~ ~s(resource "aws_ssm_parameter" "postgres_database_password")
      assert resources =~ ~s(resource "aws_dlm_lifecycle_policy" "postgres_database_snapshots")
    end

    test "stores the password as a SecureString under the instance role's /deploy_ex/<env>/ prefix",
         %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      assert resources =~ ~s(type        = "SecureString")
      assert resources =~ ~S("/deploy_ex/${var.environment}/${var.project_name}/${key}/postgres_password")
    end

    test "snapshots only the data volume, not the boot volume", %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      assert resources =~ ~s(resource_types = ["INSTANCE"])
      assert resources =~ "exclude_boot_volume = true"
      assert resources =~ "count = each.value.postgres_database.snapshot_retention_count"
    end

    test "opens no network port for Postgres", %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      refute resources =~ "5432"
      refute resources =~ "aws_security_group"
    end

    test "is rendered even when RDS is turned off", %{no_db_dir: dir} do
      assert File.exists?(Path.join(dir, "terraform/postgres_database.tf"))
    end
  end

  describe "ec2.tf — instance tag that marks the app for the Ansible role" do
    test "merges the PostgresDatabase tag into the app's own tags", %{default_dir: dir} do
      ec2 = read_rendered(dir, "terraform/ec2.tf")

      assert ec2 =~
               "merge(try(each.value.tags, null), local.postgres_database_instance_tags[each.key])"
    end
  end

  # SECTION: RDS fully off

  describe "--no-database" do
    test "leaves no RDS database and no databases output", %{no_db_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")
      outputs = read_rendered(dir, "terraform/outputs.tf")

      assert variables =~ ~r/variable "resource_databases" \{.*?default = \{\}\n\}/s
      refute outputs =~ ~s(output "databases")
    end
  end

  # SECTION: Ansible wiring

  describe "ansible inventory and setup playbook" do
    test "inventory exposes the password parameter from the instance tag", %{default_dir: dir} do
      inventory = read_rendered(dir, "ansible/aws_ec2.yaml")

      assert inventory =~
               "postgres_database_password_parameter: tags['PostgresDatabase'] | default('')"
    end

    test "inventory gives the role the Terraform region for its SSM call", %{default_dir: dir} do
      inventory = read_rendered(dir, "ansible/aws_ec2.yaml")

      assert inventory =~
               ~s(postgres_database_aws_region: "'#{DeployEx.Config.aws_region()}'")
    end

    test "every app setup playbook includes the postgres_database role after awscli",
         %{default_dir: dir} do
      playbook = read_rendered(dir, "ansible/setup/deploy_ex.yaml")

      assert playbook =~ ~r/- awscli\n\s+- postgres_database\n/
    end
  end

  describe "postgres_database role" do
    test "does nothing unless the instance carries the PostgresDatabase tag" do
      assert role_tasks() =~ "when: postgres_database_password_parameter | default('') != ''"
    end

    test "fails instead of putting the database on the root volume when /data is not mounted" do
      tasks = role_tasks()

      assert tasks =~ "mountpoint -q /data"
      assert tasks =~ "fail:"
    end

    test "installs PostgreSQL from the distro" do
      assert role_tasks() =~ ~r/apt:\n\s+name: postgresql\n/
    end

    test "keeps the data directory on /data and only seeds it when it holds no cluster yet" do
      tasks = role_tasks()

      assert tasks =~ "/data/postgresql/{{ postgres_database_version }}/main"
      assert tasks =~ "PG_VERSION"
      assert tasks =~ "data_directory = '{{ postgres_database_data_dir }}'"
      refute tasks =~ "initdb"
      refute tasks =~ "rm -rf"
    end

    test "listens on localhost only" do
      assert role_tasks() =~ "listen_addresses = 'localhost'"
    end

    test "starts Postgres only once /data is mounted" do
      assert role_tasks() =~ "RequiresMountsFor=/data"
    end

    test "reads the password from SSM with an explicit region and never logs it" do
      tasks = role_tasks()

      assert tasks =~ "aws ssm get-parameter"
      assert tasks =~ "--with-decryption"
      assert tasks =~ "--region {{ postgres_database_aws_region }}"
      assert tasks =~ "no_log: true"
    end

    test "creates the role and database idempotently" do
      tasks = role_tasks()

      assert tasks =~ "WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname"
      assert tasks =~ "WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname"
      assert tasks =~ "\\gexec"
    end

    test "names the database and role after the app by default" do
      defaults = File.read!(Path.join(@role_dir, "defaults/main.yaml"))

      assert defaults =~ ~s(postgres_database_name: "{{ app_name }}")
      assert defaults =~ ~s(postgres_database_user: "{{ app_name }}")
    end
  end
end
