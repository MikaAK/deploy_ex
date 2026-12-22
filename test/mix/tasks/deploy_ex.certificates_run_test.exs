defmodule Mix.Tasks.DeployEx.CertificatesRunTest do
  # run/1 of the three tasks, end to end through config :deploy_ex (see
  # config/config.exs, test env) to the in-memory stand-in for Parameter Store.
  # Not async: the stand-in store has one registered name and the trust store
  # is swapped for the test root.
  use ExUnit.Case, async: false

  alias DeployEx.Test.CertFactory
  alias DeployEx.Test.FakeSsm
  alias Mix.Tasks.DeployEx.Certificates.Fetch
  alias Mix.Tasks.DeployEx.Certificates.Rollback
  alias Mix.Tasks.DeployEx.Certificates.Status

  @host "app.example.test"
  @prefix "/example/certificates/test"

  setup do
    {:ok, _store} = FakeSsm.start_global_store()
    store = FakeSsm.global_store()

    dir = Path.join(System.tmp_dir!(), "deploy-ex-run-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}")
    File.mkdir_p!(dir)

    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      :public_key.cacerts_clear()
      File.rm_rf(dir)
    end)

    %{store: store, dir: dir}
  end

  defp publish(store, set, rollback \\ false) do
    base = "#{@prefix}/#{@host}"

    FakeSsm.put(store, "#{base}/sets/#{set.set_id}/cert", set.cert_pem)
    FakeSsm.put(store, "#{base}/sets/#{set.set_id}/chain", set.chain_pem)
    FakeSsm.put(store, "#{base}/sets/#{set.set_id}/privkey", set.privkey_pem)
    FakeSsm.put(store, "#{base}/sets/#{set.set_id}/not_after", DateTime.to_iso8601(set.not_after))
    FakeSsm.put(store, "#{base}/current", Jason.encode!(%{"set_id" => set.set_id, "rollback" => rollback}))
  end

  defp trust(dir, set) do
    path = Path.join(dir, "roots.pem")
    File.write!(path, :public_key.pem_encode([{:Certificate, set.root_der, :not_encrypted}]))
    :ok = :public_key.cacerts_load(String.to_charlist(path))
  end

  defp shell_lines do
    receive do
      {:mix_shell, :info, [line]} -> [line | shell_lines()]
    after
      0 -> []
    end
  end

  describe "Status.run/1" do
    test "prints the host's set id, notAfter and days left, and returns", %{store: store} do
      set = CertFactory.build(validity_days: {-1, 60})
      publish(store, set)

      Status.run([])

      assert [line] = shell_lines()
      assert line =~ "#{@host} set #{set.set_id} notAfter #{DateTime.to_iso8601(set.not_after)}"
      assert line =~ ~r/(59|60) days left$/
    end

    test "raises Mix.Error (exit 1) when a host is under the alert threshold", %{store: store} do
      publish(store, CertFactory.build(validity_days: {-1, 10}))

      assert_raise Mix.Error, ~r/shared certificate check failed/, fn -> Status.run([]) end
      assert [line] = shell_lines()
      assert line =~ "ALERT"
    end

    test "raises Mix.Error (exit 1) and says not set when the pointer is missing" do
      assert_raise Mix.Error, ~r/shared certificate check failed/, fn -> Status.run([]) end
      assert [line] = shell_lines()
      assert line =~ "not set"
      refute line =~ "0 days"
    end
  end

  describe "Fetch.run/1" do
    test "installs the set into --to and prints the set id", %{store: store, dir: dir} do
      set = CertFactory.build(validity_days: {-1, 60})
      publish(store, set)
      trust(dir, set)
      target = Path.join(dir, "live")

      Fetch.run(["--host", @host, "--to", target])

      assert File.read!(Path.join(target, "cert.pem")) === set.cert_pem
      assert File.read!(Path.join(target, "fullchain.pem")) === set.cert_pem <> set.chain_pem
      assert Bitwise.band(File.stat!(Path.join(target, "privkey.pem")).mode, 0o777) === 0o600
      assert [line] = shell_lines()
      assert line =~ "Installed set #{set.set_id}"
    end

    test "raises Mix.Error (exit 1) and leaves --to untouched on a failed check", %{store: store, dir: dir} do
      set = CertFactory.build(validity_days: {-40, -2})
      publish(store, set)
      trust(dir, set)
      target = Path.join(dir, "live")

      assert_raise Mix.Error, ~r/expired/, fn ->
        Fetch.run(["--host", @host, "--to", target])
      end

      refute File.exists?(Path.join(target, "cert.pem"))
    end
  end

  describe "Rollback.run/1" do
    setup %{store: store} do
      older = CertFactory.build(validity_days: {-30, 25})
      newer = CertFactory.build(validity_days: {-1, 60})
      publish(store, older)
      publish(store, newer)
      %{older: older, newer: newer}
    end

    test "moves current back, and a second run refuses without --force", %{store: store, older: older} do
      Rollback.run(["--host", @host])

      assert [line] = shell_lines()
      assert line =~ "back to #{older.set_id} (rollback)"
      assert {:ok, %{value: value}} = FakeSsm.get_parameter("#{@prefix}/#{@host}/current", store: store)
      assert Jason.decode!(value) === %{"set_id" => older.set_id, "rollback" => true}

      assert_raise Mix.Error, ~r/second rollback/, fn -> Rollback.run(["--host", @host]) end
    end

    test "prints one line per ignored incomplete set, ids and part names only", %{store: store, older: older} do
      incomplete = CertFactory.build(validity_days: {-10, 40})
      FakeSsm.put(store, "#{@prefix}/#{@host}/sets/#{incomplete.set_id}/cert", incomplete.cert_pem)
      FakeSsm.put(store, "#{@prefix}/#{@host}/sets/#{incomplete.set_id}/not_after", "SECRETMARKER9f3a")

      Rollback.run(["--host", @host])

      assert [ignored_line, moved_line] = shell_lines()
      assert ignored_line === "#{@host}: ignored incomplete set #{incomplete.set_id} (missing: chain, privkey)"
      refute ignored_line =~ "SECRETMARKER9f3a"
      assert moved_line =~ "back to #{older.set_id} (rollback)"
    end

    test "--force allows the second run", %{newer: newer} do
      Rollback.run(["--host", @host])
      shell_lines()

      Rollback.run(["--host", @host, "--force"])

      assert [line] = shell_lines()
      assert line =~ "back to #{newer.set_id} (rollback)"
    end
  end
end
