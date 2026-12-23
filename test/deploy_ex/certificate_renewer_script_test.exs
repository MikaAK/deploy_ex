defmodule DeployEx.CertificateRenewerScriptTest do
  use ExUnit.Case, async: false

  alias DeployEx.Test.Container
  alias DeployEx.Test.FakeSsm
  alias Mix.Tasks.DeployEx.Certificates.Rollback

  # Runs priv/certificates/renew-certificates-to-ssm.sh inside one throwaway
  # container (see DeployEx.Test.Container) with a stand-in `aws` (a Parameter
  # Store in a directory) and a stand-in `certbot` (files made with openssl).
  # Nothing reaches AWS or an ACME server. The node script of this library,
  # rendered from its template, reads the same directory. Excluded by default:
  #
  #     mix test test/deploy_ex/certificate_renewer_script_test.exs --include real_systemd
  #
  # The cases themselves live in test/support/shared_certificate/renewer_driver.sh.

  @moduletag :real_systemd
  @moduletag timeout: 300_000

  @role_dir Path.expand("../../priv/ansible/roles/shared_certificate", __DIR__)
  @renewer Path.expand("../../priv/certificates/renew-certificates-to-ssm.sh", __DIR__)
  @driver Path.expand("../support/shared_certificate/renewer_driver.sh", __DIR__)

  @vars %{
    "shared_certificate_host" => "app.example.test",
    "shared_certificate_ssm_prefix" => "/example/certificates/test",
    "shared_certificate_region" => "eu-west-1",
    "shared_certificate_live_dir" => "/etc/letsencrypt/live",
    "shared_certificate_state_dir" => "/var/lib/deploy_ex/shared-certificate",
    "shared_certificate_textfile_dir" => "/var/lib/prometheus/node-exporter",
    "shared_certificate_restart_units" => []
  }

  @cases ~w(
    a_no_pointer_set_first_pointer_last
    a2_certbot_arguments
    a3_staging_is_the_default
    a4_preferred_chain_and_key_type_only_when_set
    b_enough_days_left_no_certbot
    c_oversized_part_nothing_written_next_host_goes_on
    c2_limit_is_4096_bytes_inclusive
    c3_cert_and_key_sizes_are_guarded_too
    d_certbot_fails_nothing_written_and_temp_removed
    e_retention_keeps_current_and_previous
    e2_retention_never_deletes_the_set_current_names_after_a_rollback
    f_no_secret_in_output_or_arguments
    f2_no_trace_of_commands
    g_staging_and_production_prefixes_are_separate
    h_account_is_stored_once_and_restored
    h2_a_failing_account_write_stops_before_a_certificate_is_issued
    j_extra_block_in_chain_refused
    j2_other_block_type_in_chain_refused
    j3_text_outside_blocks_refused
    j4_block_that_is_not_a_certificate_refused
    j5_second_block_in_cert_refused
    j6_key_of_another_set_refused
    j7_chain_of_another_ca_refused
    j8_expired_certificate_refused
    j9_chain_without_any_block_refused
    k_set_id_and_not_after_formats
    l_ssm_unreachable_is_a_failure_not_a_first_run
    l2_pointer_naming_a_missing_set_renews
    m_kill_between_every_two_writes_before_the_pointer
    m2_kill_after_the_pointer_before_retention
    m3_a_failing_write_never_moves_the_pointer
    m4_kill_between_the_deletes_of_retention
    n_every_external_call_is_bounded
    p_required_inputs
    q_status_pass_alerts
    r_signal_runs_the_trap_and_spaces_in_tmpdir
    s_term_to_the_script_alone_ends_it_promptly
    t_certbot_never_sees_aws_credentials_or_the_token
    u_oversized_account_is_found_before_a_certificate_is_issued
    v_modes_come_from_the_umask
    y_retention_keeps_a_set_with_an_unreadable_not_after
  )

  @host "app.example.test"
  @prefix "/example/certificates/test"

  setup_all do
    workdir = Path.join(System.tmp_dir!(), "deploy-ex-renewer-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}")
    File.mkdir_p!(workdir)
    File.write!(Path.join(workdir, "fetch-shared-certificate.sh"), render_node_script())

    container = Container.start!()

    on_exit(fn ->
      Container.stop(container)
      File.rm_rf(workdir)
    end)

    Container.copy_in!(container, Path.join(workdir, "fetch-shared-certificate.sh"), "/usr/local/bin/fetch-shared-certificate.sh")
    Container.copy_in!(container, @renewer, "/usr/local/bin/renew-certificates-to-ssm.sh")
    Container.copy_in!(container, @driver, "/opt/renewer_driver.sh")

    Container.exec(container, [
      "chmod", "0755", "/usr/local/bin/fetch-shared-certificate.sh", "/usr/local/bin/renew-certificates-to-ssm.sh", "/opt/renewer_driver.sh"
    ])

    assert {_output, 0} = Container.exec(container, ["/opt/renewer_driver.sh", "setup"])

    %{container: container, workdir: workdir}
  end

  for case_name <- @cases do
    test "case #{case_name}", %{container: container} do
      {output, status} = Container.exec(container, ["/opt/renewer_driver.sh", unquote(case_name)])

      refute output =~ "NOT OK", output
      assert status === 0, output
      assert output =~ "ok: ", "the case ran no assertion: #{output}"
    end
  end

  describe "end to end with the node script and the real rollback task" do
    setup do
      {:ok, _store} = FakeSsm.start_global_store()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      :ok
    end

    test "renew, install, renew, install, roll back, install the previous set, renew, retain", %{container: container, workdir: workdir} do
      assert {output, 0} = Container.exec(container, ["/opt/renewer_driver.sh", "i_part1_renew_twice_and_install"])
      refute output =~ "NOT OK", output

      dump = Path.join(workdir, "dump")
      File.rm_rf!(dump)
      File.mkdir_p!(dump)
      Container.docker!(["cp", "#{container}:/opt/store", dump])
      load_store(Path.join(dump, "store"))

      assert :ok = Rollback.run(["--host", @host])
      assert_received {:mix_shell, :info, [line]}
      assert line =~ "current moved from beef2 back to abc1 (rollback)"

      {pointer, _version} = Agent.get(FakeSsm.global_store(), & &1.params["#{@prefix}/#{@host}/current"])
      pointer_file = Path.join(workdir, "rollback_pointer")
      File.write!(pointer_file, pointer)
      Container.copy_in!(container, pointer_file, "/opt/rollback_pointer")

      assert {output, 0} = Container.exec(container, ["/opt/renewer_driver.sh", "i_part2_after_rollback_install_previous_then_renew"])
      refute output =~ "NOT OK", output
    end
  end

  defp load_store(root) do
    for path <- Path.wildcard(Path.join(root, "**/*")),
        File.regular?(path),
        not String.ends_with?(path, [".version", ".type"]) do
      FakeSsm.put(FakeSsm.global_store(), "/" <> Path.relative_to(path, root), File.read!(path))
    end
  end

  defp render_node_script do
    @role_dir
    |> Path.join("templates/fetch-shared-certificate.sh.j2")
    |> File.read!()
    |> render_variables(@vars)
  end

  # Plain `{{ name }}` and `{{ name | join(' ') }}` only: the script uses nothing else.
  defp render_variables(content, vars) do
    pattern = ~r/\{\{ (\w+)(?: \| join\('(.*?)'\))? \}\}/

    Regex.replace(pattern, content, fn match ->
      [_whole, name | separator] = Regex.run(pattern, match)
      value = Map.fetch!(vars, name)

      if separator === [], do: value, else: Enum.join(value, hd(separator))
    end)
  end
end
