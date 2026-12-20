defmodule DeployEx.FreshNodeBootTest do
  use ExUnit.Case, async: true

  # A node launched from a baked image must not start the baked release, and
  # must not race two certificate renewals at boot. The roles and the module
  # are Ansible/Jinja/HCL content, so this checks the raw files and the parsed
  # task lists, like ipv6_role_test.exs and aws_instance_module_test.exs.

  @priv_dir Path.expand("../../priv", __DIR__)
  @roles_dir Path.join(@priv_dir, "ansible/roles")
  @module_dir Path.join(@priv_dir, "terraform/modules/aws-instance")

  defp read_role_file(path), do: File.read!(Path.join(@roles_dir, path))
  defp read_module_file(path), do: File.read!(Path.join(@module_dir, path))
  defp read_role_yaml(path), do: YamlElixir.read_from_file!(Path.join(@roles_dir, path))

  defp save_ami_block do
    Enum.find(read_role_yaml("save_ami/tasks/main.yaml"), &Map.has_key?(&1, "block"))
  end

  defp task_names(tasks), do: Enum.map(tasks, & &1["name"])

  defp index_of_name(tasks, fragment) do
    Enum.find_index(tasks, &String.contains?(&1["name"], fragment))
  end

  describe "deploy_node service unit" do
    test "is ordered after cloud-init.target" do
      unit = read_role_file("deploy_node/templates/erlang_systemd.service.j2")

      assert unit =~ "\nAfter=network.target cloud-init.target\n"
    end
  end

  describe "save_ami" do
    test "disables the service before create-image and enables it right after" do
      tasks = save_ami_block()["block"]

      disable = index_of_name(tasks, "Disable the service")
      create = index_of_name(tasks, "Create AMI")
      enable = index_of_name(tasks, "Enable the service again right after")

      assert is_integer(disable) and is_integer(create) and is_integer(enable)
      assert disable < create
      assert create + 2 === enable
      assert Enum.at(tasks, create + 1)["include_tasks"] === "restore_certificates.yaml"
    end

    test "enables the service again in always:" do
      assert [_restore_certificates, task] = save_ami_block()["always"]

      assert task["systemd"] === %{"name" => "{{ app_name }}", "enabled" => true}
      assert task["when"] =~ "app_unit_check.rc"
    end

    test "touches the unit only when it exists" do
      tasks = save_ami_block()["block"]

      for fragment <- ["Disable the service", "Enable the service again right after"] do
        assert Enum.at(tasks, index_of_name(tasks, fragment))["when"] === "app_unit_check.rc == 0"
      end

      check = Enum.at(tasks, index_of_name(tasks, "Check the service unit"))

      assert check["command"] === "systemctl cat {{ app_name }}"
      assert check["failed_when"] === false
    end

    test "the block keeps its guards, so always: is skipped with it" do
      assert save_ami_block()["when"] =~ "save_ami_enabled"
      assert "Create AMI from current instance" in task_names(save_ami_block()["block"])
    end
  end

  describe "letsencrypt boot renewal" do
    test "the boot check passes --no-random-sleep-on-renew through the renewal script" do
      assert read_role_file("letsencrypt/templates/check-certificates.sh.j2") =~
               "exec /usr/local/bin/renew-certificates.sh --no-random-sleep-on-renew\n"

      renew = read_role_file("letsencrypt/templates/renew-certificates.sh.j2")

      assert length(Regex.scan(~r/certbot renew --non-interactive "\$@"/, renew)) === 3
    end

    test "the renewal timer is not persistent" do
      timer = read_role_file("letsencrypt/templates/cert-renewal.timer.j2")

      assert timer =~ "\nPersistent=false\n"
      refute timer =~ "Persistent=true"
    end

    test "the rc.local line is removed, not added" do
      tasks = read_role_yaml("letsencrypt/tasks/main.yml") |> flatten_tasks()

      assert [task] =
               Enum.filter(tasks, &(get_in(&1, ["lineinfile", "path"]) === "/etc/rc.local"))

      assert task["lineinfile"]["state"] === "absent"
      assert task["lineinfile"]["line"] === "/usr/local/bin/check-certificates.sh"
      refute Map.has_key?(task["lineinfile"], "insertbefore")
    end

    test "the packaged certbot timers are disabled where they exist" do
      tasks = read_role_yaml("letsencrypt/tasks/main.yml") |> flatten_tasks()

      assert [probe] = Enum.filter(tasks, &(&1["register"] === "packaged_certbot_timers"))
      assert probe["loop"] === ["snap.certbot.renew.timer", "certbot.timer"]
      assert probe["failed_when"] === false

      assert [disable] = Enum.filter(tasks, &(get_in(&1, ["systemd", "enabled"]) === false))
      assert disable["when"] === "item.rc == 0"
      assert disable["systemd"]["state"] === "stopped"
    end
  end

  describe "aws-instance module" do
    test "wait_for_certificate defaults to true" do
      variables = read_module_file("variables.tf")

      assert variables =~
               ~r/variable "wait_for_certificate" \{[^}]*type\s+= bool\s+default\s+= true\s+nullable\s+= false/
    end

    test "the single instance never waits, the launch templates follow the variable" do
      main = read_module_file("main.tf")

      assert length(Regex.scan(~r/wait_for_certificate = false/, main)) === 1
      assert length(Regex.scan(~r/wait_for_certificate = var\.wait_for_certificate/, main)) === 2
    end

    test "both autoscaling groups allow 300 seconds before health checks count" do
      main = read_module_file("main.tf")

      assert length(Regex.scan(~r/health_check_grace_period = 300\n/, main)) === 2
      refute main =~ "health_check_grace_period = 60"
    end

    test "the certificate wait sits inside the wait_for_certificate conditional" do
      template =
        "cloud_init_data.yaml.tftpl"
        |> read_module_file()
        |> String.replace(~r/%\{ if fetch_shared_certificate \}.*?%\{ endif \}/s, "")

      assert [_, wait_block, _] =
               String.split(template, ~r/%\{ (?:if wait_for_certificate|endif) \}/)

      assert wait_block =~ "timeout 5 openssl x509 -checkend 300"
      assert wait_block =~ "CERT_WAIT_SECONDS=\"$${CERT_WAIT_SECONDS:-120}\""
      assert wait_block =~ "|| true"
      refute String.contains?(template, "%{ if wait_for_certificate ~}")
    end

    test "the wait only considers certificates certbot renews" do
      template = read_module_file("cloud_init_data.yaml.tftpl")

      assert template =~ ~s|[ -f "/etc/letsencrypt/renewal/$${CERT_NAME}.conf" ]|
    end
  end

  defp flatten_tasks(entries) do
    Enum.flat_map(entries, fn entry ->
      case entry do
        %{"block" => block} -> flatten_tasks(block)
        task -> [task]
      end
    end)
  end
end
