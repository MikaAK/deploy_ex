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
    "shared_certificate_textfile_dir" => "/var/lib/prometheus/node-exporter",
    "shared_certificate_restart_units" => ["app"]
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
    q_private_key_in_chain
    q2_private_key_in_cert
    q3_text_outside_blocks
    q4_other_block_type
    r_restart_after_a_new_set
    r2_same_set_does_not_restart
    r3_stopped_unit_stays_stopped
    r4_empty_list_does_not_restart
    s_certificate_files_first_privkey_last
    t_aws_that_ignores_term_is_killed
    u_stale_work_directory_is_shredded_and_removed
    q5_key_labelled_certificate_appended
    q6_key_labelled_certificate_first
    q7_key_labelled_certificate_on_one_line
    w_marker_is_on_disk_before_any_key_file
    x_a_fetch_killed_before_the_renames_leaves_the_old_key_and_a_marker
    y_restart_happens_after_all_four_renames
    z_a_marker_that_cannot_be_written_stops_the_fetch_first
    v_up_to_date_verifies_the_installed_pair
    f_units
  )

  setup_all do
    workdir = Path.join(System.tmp_dir!(), "deploy-ex-sc-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}")
    File.mkdir_p!(Path.join(workdir, "units"))

    File.write!(Path.join(workdir, "fetch-shared-certificate.sh"), render("fetch-shared-certificate.sh.j2"))

    File.write!(
      Path.join(workdir, "fetch-shared-certificate-no-restart.sh"),
      render("fetch-shared-certificate.sh.j2", %{"shared_certificate_restart_units" => []})
    )

    for unit <- ~w(shared-certificate-fetch.service shared-certificate-fetch.timer) do
      File.write!(Path.join([workdir, "units", unit]), render("#{unit}.j2"))
    end

    container = Container.start!()
    on_exit(fn -> Container.stop(container) end)

    Container.copy_in!(container, Path.join(workdir, "fetch-shared-certificate.sh"), "/usr/local/bin/fetch-shared-certificate.sh")
    Container.copy_in!(container, Path.join(workdir, "fetch-shared-certificate-no-restart.sh"), "/usr/local/bin/fetch-shared-certificate-no-restart.sh")
    Container.exec(container, ["mkdir", "-p", "/opt/sc-test"])
    Container.copy_in!(container, Path.join(workdir, "units"), "/opt/sc-test/units")
    Container.copy_in!(container, @driver, "/opt/sc-test/script_driver.sh")
    Container.exec(container, ["chmod", "0755", "/usr/local/bin/fetch-shared-certificate.sh", "/usr/local/bin/fetch-shared-certificate-no-restart.sh", "/opt/sc-test/script_driver.sh"])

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

  defp render(template, overrides \\ %{}) do
    @role_dir
    |> Path.join("templates/#{template}")
    |> File.read!()
    |> render_variables(Map.merge(@vars, overrides))
  end

  # Plain `{{ name }}` and `{{ name | join(' ') }}` only: the script uses nothing else.
  defp render_variables(content, vars) do
    pattern = ~r/\{\{ (\w+)(?: \| join\('(.*?)'\))? \}\}/

    rendered =
      Regex.replace(pattern, content, fn match ->
        [_whole, name | separator] = Regex.run(pattern, match)
        value = Map.fetch!(vars, name)

        if separator === [], do: value, else: Enum.join(value, hd(separator))
      end)

    refute rendered =~ ~r/\{\{|\{%|\{#/, "the template uses Jinja beyond plain variables"

    rendered
  end
end
