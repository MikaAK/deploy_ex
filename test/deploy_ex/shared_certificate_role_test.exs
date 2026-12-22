defmodule DeployEx.SharedCertificateRoleTest do
  use ExUnit.Case, async: true

  # The role, the units and the cloud-init template are Ansible/Jinja/HCL
  # content: these tests read the raw files and the parsed task lists, like
  # fresh_node_boot_test.exs. The behaviour of the fetch script and of the
  # save_ami tasks is exercised in real systemd by
  # shared_certificate_script_test.exs and save_ami_certificates_test.exs.

  @priv_dir Path.expand("../../priv", __DIR__)
  @roles_dir Path.join(@priv_dir, "ansible/roles")
  @module_dir Path.join(@priv_dir, "terraform/modules/aws-instance")

  defp read_role_file(path), do: File.read!(Path.join(@roles_dir, path))
  defp read_role_yaml(path), do: YamlElixir.read_from_file!(Path.join(@roles_dir, path))

  defp index_of_name(tasks, fragment) do
    Enum.find_index(tasks, &String.contains?(&1["name"], fragment))
  end

  describe "fetch units" do
    test "the timer is daily, randomized and not persistent" do
      timer = read_role_file("shared_certificate/templates/shared-certificate-fetch.timer.j2")

      assert timer =~ "\nOnCalendar=daily\n"
      assert timer =~ "\nRandomizedDelaySec=1h\n"
      assert timer =~ "\nPersistent=false\n"
      refute timer =~ "Persistent=true"
    end

    test "the service is a oneshot that restarts nothing" do
      service = read_role_file("shared_certificate/templates/shared-certificate-fetch.service.j2")

      assert service =~ "\nType=oneshot\n"
      assert service =~ "\nExecStart=/usr/local/bin/fetch-shared-certificate.sh\n"
      refute service =~ "restart"
    end
  end

  describe "fetch script" do
    setup do
      %{script: read_role_file("shared_certificate/templates/fetch-shared-certificate.sh.j2")}
    end

    test "uses only plain Jinja variables, all defined in the role defaults", %{script: script} do
      defaults = read_role_yaml("shared_certificate/defaults/main.yml")
      variables = ~r/\{\{ (\w+)(?: \| join\('.*?'\))? \}\}/ |> Regex.scan(script) |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq()

      refute script =~ ~r/\{%|\{#/
      assert Enum.sort(variables) === Enum.sort(Map.keys(defaults) -- ["shared_certificate_enabled"])
    end

    test "every openssl call is bounded by timeout", %{script: script} do
      all_calls = ~r/\bopenssl (?:x509|pkey|verify)\b/ |> Regex.scan(script) |> length()
      bounded_calls = ~r/timeout 5 openssl (?:x509|pkey|verify)\b/ |> Regex.scan(script) |> length()

      assert all_calls === 8
      assert bounded_calls === all_calls
    end

    test "every aws call is killed after its bound when TERM is ignored", %{script: script} do
      assert script =~ ~s|timeout -k 5 "${AWS_TIMEOUT}" aws ssm get-parameter|
      assert length(Regex.scan(~r/\baws ssm\b/, script)) === 1
    end

    test "restarts only with try-restart, after the renames, and only for a new set", %{script: script} do
      assert script =~ "systemctl try-restart"
      refute script =~ ~r/systemctl restart/
      assert script =~ ~s|if [ "${installed_serial}" != "${new_serial}" ]; then\n  restart_units_for_new_set|
      assert position(script, "restart_units_for_new_set\nfi") > position(script, ~s|mv -f "${WORK_DIR}/${file}"|)
    end

    test "writes the marker before it reads anything or writes any key file", %{script: script} do
      assert position(script, "\nwrite_marker || fail ") < position(script, ~s|ssm_get "${SET_ROOT}/current"|)
      assert length(Regex.scan(~r/^write_marker \|\| fail/m, script)) === 1
    end

    test "parses every certificate block with a bounded openssl", %{script: script} do
      assert script =~ "timeout=5"
      assert script =~ ~s|["openssl", "x509", "-noout"]|
    end

    test "writes the marker save_ami strips by, and checks the parts hold certificates only", %{script: script} do
      assert script =~ ~s|MARKER_FILE="${LIVE_DIR}/.deploy_ex_shared_certificate"|
      assert script =~ ~s|check_certificate_blocks_only "${WORK_DIR}/cert.pem" 1 1 cert|
      assert script =~ ~s|check_certificate_blocks_only "${WORK_DIR}/chain.pem" 1 100 chain|
    end

    test "never takes a private key from anywhere but the store", %{script: script} do
      refute script =~ "PRIVATE KEY"
      assert script =~ "--with-decryption"
    end
  end

  describe "role tasks" do
    setup do
      %{tasks: read_role_yaml("shared_certificate/tasks/main.yml") |> flatten_tasks()}
    end

    test "turns certbot off only after the first fetch, and fails the play when it failed", %{tasks: tasks} do
      fetch = index_of_name(tasks, "Fetch the certificate once")
      remove_conf = index_of_name(tasks, "Remove the renewal configuration")
      remaining = index_of_name(tasks, "List the renewal configurations that are left")
      probe = index_of_name(tasks, "Check which per-node certbot renewal units exist")
      disable = index_of_name(tasks, "Disable per-node certbot renewal")
      fail = index_of_name(tasks, "Fail the play when the first fetch failed")

      assert fetch < remove_conf and remove_conf < remaining and remaining < probe and probe < disable and disable < fail
      assert Enum.at(tasks, disable)["when"] =~ "item.rc"
      assert Enum.at(tasks, remove_conf)["when"] === "shared_certificate_first_fetch.rc == 0"
      assert Enum.at(tasks, fail)["when"] === "shared_certificate_first_fetch.rc != 0"

      assert Enum.at(tasks, probe)["when"] === [
               "shared_certificate_first_fetch.rc == 0",
               "shared_certificate_remaining_renewals.matched == 0"
             ]
    end

    test "removes the host's renewal configuration", %{tasks: tasks} do
      task = Enum.at(tasks, index_of_name(tasks, "Remove the renewal configuration"))

      assert task["file"]["path"] === "/etc/letsencrypt/renewal/{{ shared_certificate_host }}.conf"
      assert task["file"]["state"] === "absent"
    end

    test "disables the boot service, the renewal timer and the packaged timers where they exist", %{tasks: tasks} do
      probe = Enum.at(tasks, index_of_name(tasks, "Check which per-node certbot renewal units exist"))

      assert probe["loop"] === ~w(cert-initial.service cert-renewal.timer snap.certbot.renew.timer certbot.timer)
      assert probe["failed_when"] === false
    end

    test "the first fetch counts as a change only when it installed something", %{tasks: tasks} do
      task = Enum.at(tasks, index_of_name(tasks, "Fetch the certificate once"))

      assert task["changed_when"] =~ "shared certificate installed"
      assert task["failed_when"] === false
    end

    test "the aws CLI check runs in a shell, where `command -v` exists", %{tasks: tasks} do
      task = Enum.at(tasks, index_of_name(tasks, "Require the aws CLI"))

      assert Map.has_key?(task, "shell")
      refute Map.has_key?(task, "command")
      assert task["shell"] =~ "command -v aws"
      assert task["shell"] =~ "the aws CLI is not installed"
    end

    test "restarts the app's own unit by default and is off for save_ami and the exporter" do
      defaults = read_role_yaml("shared_certificate/defaults/main.yml")

      assert defaults["shared_certificate_restart_units"] === ["{{ app_name }}"]
      assert defaults["shared_certificate_enabled"] === false
    end

    test "requires a host name" do
      assert read_role_yaml("shared_certificate/defaults/main.yml")["shared_certificate_host"] === ""
    end
  end

  describe "save_ami" do
    setup do
      block = Enum.find(read_role_yaml("save_ami/tasks/main.yaml"), &Map.has_key?(&1, "block"))
      %{block: block, tasks: block["block"]}
    end

    test "moves the keys away before create-image and back right after it", %{tasks: tasks} do
      strip = index_of_name(tasks, "Look for shared certificate files and move them out of the image")
      create = index_of_name(tasks, "Create AMI")
      restore = index_of_name(tasks, "Move the certificate files back right after")

      assert strip < create
      assert restore === create + 1
      assert Enum.at(tasks, strip)["include_tasks"] === "strip_certificates.yaml"
      assert Enum.at(tasks, restore)["include_tasks"] === "restore_certificates.yaml"
    end

    test "moves them back in always: too", %{block: block} do
      assert Enum.any?(block["always"], &(&1["include_tasks"] === "restore_certificates.yaml"))
    end

    test "no variable decides the strip and restore includes: the marker alone does", %{block: block, tasks: tasks} do
      includes = Enum.filter(tasks ++ block["always"], &Map.has_key?(&1, "include_tasks"))

      assert length(includes) === 3
      for task <- includes, do: refute(Map.has_key?(task, "when"))

      for file <- ~w(strip_certificates.yaml restore_certificates.yaml) do
        refute read_role_file("save_ami/tasks/#{file}") =~ "shared_certificate_enabled"
      end
    end

    test "the strip decides by the marker or a stored pointer version, not by the renewal file" do
      strip = read_role_file("save_ami/tasks/strip_certificates.yaml")

      assert strip =~ ~s|[ -e "$live_root/$1/.deploy_ex_shared_certificate" ] \|\| [ -e "$state_dir/$1.version" ]|
      refute strip =~ "renewal/"
      assert strip =~ ~s|"$archive_root/$name"/privkey*.pem|
      assert strip =~ "{{ save_ami_certificate_live_dir }}"
      assert strip =~ "{{ save_ami_certificate_state_dir }}"
    end

    test "the stash is on tmpfs, so it is not in the disk snapshot" do
      defaults = read_role_yaml("save_ami/defaults/main.yaml")

      assert String.starts_with?(defaults["save_ami_certificate_stash_dir"], "/run/")
      assert Map.take(defaults, ["app_name", "env"]) === %{"app_name" => "", "env" => ""}
    end

    test "stashes the stored pointer versions and shreds what it moves" do
      strip = read_role_file("save_ami/tasks/strip_certificates.yaml")

      assert strip =~ ~s|"$state_dir"/*.version|
      assert strip =~ "shred -u"
    end
  end

  describe "prometheus_exporter" do
    test "adds the textfile collector flag once, keeping existing flags" do
      tasks = read_role_yaml("prometheus_exporter/tasks/main.yaml") |> flatten_tasks()
      task = Enum.at(tasks, index_of_name(tasks, "Let the node exporter read textfile metrics"))

      assert task["lineinfile"]["backrefs"] === true
      assert task["lineinfile"]["regexp"] =~ "(?!.*collector\\.textfile\\.directory)"
      assert task["lineinfile"]["line"] =~ ~S|ARGS="\1 --collector.textfile.directory=|
    end

    test "every textfile task is gated on shared_certificate_enabled, so other projects are unchanged" do
      tasks = read_role_yaml("prometheus_exporter/tasks/main.yaml") |> flatten_tasks()
      [install, enable | textfile] = tasks

      assert install["name"] === "Install prometheus-node-exporter"
      assert enable["name"] === "Enable prom-node-exporter service"
      assert length(textfile) === 3
      for task <- textfile, do: assert(task["when"] =~ "shared_certificate_enabled | default(false) | bool")
    end

    test "the directory is the one the shared_certificate role writes to" do
      exporter = read_role_yaml("prometheus_exporter/defaults/main.yaml")
      certificate = read_role_yaml("shared_certificate/defaults/main.yml")

      assert exporter["prometheus_exporter_textfile_dir"] === certificate["shared_certificate_textfile_dir"]
    end
  end

  describe "cloud_init_data.yaml.tftpl" do
    # sha256 of the renders of the template as it was before fetch_shared_certificate
    # existed, with the variables below. Rendered with render_template/2, which
    # handles only ${var}, $${ and %{ if }...%{ endif }, all this template uses.
    @before_wait_true "028abba673c2e537250f651ab3c3879aadf48b1cdf8924a11577c7e4060dd946"
    @before_wait_false "38a882857332cc8c0e034a315eed7f63809427ad6363d7c37a4612c6fc76bfbd"

    test "with fetch_shared_certificate off the render is byte-identical to the render before it existed" do
      assert sha256(render_template(%{"wait_for_certificate" => true, "fetch_shared_certificate" => false})) ===
               @before_wait_true

      assert sha256(render_template(%{"wait_for_certificate" => false, "fetch_shared_certificate" => false})) ===
               @before_wait_false
    end

    test "with it on, the fetch runs before the certificate wait and before the swap" do
      render = render_template(%{"wait_for_certificate" => true, "fetch_shared_certificate" => true})

      fetch = position(render, "/usr/local/bin/fetch-shared-certificate.sh || true")
      swap = position(render, "mv /srv/unpack-directory /srv/${APP_NAME}")
      wait = position(render, "# Wait for a valid certificate")

      assert fetch < swap and fetch < wait
      assert render =~ "timeout 300 /usr/local/bin/fetch-shared-certificate.sh || true"
      assert render =~ "ERROR: shared certificate not fetched: /usr/local/bin/fetch-shared-certificate.sh is not installed"
    end

    test "the module defaults the option off and passes it to all three templates" do
      variables = File.read!(Path.join(@module_dir, "variables.tf"))
      main = File.read!(Path.join(@module_dir, "main.tf"))

      assert variables =~ ~r/variable "fetch_shared_certificate" \{[^}]*type\s+= bool\s+default\s+= false\s+nullable\s+= false/
      assert length(Regex.scan(~r/fetch_shared_certificate = var\.fetch_shared_certificate/, main)) === 3
    end

    @vars %{
      "app_name" => "my_app",
      "environment" => "test",
      "app_port" => "4000",
      "bucket_name" => "my-bucket",
      "volume_id" => "",
      "eip_allocation_id" => "",
      "github_token" => "",
      "github_repo" => ""
    }

    defp render_template(flags) do
      template = File.read!(Path.join(@module_dir, "cloud_init_data.yaml.tftpl"))

      template
      |> String.replace("$${", "\0")
      |> then(&Regex.replace(~r/%\{ if (\w+) \}(.*?)%\{ endif \}/s, &1, fn _match, name, body -> if(Map.fetch!(flags, name), do: body, else: "") end))
      |> then(&Regex.replace(~r/\$\{(\w+)\}/, &1, fn _match, name -> Map.fetch!(@vars, name) end))
      |> String.replace("\0", "${")
    end

    defp sha256(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

    defp position(content, fragment) do
      {index, _length} = :binary.match(content, fragment)
      index
    end
  end

  describe "open source rule" do
    @consumer_words ["ched" <> "dar", "c" <> "fx", "api" <> "_web", "i-" <> "0"]

    test "no new file names the consumer, its hosts or its accounts" do
      files =
        [
          Path.wildcard(Path.join(@roles_dir, "shared_certificate/**/*")),
          Path.wildcard(Path.join(@roles_dir, "save_ami/**/*")),
          Path.wildcard(Path.join(@roles_dir, "prometheus_exporter/**/*")),
          Path.wildcard(Path.expand("../../lib/deploy_ex/shared_certificate/*.ex", __DIR__)),
          Path.wildcard(Path.expand("../../lib/mix/tasks/deploy_ex.certificates.*.ex", __DIR__)),
          Path.wildcard(Path.expand("../support/shared_certificate/*", __DIR__)),
          Path.wildcard(Path.expand("./shared_certificate*", __DIR__)),
          Path.wildcard(Path.expand("./shared_certificate/*", __DIR__)),
          [Path.expand("./save_ami_certificates_test.exs", __DIR__)]
        ]
        |> List.flatten()
        |> Enum.filter(&File.regular?/1)
        |> Enum.reject(&(&1 === __ENV__.file))

      assert length(files) > 15

      for file <- files, word <- @consumer_words do
        refute file |> File.read!() |> String.downcase() |> String.contains?(word), "#{file} contains #{word}"
      end
    end
  end

  defp flatten_tasks(entries) do
    Enum.flat_map(entries, fn
      %{"block" => block} -> flatten_tasks(block)
      task -> [task]
    end)
  end
end
