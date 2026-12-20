defmodule DeployEx.SharedCertificateScriptTest do
  use ExUnit.Case, async: false

  alias DeployEx.Test.Container

  # Runs the rendered fetch script and its two units inside one throwaway
  # container with real systemd as init (see DeployEx.Test.Container), with a
  # stand-in `aws` that serves test parameters. Excluded by default:
  #
  #     mix test test/deploy_ex/shared_certificate_script_test.exs --include real_systemd
  #
  # The cases themselves live in test/support/shared_certificate/script_driver.sh.

  @moduletag :real_systemd
  @moduletag timeout: 120_000

  @role_dir Path.expand("../../priv/ansible/roles/shared_certificate", __DIR__)
  @driver Path.expand("../support/shared_certificate/script_driver.sh", __DIR__)

  @vars %{
    "shared_certificate_host" => "app.example.test",
    "shared_certificate_ssm_prefix" => "/example/certificates/test",
    "shared_certificate_region" => "eu-west-1",
    "shared_certificate_live_dir" => "/etc/letsencrypt/live",
    "shared_certificate_state_dir" => "/var/lib/deploy_ex/shared-certificate",
    "shared_certificate_textfile_dir" => "/var/lib/prometheus/node-exporter"
  }

  @cases ~w(
    a_fetch_ok
    b_ssm_unreachable
    c_key_mismatch
    d_expired
    d2_chain_does_not_validate
    d2_untrusted_root
    d3_serial_differs_from_set_id
    d4_older_than_installed
    d5_missing_part
    d6_different_intermediate
    e_hanging_installed_certificate
    e2_hanging_openssl
    g_rollback_marker
    i_replay_lower_version
    j_fresh_node_applies_current
    k_same_version_is_a_noop
    m_files_are_replaced_by_rename
    p_pointer_chooses_the_set
    f_units
  )

  setup_all do
    workdir = Path.join(System.tmp_dir!(), "deploy-ex-sc-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}")
    File.mkdir_p!(Path.join(workdir, "units"))

    File.write!(Path.join(workdir, "fetch-shared-certificate.sh"), render("fetch-shared-certificate.sh.j2"))

    for unit <- ~w(shared-certificate-fetch.service shared-certificate-fetch.timer) do
      File.write!(Path.join([workdir, "units", unit]), render("#{unit}.j2"))
    end

    container = Container.start!()
    on_exit(fn -> Container.stop(container) end)

    Container.copy_in!(container, Path.join(workdir, "fetch-shared-certificate.sh"), "/usr/local/bin/fetch-shared-certificate.sh")
    Container.exec(container, ["mkdir", "-p", "/opt/sc-test"])
    Container.copy_in!(container, Path.join(workdir, "units"), "/opt/sc-test/units")
    Container.copy_in!(container, @driver, "/opt/sc-test/script_driver.sh")
    Container.exec(container, ["chmod", "0755", "/usr/local/bin/fetch-shared-certificate.sh", "/opt/sc-test/script_driver.sh"])

    assert {_output, 0} = Container.exec(container, ["/opt/sc-test/script_driver.sh", "setup"])

    %{container: container}
  end

  for case_name <- @cases do
    test "case #{case_name}", %{container: container} do
      {output, status} = Container.exec(container, ["/opt/sc-test/script_driver.sh", unquote(case_name)])

      refute output =~ "NOT OK", output
      assert status === 0, output
      assert output =~ "ok: ", "the case ran no assertion: #{output}"
    end
  end

  defp render(template) do
    @role_dir
    |> Path.join("templates/#{template}")
    |> File.read!()
    |> render_variables()
  end

  defp render_variables(content) do
    rendered = Regex.replace(~r/\{\{ (\w+) \}\}/, content, fn _match, name -> Map.fetch!(@vars, name) end)

    refute rendered =~ ~r/\{\{|\{%|\{#/, "the template uses Jinja beyond plain variables"

    rendered
  end
end
