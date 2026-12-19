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

    test "refuses a snapshot retention DLM would reject at apply time", %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "snapshot_retention_count must be a whole number from 1 to 1000"
    end

    test "takes a snapshot interval, daily by default, limited to the hours DLM accepts",
         %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "snapshot_interval_hours  = optional(number, 24)"
      assert variables =~ "contains([1, 2, 3, 4, 6, 8, 12, 24], try(project.postgres_database.snapshot_interval_hours, 24))"
      assert variables =~ "snapshot_interval_hours must be one of 1, 2, 3, 4, 6, 8, 12 or 24"
    end

    test "refuses an enabled app that boots from the latest saved AMI", %{default_dir: dir} do
      variables = read_rendered(dir, "terraform/variables.tf")

      assert variables =~ "try(project.use_latest_ami, false) != true"
      assert variables =~ "postgres_database.enabled cannot be combined with use_latest_ami"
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

    test "snapshots at the app's configured interval", %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      assert resources =~ "interval      = each.value.postgres_database.snapshot_interval_hours"
      refute resources =~ "interval      = 24"
    end

    test "opens no network port for Postgres anywhere in the rendered Terraform",
         %{default_dir: default_dir, no_db_dir: no_db_dir} do
      terraform_files =
        Enum.flat_map([default_dir, no_db_dir], &Path.wildcard(Path.join(&1, "terraform/**/*.tf")))

      assert length(terraform_files) > 10
      assert Enum.filter(terraform_files, &(File.read!(&1) =~ "5432")) === []
      refute read_rendered(default_dir, "terraform/postgres_database.tf") =~ "aws_security_group"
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

    test "keeps the data directory on /data and never initialises over it" do
      tasks = role_tasks()

      assert tasks =~ "/data/postgresql/{{ postgres_database_version }}/main"
      assert tasks =~ "data_directory = '{{ postgres_database_data_dir }}'"
      refute tasks =~ "initdb"
      refute tasks =~ "rm -rf"
    end

    test "seeds /data through a temporary copy that is moved into place only when complete" do
      tasks = enabled_block_tasks()
      seed_dir_fact = find_task!(tasks, "Set PostgreSQL paths")["set_fact"]["postgres_database_seed_dir"]

      leftover = find_task!(tasks, "Remove a leftover seed copy from an interrupted run")
      copy = find_task!(tasks, "Copy the new cluster to a temporary directory on /data")
      move = find_task!(tasks, "Move the copied cluster into place")

      assert seed_dir_fact === "/data/.postgresql-seed"
      assert leftover["file"] === %{"path" => "{{ postgres_database_seed_dir }}", "state" => "absent"}

      assert copy["command"] ===
               "cp -a /var/lib/postgresql/{{ postgres_database_version }}/main {{ postgres_database_seed_dir }}"

      assert move["command"] === "mv -T {{ postgres_database_seed_dir }} {{ postgres_database_data_dir }}"

      for task <- [leftover, copy, move] do
        assert task["when"] === "not postgres_database_existing_cluster.stat.exists"
      end

      assert task_index(tasks, leftover) < task_index(tasks, copy)
      assert task_index(tasks, copy) < task_index(tasks, move)
      refute inspect(tasks) =~ "creates"
    end

    test "creates only the parents of the data directory, so the move is a rename" do
      tasks = enabled_block_tasks()

      assert find_task!(tasks, "Create the data directory parents on /data")["loop"] ===
               ["/data/postgresql", "/data/postgresql/{{ postgres_database_version }}"]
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

    test "turns off statement logging in the session before the password is sent" do
      sql = find_task!(enabled_block_tasks(), "Create the app role and database")["args"]["stdin"]
      alter_at = :binary.match(sql, "ALTER ROLE") |> elem(0)

      for setting <- [
            "SET log_min_error_statement = panic;",
            "SET log_statement = 'none';",
            "SET log_min_duration_statement = -1;",
            "SET log_min_duration_sample = -1;"
          ] do
        assert {setting_at, _} = :binary.match(sql, setting)
        assert setting_at < alter_at
      end
    end

    test "refuses role and database names that are not plain identifiers" do
      task = find_task!(enabled_block_tasks(), "Check the database and role names")

      assert task["assert"]["that"] === [
               "postgres_database_name is match('^[A-Za-z0-9_-]{1,63}$')",
               "postgres_database_user is match('^[A-Za-z0-9_-]{1,63}$')"
             ]

      tasks = enabled_block_tasks()
      assert task_index(tasks, task) < task_index(tasks, find_task!(tasks, "Create the app role and database"))
    end

    test "names the database and role after the app by default" do
      defaults = File.read!(Path.join(@role_dir, "defaults/main.yaml"))

      assert defaults =~ ~s(postgres_database_name: "{{ app_name }}")
      assert defaults =~ ~s(postgres_database_user: "{{ app_name }}")
    end
  end

  describe "iam.tf — instance role" do
    test "denies instances writing any app's Postgres password, keeping other SSM writes",
         %{default_dir: dir} do
      iam = read_rendered(dir, "terraform/iam.tf")

      assert iam =~ ~r/Effect = "Deny"\s+Action = \[\s+"ssm:PutParameter"\s+\]\s+Resource = "arn:aws:ssm:\*:\*:parameter\/deploy_ex\/\$\{var.environment\}\/\*\/postgres_password"/
      assert iam =~ ~r/"ssm:GetParameter",\s+"ssm:PutParameter"\s+\]\s+Resource = "arn:aws:ssm:\*:\*:parameter\/deploy_ex\/\$\{var.environment\}\/\*"/
    end
  end

  describe "save_ami role" do
    test "never bakes an AMI of an instance that runs Postgres" do
      [save_ami] = YamlElixir.read_from_file!(Path.join(@role_dir, "../save_ami/tasks/main.yaml"))

      assert save_ami["when"] ===
               "(save_ami_enabled | default(true)) and not (qa_node | default(false)) " <>
                 "and (postgres_database_password_parameter | default('')) == ''"
    end
  end

  # SECTION: runtime DATABASE_URL for the app's systemd unit

  describe "postgres_database role — runtime DATABASE_URL" do
    setup do
      %{
        enabled_tasks: enabled_block_tasks(),
        all_tasks: role_tasks_yaml(),
        defaults: YamlElixir.read_from_file!(Path.join(@role_dir, "defaults/main.yaml"))
      }
    end

    test "the env var name defaults to DATABASE_URL and is a role default", %{defaults: defaults} do
      assert defaults["postgres_database_env_var"] === "DATABASE_URL"
    end

    test "writes the URL into a root-only env file", %{enabled_tasks: tasks, defaults: defaults} do
      task = find_task!(tasks, "Write the app's database URL")

      assert task["copy"]["dest"] === "{{ postgres_database_env_file }}"
      assert task["copy"]["mode"] === "0600"
      assert task["copy"]["owner"] === "root"

      assert task["copy"]["content"] ===
               "{{ postgres_database_env_var }}=ecto://{{ postgres_database_user }}:{{ postgres_database_password.stdout }}@localhost/{{ postgres_database_name }}\n"

      assert defaults["postgres_database_env_file"] ===
               "/etc/deploy_ex/{{ app_name }}/postgres_database.env"
    end

    test "loads the env file into the app's unit through a drop-in", %{enabled_tasks: tasks, defaults: defaults} do
      task = find_task!(tasks, "Load the database URL into the app's systemd unit")

      assert task["copy"]["dest"] === "{{ postgres_database_app_dropin }}"
      assert task["copy"]["content"] ===
               "[Unit]\nAfter=postgresql@{{ postgres_database_version }}-main.service\n" <>
                 "Wants=postgresql@{{ postgres_database_version }}-main.service\n\n" <>
                 "[Service]\nEnvironmentFile={{ postgres_database_env_file }}\n"

      assert defaults["postgres_database_app_dropin"] ===
               "/etc/systemd/system/{{ app_name }}.service.d/postgres-database.conf"
    end

    test "restarts the app only when the URL or drop-in changed and the app is active",
         %{enabled_tasks: tasks} do
      task = find_task!(tasks, "Restart the app to pick up the database URL")

      assert task["systemd"]["name"] === "{{ app_name }}"
      assert task["systemd"]["state"] === "restarted"
      assert task["systemd"]["daemon_reload"] === true
      assert task["when"] =~ "postgres_database_env_file_result.changed"
      assert task["when"] =~ "postgres_database_app_dropin_result.changed"
      assert task["when"] =~ "postgres_database_app_state.stdout == 'active'"
    end

    test "refuses a password that would need URL encoding", %{enabled_tasks: tasks} do
      task = find_task!(tasks, "Check the password is URL-safe")

      assert task["assert"]["that"] === ["postgres_database_password.stdout is match('^[A-Za-z0-9]+$')"]
      assert task["no_log"] === true
    end

    test "never logs a task that touches the password, the URL or the env file content",
         %{all_tasks: tasks} do
      touching = tasks |> flatten_tasks() |> Enum.filter(&touches_secret?/1)

      assert touching |> Enum.map(&(&1["name"])) |> Enum.sort() === [
               "Check the password is URL-safe",
               "Create the app role and database",
               "Read the database password from SSM",
               "Write the app's database URL"
             ]

      assert Enum.all?(touching, &(&1["no_log"] === true))
    end

    test "only cleans up when the inventory explicitly says the tag is absent", %{defaults: defaults} do
      refute Map.has_key?(defaults, "postgres_database_password_parameter")
    end

    test "removes the env file and drop-in from instances without the tag", %{all_tasks: tasks} do
      cleanup_block = find_task!(tasks, "postgres_database cleanup")

      assert cleanup_block["when"] ===
               "postgres_database_password_parameter is defined and postgres_database_password_parameter == ''"

      removed_paths =
        cleanup_block["block"]
        |> Enum.filter(&(get_in(&1, ["file", "state"]) === "absent"))
        |> Enum.map(&get_in(&1, ["file", "path"]))
        |> Enum.sort()

      assert removed_paths === ["{{ postgres_database_app_dropin }}", "{{ postgres_database_env_file }}"]
    end
  end

  describe "postgres_database.tf — password alphabet" do
    test "generates an alphanumeric password, so the URL needs no encoding", %{default_dir: dir} do
      resources = read_rendered(dir, "terraform/postgres_database.tf")

      assert resources =~ ~r/resource "random_password" "postgres_database" \{.*?special = false\n/s
    end
  end

  defp role_tasks_yaml, do: YamlElixir.read_from_file!(Path.join(@role_dir, "tasks/main.yaml"))

  defp enabled_block_tasks, do: find_task!(role_tasks_yaml(), "postgres_database")["block"]

  defp task_index(tasks, task), do: Enum.find_index(tasks, &(&1 === task))

  defp flatten_tasks(tasks), do: Enum.flat_map(tasks, &([&1 | flatten_tasks(&1["block"] || [])]))

  defp touches_secret?(%{"block" => _}), do: false

  defp touches_secret?(task) do
    body = inspect(Map.drop(task, ["name"]))

    body =~ ~r/postgres_database_password(?!_parameter)|ecto:\/\// or
      get_in(task, ["copy", "dest"]) === "{{ postgres_database_env_file }}" or
      get_in(task, ["template", "dest"]) === "{{ postgres_database_env_file }}"
  end

  defp find_task!(tasks, name) do
    case Enum.find(tasks, &(&1["name"] === name)) do
      nil -> flunk("no task named #{inspect(name)}")
      task -> task
    end
  end
end
