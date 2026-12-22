defmodule DeployEx.SharedCertificateRoleRunTest do
  use ExUnit.Case, async: false

  alias DeployEx.Test.Container

  # Runs the REAL shared_certificate and prometheus_exporter roles end to end
  # (ansible-playbook on this machine, the community.docker connection into a
  # throwaway real-systemd container, no real inventory) against the stand-in
  # `aws` and a throwaway PKI built by script_driver.sh. The one stand-in module
  # is `apt` (the container has no network); everything else is the real module.
  # Excluded by default:
  #
  #     mix test test/deploy_ex/shared_certificate_role_run_test.exs --include real_systemd

  @moduletag :real_systemd
  @moduletag timeout: 180_000

  @driver Path.expand("../support/shared_certificate/script_driver.sh", __DIR__)
  @host "app.example.test"
  @live "/etc/letsencrypt/live/#{@host}"

  @apt_stub """
  from ansible.module_utils.basic import AnsibleModule

  AnsibleModule(
      argument_spec=dict(name=dict(type="raw"), state=dict(default="present"), update_cache=dict(type="bool", default=False)),
      supports_check_mode=True,
  ).exit_json(changed=False, msg="apt stub: the container is offline, the packages are already there")
  """

  @shared_playbook """
  - hosts: all
    gather_facts: false
    vars:
      app_name: app
      env: test
      shared_certificate_host: app.example.test
      shared_certificate_ssm_prefix: /example/certificates/test
      shared_certificate_region: eu-west-1
    roles:
      - shared_certificate
  """

  @exporter_playbook """
  - hosts: all
    gather_facts: false
    roles:
      - prometheus_exporter
  """

  @imds_proxy """
  import http.server

  class Handler(http.server.BaseHTTPRequestHandler):
      def do_GET(self):
          body = b"eu-west-1" if self.path.endswith("region") else b"i-test"
          self.send_response(200)
          self.send_header("Content-Length", str(len(body)))
          self.end_headers()
          self.wfile.write(body)

  http.server.HTTPServer(("127.0.0.1", 8169), Handler).serve_forever()
  """

  @save_ami_playbook """
  - hosts: all
    gather_facts: true
    environment:
      http_proxy: "http://127.0.0.1:8169"
    vars:
      app_name: app
      env: test
    roles:
      - save_ami
  """

  @certbot_units [
    {"cert-initial.service", "[Service]\nType=oneshot\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n"},
    {"cert-renewal.service", "[Service]\nType=oneshot\nExecStart=/bin/true\n"},
    {"cert-renewal.timer", "[Timer]\nOnCalendar=daily\n[Install]\nWantedBy=timers.target\n"},
    {"app.service", "[Service]\nExecStart=/bin/sleep infinity\n"},
    {"prometheus-node-exporter.service", "[Service]\nExecStart=/bin/sleep infinity\n"}
  ]

  setup do
    workdir = Path.join(System.tmp_dir!(), "deploy-ex-role-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}")
    File.mkdir_p!(Path.join(workdir, "library"))
    File.write!(Path.join([workdir, "library", "apt.py"]), @apt_stub)
    File.write!(Path.join(workdir, "shared.yml"), @shared_playbook)
    File.write!(Path.join(workdir, "exporter.yml"), @exporter_playbook)
    File.write!(Path.join(workdir, "save_ami.yml"), @save_ami_playbook)
    File.write!(Path.join(workdir, "imds.py"), @imds_proxy)
    File.write!(Path.join(workdir, "cloud-init"), "#!/bin/sh\nexit 0\n")

    container = Container.start!()

    on_exit(fn ->
      Container.stop(container)
      File.rm_rf(workdir)
    end)

    Container.exec(container, ["mkdir", "-p", "/opt/sc-test"])
    Container.copy_in!(container, @driver, "/opt/sc-test/script_driver.sh")
    Container.exec(container, ["chmod", "0755", "/opt/sc-test/script_driver.sh"])
    assert {_output, 0} = Container.exec(container, ["/opt/sc-test/script_driver.sh", "setup"])

    for {unit, content} <- @certbot_units do
      File.write!(Path.join(workdir, unit), content)
      Container.copy_in!(container, Path.join(workdir, unit), "/etc/systemd/system/#{unit}")
    end

    Container.copy_in!(container, Path.join(workdir, "imds.py"), "/opt/sc-test/imds.py")
    Container.copy_in!(container, Path.join(workdir, "cloud-init"), "/usr/local/bin/cloud-init")
    sh(container, "chmod 0755 /usr/local/bin/cloud-init")
    Container.docker!(["exec", "-d", container, "python3", "/opt/sc-test/imds.py"])

    sh(container, "systemctl daemon-reload && systemctl enable cert-initial.service cert-renewal.timer && systemctl start app.service")

    %{container: container, workdir: workdir}
  end

  defp sh(container, command), do: Container.exec(container, ["bash", "-c", command])

  defp driver(container, args), do: Container.exec(container, ["/opt/sc-test/script_driver.sh", "run" | args])

  defp publish_set!(container) do
    assert {_out, 0} = driver(container, ["issue", "ca1", "int1", "a", "0abc1", "-1 day", "+60 days"])
    assert {_out, 0} = driver(container, ["publish", "a"])
  end

  defp play(%{container: container, workdir: workdir}, playbook, extra_vars \\ []) do
    Container.play(container, workdir, Path.join(workdir, playbook), extra_vars, Path.join(workdir, "library"))
  end

  defp changed_count(output) do
    [_, changed] = Regex.run(~r/changed=(\d+)/, output)
    String.to_integer(changed)
  end

  defp out(container, command) do
    {output, _status} = sh(container, command)
    String.trim(output)
  end

  defp app_pid(container), do: out(container, "systemctl show app.service -p MainPID --value")

  test "first run installs, second run changes nothing, a store that is down keeps the files and fails loudly", %{container: container} = ctx do
    publish_set!(container)
    sh(container, "mkdir -p /etc/letsencrypt/renewal && touch /etc/letsencrypt/renewal/#{@host}.conf")
    pid_before = app_pid(container)

    # run 1
    assert {output, 0} = play(ctx, "shared.yml")
    assert output =~ "failed=0"
    assert changed_count(output) > 0

    assert out(container, "ls -A #{@live} | tr '\\n' ' '") === ".deploy_ex_shared_certificate cert.pem chain.pem fullchain.pem privkey.pem"
    assert out(container, "stat -c %a #{@live}/cert.pem #{@live}/chain.pem #{@live}/fullchain.pem #{@live}/privkey.pem | tr '\\n' ' '") === "644 644 644 600"
    assert out(container, "cat /var/lib/deploy_ex/shared-certificate/#{@host}.version") === "1"
    assert out(container, "stat -c %a /var/lib/deploy_ex/shared-certificate") === "700"
    assert out(container, "grep -c '^deploy_ex_certificate_not_after_seconds{host=\"#{@host}\"} [0-9]*$' /var/lib/prometheus/node-exporter/deploy_ex_certificate_#{@host}.prom") === "1"
    assert out(container, "systemctl is-enabled shared-certificate-fetch.timer shared-certificate-fetch.service | tr '\\n' ' '") === "enabled enabled"
    assert out(container, "systemctl is-active shared-certificate-fetch.timer") === "active"
    refute out(container, "test -e /etc/letsencrypt/renewal/#{@host}.conf && echo present") === "present"
    assert out(container, "systemctl is-enabled cert-initial.service cert-renewal.timer | tr '\\n' ' '") === "disabled disabled"
    refute app_pid(container) === pid_before, "the app is restarted after a new set"
    pid_after_first = app_pid(container)
    snapshot = out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem")

    # run 2
    assert {output, 0} = play(ctx, "shared.yml")
    assert output =~ "changed=0"
    assert output =~ "failed=0"
    assert app_pid(container) === pid_after_first, "no restart for the same set"

    # run 3: the store is down, certbot's conf and timer are back
    sh(container, "touch /tmp/flags/aws_down && touch /etc/letsencrypt/renewal/#{@host}.conf && systemctl enable --now cert-renewal.timer")

    assert {output, status} = play(ctx, "shared.yml")
    refute status === 0
    assert output =~ "ERROR: shared certificate not fetched:"
    assert output =~ "certbot renewal was left as it was"
    assert out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem") === snapshot
    assert out(container, "test -e /etc/letsencrypt/renewal/#{@host}.conf && echo present") === "present"
    assert out(container, "systemctl is-enabled cert-renewal.timer") === "enabled"
    assert app_pid(container) === pid_after_first
    assert out(container, "systemctl is-active app.service") === "active"
  end

  test "another host that certbot still renews keeps its renewal file and the certbot units", %{container: container} = ctx do
    publish_set!(container)
    sh(container, "mkdir -p /etc/letsencrypt/renewal && touch /etc/letsencrypt/renewal/#{@host}.conf /etc/letsencrypt/renewal/other.example.test.conf")

    assert {output, 0} = play(ctx, "shared.yml")
    assert output =~ "failed=0"

    refute out(container, "test -e /etc/letsencrypt/renewal/#{@host}.conf && echo present") === "present"
    assert out(container, "test -e /etc/letsencrypt/renewal/other.example.test.conf && echo present") === "present"
    assert out(container, "systemctl is-enabled cert-initial.service cert-renewal.timer | tr '\\n' ' '") === "enabled enabled"
  end

  test "a missing aws CLI fails the play at once with a clear message", %{container: container} = ctx do
    sh(container, "rm -f /usr/local/bin/aws")

    assert {output, status} = play(ctx, "shared.yml")
    refute status === 0
    assert output =~ "the aws CLI is not installed"
    refute out(container, "test -e /usr/local/bin/fetch-shared-certificate.sh && echo present") === "present"
  end

  describe "save_ami after the role, whatever the flag says" do
    for {label, extra_vars} <- [{"unset", []}, {"false", [{"shared_certificate_enabled", "false"}]}] do
      test "flag #{label}: the key is absent during create-image and back after", %{container: container} = ctx do
        extra_vars = unquote(extra_vars)
        publish_set!(container)
        assert {_output, 0} = play(ctx, "shared.yml", extra_vars)
        snapshot = out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem")
        sh(container, "rm -f /tmp/create-image.log")

        assert {output, 0} = play(ctx, "save_ami.yml", extra_vars)

        during = out(container, "cat /tmp/create-image.log")
        assert during =~ "#{@live}/.deploy_ex_shared_certificate", during
        for file <- ~w(cert.pem chain.pem fullchain.pem privkey.pem), do: refute(during =~ "#{@live}/#{file}", during)
        refute during =~ "#{@host}.version", during
        assert out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem") === snapshot, output
        assert out(container, "cat /var/lib/deploy_ex/shared-certificate/#{@host}.version") === "1"
        refute out(container, "test -e /run/save-ami-certificate-stash && echo present") === "present"
      end

      test "flag #{label}: the key is back after a failed create-image too", %{container: container} = ctx do
        extra_vars = unquote(extra_vars)
        publish_set!(container)
        assert {_output, 0} = play(ctx, "shared.yml", extra_vars)
        snapshot = out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem")
        sh(container, "rm -f /tmp/create-image.log; touch /tmp/create_image_fails")

        assert {_output, status} = play(ctx, "save_ami.yml", extra_vars)

        refute status === 0
        refute out(container, "cat /tmp/create-image.log") =~ "#{@live}/privkey.pem"
        assert out(container, "cd #{@live} && sha256sum cert.pem chain.pem fullchain.pem privkey.pem") === snapshot
        assert out(container, "cat /var/lib/deploy_ex/shared-certificate/#{@host}.version") === "1"
      end
    end
  end

  describe "prometheus_exporter" do
    test "without shared_certificate_enabled it changes nothing", %{container: container} = ctx do
      sh(container, ~s|printf 'ARGS=""\\n' > /etc/default/prometheus-node-exporter|)
      before = out(container, "sha256sum /etc/default/prometheus-node-exporter; systemctl show prometheus-node-exporter -p ActiveEnterTimestamp --value")

      assert {output, 0} = play(ctx, "exporter.yml")
      assert output =~ "changed=0"
      assert output =~ "skipping"
      assert out(container, "sha256sum /etc/default/prometheus-node-exporter; systemctl show prometheus-node-exporter -p ActiveEnterTimestamp --value") === before
      refute out(container, "test -e /var/lib/prometheus/node-exporter && echo present") === "present"
    end

    test "with it, the textfile flag is appended once and existing flags are kept", %{container: container} = ctx do
      sh(container, ~s|printf 'ARGS="--log.level=warn"\\n' > /etc/default/prometheus-node-exporter; systemctl start prometheus-node-exporter|)

      assert {_output, 0} = play(ctx, "exporter.yml", [{"shared_certificate_enabled", "true"}])

      assert out(container, "cat /etc/default/prometheus-node-exporter") ===
               ~s|ARGS="--log.level=warn --collector.textfile.directory=/var/lib/prometheus/node-exporter"|

      assert out(container, "test -d /var/lib/prometheus/node-exporter && echo present") === "present"

      assert {output, 0} = play(ctx, "exporter.yml", [{"shared_certificate_enabled", "true"}])
      assert output =~ "changed=0"
    end
  end
end
