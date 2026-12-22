defmodule DeployEx.SharedCertificateTest do
  use ExUnit.Case, async: true

  alias DeployEx.SharedCertificate
  alias DeployEx.Test.CertFactory
  alias DeployEx.Test.FakeSsm

  @host "app.example.test"
  @prefix "/example/certificates/test"

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "deploy-ex-sc-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    {:ok, store} = FakeSsm.start_store()
    base = CertFactory.build()

    opts = [
      client: FakeSsm,
      client_opts: [store: store, region: "eu-west-1"],
      prefix: @prefix,
      trusted_cacerts: [base.root_der],
      now: DateTime.utc_now(),
      alert_days: 21
    ]

    %{store: store, opts: opts, dir: Path.join(tmp_dir, "live"), base: base}
  end

  defp set_path(set_id, part), do: "#{@prefix}/#{@host}/sets/#{set_id}/#{part}"
  defp pointer_path, do: "#{@prefix}/#{@host}/current"

  defp put_set(store, set, overrides \\ %{}) do
    parts =
      Map.merge(
        %{
          "cert" => set.cert_pem,
          "chain" => set.chain_pem,
          "privkey" => set.privkey_pem,
          "not_after" => DateTime.to_iso8601(set.not_after)
        },
        overrides
      )

    for {part, value} <- parts, value !== :missing do
      FakeSsm.put(store, set_path(set.set_id, part), value)
    end
  end

  defp put_pointer(store, set_id, rollback \\ false) do
    FakeSsm.put(store, pointer_path(), Jason.encode!(%{"set_id" => set_id, "rollback" => rollback}))
  end

  defp publish(store, set, rollback \\ false) do
    put_set(store, set)
    put_pointer(store, set.set_id, rollback)
  end

  defp installed_snapshot(dir) do
    Map.new(~w(cert.pem chain.pem fullchain.pem privkey.pem), &{&1, File.read!(Path.join(dir, &1))})
  end

  defp install_old(dir, store, opts, set) do
    publish(store, set)
    assert {:ok, _} = SharedCertificate.fetch(@host, dir, opts)
    installed_snapshot(dir)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  describe "status/2" do
    test "reports the set id, notAfter and whole days left", %{store: store, opts: opts, base: base} do
      publish(store, base)

      assert {:ok, status} = SharedCertificate.status(@host, opts)
      assert status.host === @host
      assert status.set_id === base.set_id
      assert status.not_after === base.not_after
      assert status.days_left === DateTime.diff(base.not_after, opts[:now], :day)
    end

    test "a missing pointer is an error, never zero days", %{opts: opts} do
      assert {:error, %ErrorMessage{code: :not_found}} = SharedCertificate.status(@host, opts)
    end

    test "a stored not_after with a trailing newline or spaces still parses", %{store: store, opts: opts, base: base} do
      iso = DateTime.to_iso8601(base.not_after)

      for stored <- [iso <> "\n", "  " <> iso <> " \n"] do
        put_set(store, base, %{"not_after" => stored})
        put_pointer(store, base.set_id)

        assert {:ok, status} = SharedCertificate.status(@host, opts)
        assert status.not_after === base.not_after
      end
    end

    test "a not_after that cannot be read is reported as unreadable, naming the set and never the value", %{store: store, opts: opts, base: base} do
      put_set(store, base, %{"not_after" => "SECRETMARKER9f3a"})
      put_pointer(store, base.set_id)

      assert {:error, %ErrorMessage{details: %{check: :unreadable_not_after, set_id: set_id}} = error} =
               SharedCertificate.status(@host, opts)

      assert set_id === base.set_id
      refute inspect(error) =~ "SECRETMARKER9f3a"
    end

    test "a missing not_after part is an error, never zero days", %{store: store, opts: opts, base: base} do
      put_set(store, base, %{"not_after" => :missing})
      put_pointer(store, base.set_id)

      assert {:error, %ErrorMessage{code: :not_found}} = SharedCertificate.status(@host, opts)
    end

    test "reads the pointer first, then only that set's not_after", %{store: store, opts: opts, base: base} do
      publish(store, base)
      {:ok, _} = SharedCertificate.status(@host, opts)

      assert FakeSsm.calls(store) === [
               {:get_parameter, pointer_path()},
               {:get_parameter, set_path(base.set_id, "not_after")}
             ]
    end
  end

  describe "errors never carry a parameter value" do
    test "a pointer that is not the expected JSON", %{store: store, opts: opts, dir: dir} do
      FakeSsm.put(store, pointer_path(), "SECRETMARKER9f3a")

      assert {:error, error} = SharedCertificate.fetch(@host, dir, opts)
      refute inspect(error) =~ "SECRETMARKER9f3a"
      assert error.details.name === pointer_path()
    end

    test "a not_after that is not a date", %{store: store, opts: opts, base: base} do
      put_set(store, base, %{"not_after" => "SECRETMARKER9f3a"})
      put_pointer(store, base.set_id)

      assert {:error, error} = SharedCertificate.status(@host, opts)
      refute inspect(error) =~ "SECRETMARKER9f3a"
      assert error.details.name === set_path(base.set_id, "not_after")
    end
  end

  describe "fetch/3 installs a verified set" do
    test "writes the four files with their modes, fullchain = cert + chain", %{store: store, opts: opts, dir: dir, base: base} do
      publish(store, base)

      assert {:ok, %{set_id: set_id}} = SharedCertificate.fetch(@host, dir, opts)
      assert set_id === base.set_id

      assert File.read!(Path.join(dir, "cert.pem")) === base.cert_pem
      assert File.read!(Path.join(dir, "chain.pem")) === base.chain_pem
      assert File.read!(Path.join(dir, "fullchain.pem")) === base.cert_pem <> base.chain_pem
      assert File.read!(Path.join(dir, "privkey.pem")) === base.privkey_pem

      for file <- ~w(cert.pem chain.pem fullchain.pem), do: assert(mode(Path.join(dir, file)) === 0o644)
      assert mode(Path.join(dir, "privkey.pem")) === 0o600
    end

    test "leaves no temporary files behind", %{store: store, opts: opts, dir: dir, base: base} do
      publish(store, base)
      assert {:ok, _} = SharedCertificate.fetch(@host, dir, opts)

      assert dir |> File.ls!() |> Enum.sort() === ~w(cert.pem chain.pem fullchain.pem privkey.pem)
    end

    test "replaces files by rename, so every file is a new inode", %{store: store, opts: opts, dir: dir, base: base} do
      install_old(dir, store, opts, base)
      inodes = Map.new(~w(cert.pem chain.pem fullchain.pem privkey.pem), &{&1, File.stat!(Path.join(dir, &1)).inode})

      newer = CertFactory.build(validity_days: {-1, 60})
      publish(store, newer)
      opts = Keyword.update!(opts, :trusted_cacerts, &[newer.root_der | &1])
      assert {:ok, _} = SharedCertificate.fetch(@host, dir, opts)

      for {file, inode} <- inodes do
        refute File.stat!(Path.join(dir, file)).inode === inode
      end
    end

    test "renames the certificate files first and privkey.pem last, from a private staging directory", %{store: store, opts: opts, dir: dir, base: base} do
      publish(store, base)
      test_pid = self()

      rename_fn = fn from, to ->
        send(test_pid, {:rename, from, to, mode(Path.dirname(from)), mode(from)})
        File.rename(from, to)
      end

      assert {:ok, _} = SharedCertificate.fetch(@host, dir, [rename_fn: rename_fn] ++ opts)

      renames = for _ <- 1..4, do: (receive do {:rename, from, to, dir_mode, file_mode} -> {from, to, dir_mode, file_mode} end)

      assert Enum.map(renames, fn {_from, to, _, _} -> Path.basename(to) end) ===
               ~w(cert.pem chain.pem fullchain.pem privkey.pem)

      for {from, to, dir_mode, _file_mode} <- renames do
        assert dir_mode === 0o700
        refute Path.dirname(from) === dir
        assert Path.dirname(to) === dir
      end

      assert {_from, _to, _dir_mode, 0o600} = List.last(renames)
    end

    test "removes a staging directory a dead install left, before staging again", %{store: store, opts: opts, dir: dir, base: base} do
      stale = Path.join(dir, ".stage-dead")
      File.mkdir_p!(stale)
      File.write!(Path.join(stale, "privkey.pem"), "left by a dead install")
      publish(store, base)

      assert {:ok, _} = SharedCertificate.fetch(@host, dir, opts)

      refute File.exists?(stale)
      assert dir |> File.ls!() |> Enum.sort() === ~w(cert.pem chain.pem fullchain.pem privkey.pem)
    end

    test "overwrites the key bytes of a dead staging directory before removing it", %{store: store, opts: opts, dir: dir, base: base} do
      outside = Path.join(Path.dirname(dir), "outside-#{System.unique_integer([:positive])}")
      stale = Path.join(dir, ".stage-dead")
      File.mkdir_p!(stale)
      File.write!(Path.join(stale, "privkey.pem"), "SECRETMARKER9f3a key bytes")
      :ok = File.ln(Path.join(stale, "privkey.pem"), outside)
      publish(store, base)

      assert {:ok, _} = SharedCertificate.fetch(@host, dir, opts)

      refute File.exists?(stale)
      assert File.read!(outside) === :binary.copy(<<0>>, byte_size("SECRETMARKER9f3a key bytes"))
      File.rm(outside)
    end

    test "reads the pointer before any part, and only that set's parts", %{store: store, opts: opts, dir: dir, base: base} do
      decoy = CertFactory.build()
      put_set(store, decoy)
      publish(store, base)

      assert {:ok, %{set_id: set_id}} = SharedCertificate.fetch(@host, dir, opts)
      assert set_id === base.set_id

      assert [{:get_parameter, pointer}, {:get_parameters_by_path, set_path}] = FakeSsm.calls(store)
      assert pointer === pointer_path()
      assert set_path === "#{@prefix}/#{@host}/sets/#{base.set_id}"
    end

    test "without a pointer no part is read and nothing is written", %{store: store, opts: opts, dir: dir, base: base} do
      put_set(store, base)

      assert {:error, %ErrorMessage{code: :not_found}} = SharedCertificate.fetch(@host, dir, opts)
      assert FakeSsm.calls(store) === [{:get_parameter, pointer_path()}]
      refute File.exists?(dir)
    end

    test "a pointer that is not the expected JSON is refused", %{store: store, opts: opts, dir: dir} do
      FakeSsm.put(store, pointer_path(), "abc123")

      assert {:error, %ErrorMessage{message: message}} = SharedCertificate.fetch(@host, dir, opts)
      assert message =~ "pointer"
    end
  end

  describe "fetch/3 keeps the old files on every failed check" do
    setup %{store: store, opts: opts, dir: dir} do
      old = CertFactory.build(validity_days: {-1, 20})
      opts = Keyword.update!(opts, :trusted_cacerts, &[old.root_der | &1])
      %{old: old, opts: opts, snapshot: install_old(dir, store, opts, old)}
    end

    test "a key that does not match the certificate", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      new = CertFactory.build(validity_days: {-1, 60})
      other = CertFactory.build()
      put_set(store, new, %{"privkey" => other.privkey_pem})
      put_pointer(store, new.set_id)
      opts = Keyword.update!(opts, :trusted_cacerts, &[new.root_der | &1])

      assert {:error, %ErrorMessage{details: %{check: :key_mismatch}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    test "an expired certificate", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      expired = CertFactory.build(validity_days: {-40, -2})
      publish(store, expired)
      opts = Keyword.update!(opts, :trusted_cacerts, &[expired.root_der | &1])

      assert {:error, %ErrorMessage{details: %{check: :expired}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    test "a chain that does not validate the certificate", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      new = CertFactory.build(validity_days: {-1, 60})
      foreign = CertFactory.build()
      put_set(store, new, %{"chain" => foreign.chain_pem})
      put_pointer(store, new.set_id)
      opts = Keyword.update!(opts, :trusted_cacerts, &[new.root_der | &1])

      assert {:error, %ErrorMessage{details: %{check: :chain}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    test "a certificate that no trusted root issued", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      untrusted = CertFactory.build(validity_days: {-1, 60})
      publish(store, untrusted)

      assert {:error, %ErrorMessage{details: %{check: :chain}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    test "a certificate whose serial differs from the pointer's set id", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      new = CertFactory.build(validity_days: {-1, 60})
      other = CertFactory.build()
      put_set(store, new)
      put_set(store, %{new | set_id: other.set_id})
      put_pointer(store, other.set_id)
      opts = Keyword.update!(opts, :trusted_cacerts, &[new.root_der | &1])

      assert {:error, %ErrorMessage{details: %{check: :serial}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    test "a pointer to a set with a missing part", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      new = CertFactory.build(validity_days: {-1, 60})
      put_set(store, new, %{"chain" => :missing})
      put_pointer(store, new.set_id)

      assert {:error, %ErrorMessage{code: :not_found, message: message}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert message =~ "chain"
      assert installed_snapshot(dir) === snapshot
    end

    test "a valid set older than the installed one, without the rollback marker", ctx do
      %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
      older = CertFactory.build(validity_days: {-1, 10})
      publish(store, older)
      opts = Keyword.update!(opts, :trusted_cacerts, &[older.root_der | &1])

      assert {:error, %ErrorMessage{details: %{check: :older_than_installed}}} =
               SharedCertificate.fetch(@host, dir, opts)

      assert installed_snapshot(dir) === snapshot
    end

    for {label, part, kind} <- [
          {"a private key inside chain", "chain", :chain_with_key},
          {"a private key inside cert", "cert", :cert_with_key},
          {"text outside the blocks", "chain", :chain_with_text},
          {"another block type", "chain", :chain_with_crl},
          {"an empty chain", "chain", :empty_chain},
          {"two certificates in cert", "cert", :two_certs},
          {"a key body labelled CERTIFICATE in chain", "chain", :chain_with_mislabelled_key},
          {"a key body labelled CERTIFICATE in cert", "cert", :cert_mislabelled_key}
        ] do
      test "#{label} rejects the whole set before any file is written", ctx do
        %{store: store, opts: opts, dir: dir, snapshot: snapshot} = ctx
        new = CertFactory.build(validity_days: {-1, 60})
        put_set(store, new, %{unquote(part) => bad_part(unquote(kind), new)})
        put_pointer(store, new.set_id)
        opts = Keyword.update!(opts, :trusted_cacerts, &[new.root_der | &1])

        assert {:error, %ErrorMessage{details: %{check: :pem_format, part: unquote(part)}} = error} =
                 SharedCertificate.fetch(@host, dir, opts)

        refute inspect(error) =~ "PRIVATE KEY"
        refute inspect(error) =~ String.slice(new.privkey_pem, 40, 30)
        assert installed_snapshot(dir) === snapshot
        assert dir |> File.ls!() |> Enum.sort() === ~w(cert.pem chain.pem fullchain.pem privkey.pem)
      end
    end

    test "the same older set is installed when the pointer carries the rollback marker", ctx do
      %{store: store, opts: opts, dir: dir} = ctx
      older = CertFactory.build(validity_days: {-1, 10})
      publish(store, older, true)
      opts = Keyword.update!(opts, :trusted_cacerts, &[older.root_der | &1])

      assert {:ok, %{set_id: set_id}} = SharedCertificate.fetch(@host, dir, opts)
      assert set_id === older.set_id
      assert File.read!(Path.join(dir, "cert.pem")) === older.cert_pem
    end
  end

  defp bad_part(:chain_with_key, set), do: set.chain_pem <> set.privkey_pem
  defp bad_part(:cert_with_key, set), do: set.cert_pem <> set.privkey_pem
  defp bad_part(:chain_with_text, set), do: set.chain_pem <> "stray text\n"
  defp bad_part(:chain_with_crl, set), do: set.chain_pem <> "-----BEGIN X509 CRL-----\nQUJD\n-----END X509 CRL-----\n"
  defp bad_part(:empty_chain, _set), do: ""
  defp bad_part(:two_certs, set), do: set.cert_pem <> set.cert_pem
  defp bad_part(:chain_with_mislabelled_key, set), do: set.chain_pem <> mislabel(set.privkey_pem)
  defp bad_part(:cert_mislabelled_key, set), do: mislabel(set.privkey_pem)

  defp mislabel(key_pem), do: String.replace(key_pem, "EC PRIVATE KEY", "CERTIFICATE")

  describe "rollback/2" do
    setup %{store: store, base: base} do
      older = CertFactory.build(validity_days: {-30, 25})
      newer = CertFactory.build(validity_days: {-1, 60})
      put_set(store, older)
      put_set(store, newer)
      put_pointer(store, newer.set_id)
      %{older: older, newer: newer, base: base}
    end

    test "points current at the previous set with rollback true", %{store: store, opts: opts, older: older} do
      assert {:ok, %{set_id: set_id, previous_set_id: _}} = SharedCertificate.rollback(@host, opts)
      assert set_id === older.set_id

      assert {:ok, %{value: value}} = FakeSsm.get_parameter(pointer_path(), store: store)
      assert Jason.decode!(value) === %{"set_id" => older.set_id, "rollback" => true}
      assert FakeSsm.version(store, pointer_path()) === 2
    end

    test "refuses when there is no previous set, and writes nothing", %{store: store, opts: opts, older: older} do
      for part <- ~w(cert chain privkey not_after), do: FakeSsm.delete(store, set_path(older.set_id, part))

      assert {:error, %ErrorMessage{code: :not_found}} = SharedCertificate.rollback(@host, opts)
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "refuses a previous set with a missing part", %{store: store, opts: opts, older: older} do
      FakeSsm.delete(store, set_path(older.set_id, "privkey"))

      assert {:error, %ErrorMessage{code: :not_found}} = SharedCertificate.rollback(@host, opts)
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "refuses an expired previous set", %{store: store, opts: opts, older: older} do
      FakeSsm.put(store, set_path(older.set_id, "not_after"), "2020-01-01T13:00:00Z")

      assert {:error, %ErrorMessage{details: %{check: :expired}}} = SharedCertificate.rollback(@host, opts)
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "a second rollback refuses, because current already says rollback", %{store: store, opts: opts} do
      assert {:ok, _} = SharedCertificate.rollback(@host, opts)
      puts_before = Enum.count(FakeSsm.calls(store), &match?({:put_parameter, _}, &1))

      assert {:error, %ErrorMessage{details: %{check: :already_rolled_back}}} =
               SharedCertificate.rollback(@host, opts)

      assert Enum.count(FakeSsm.calls(store), &match?({:put_parameter, _}, &1)) === puts_before
    end

    test "picks the truly latest candidate although its not_after ends in a newline", %{store: store, opts: opts, older: older} do
      middle = CertFactory.build(validity_days: {-10, 40})
      put_set(store, middle, %{"not_after" => DateTime.to_iso8601(middle.not_after) <> "\n"})

      assert {:ok, %{set_id: set_id}} = SharedCertificate.rollback(@host, opts)
      assert set_id === middle.set_id
      assert set_id !== older.set_id
    end

    test "refuses over a candidate whose not_after cannot be read: names the set, never the value, writes nothing", %{store: store, opts: opts, older: older} do
      FakeSsm.put(store, set_path(older.set_id, "not_after"), "SECRETMARKER9f3a")

      assert {:error, %ErrorMessage{details: %{check: :unreadable_not_after, set_id: set_id}, message: message} = error} =
               SharedCertificate.rollback(@host, opts)

      assert set_id === older.set_id
      assert message =~ older.set_id
      assert message =~ "fix or delete it before a rollback"
      refute inspect(error) =~ "SECRETMARKER9f3a"
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "ignores incomplete sets (a killed renewer run), picks the complete older one, and writes only the pointer", %{store: store, opts: opts, older: older} do
      no_date = CertFactory.build(validity_days: {-10, 40})
      no_key = CertFactory.build(validity_days: {-5, 50})
      put_set(store, no_date, %{"not_after" => :missing})
      put_set(store, no_key, %{"privkey" => :missing})

      assert {:ok, %{set_id: set_id, ignored: ignored}} = SharedCertificate.rollback(@host, opts)

      assert set_id === older.set_id
      assert Enum.sort_by(ignored, & &1.set_id) === Enum.sort_by([
               %{set_id: no_date.set_id, missing: ["not_after"]},
               %{set_id: no_key.set_id, missing: ["privkey"]}
             ], & &1.set_id)

      assert Enum.filter(FakeSsm.calls(store), &match?({:put_parameter, _}, &1)) === [{:put_parameter, pointer_path()}]
    end

    test "with only incomplete candidates there is no previous set", %{store: store, opts: opts, older: older} do
      for part <- ~w(privkey), do: FakeSsm.delete(store, set_path(older.set_id, part))

      assert {:error, %ErrorMessage{code: :not_found, message: message}} = SharedCertificate.rollback(@host, opts)
      assert message =~ "no previous set"
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "a COMPLETE candidate with an unreadable not_after still refuses, even beside an ignorable incomplete set", %{store: store, opts: opts, older: older} do
      incomplete = CertFactory.build(validity_days: {-10, 40})
      put_set(store, incomplete, %{"not_after" => :missing})
      FakeSsm.put(store, set_path(older.set_id, "not_after"), "SECRETMARKER9f3a")

      assert {:error, %ErrorMessage{details: %{check: :unreadable_not_after, set_id: set_id}} = error} =
               SharedCertificate.rollback(@host, opts)

      assert set_id === older.set_id
      refute inspect(error) =~ "SECRETMARKER9f3a"
      refute {:put_parameter, pointer_path()} in FakeSsm.calls(store)
    end

    test "force: true allows a second rollback", %{store: store, opts: opts, newer: newer} do
      assert {:ok, _} = SharedCertificate.rollback(@host, opts)

      assert {:ok, %{set_id: set_id}} = SharedCertificate.rollback(@host, [force: true] ++ opts)
      assert set_id === newer.set_id
      assert {:ok, %{value: value}} = FakeSsm.get_parameter(pointer_path(), store: store)
      assert Jason.decode!(value)["rollback"] === true
    end
  end
end
