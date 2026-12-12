defmodule Mix.Tasks.DeployEx.LoadTest.ExecEnvVarTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.DeployEx.LoadTest.Exec

  @hostile_value "it's a $HOME & more"

  defp scratch_dir do
    dir = Path.join(System.tmp_dir!(), "k6_env_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp lookup(map), do: fn name -> Map.get(map, name) end

  defp write_stub_k6(dir, body) do
    path = Path.join(dir, "k6")
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp run_wrapped(wrapped, dir, env_path) do
    "sudo " <> rest = wrapped
    rest = String.replace(rest, "/srv/k6/.k6-env", env_path)
    System.cmd("sh", ["-c", rest], env: [{"PATH", dir <> ":" <> System.get_env("PATH")}])
  end

  describe "resolve_env_vars/2" do
    test "rejects invalid names" do
      for name <- ["1BAD", "A-B", "A B", ""] do
        assert {:error, %ErrorMessage{}} = Exec.resolve_env_vars([name], lookup(%{name => "x"}))
      end
    end

    test "rejects a name with a trailing newline" do
      assert {:error, %ErrorMessage{}} = Exec.resolve_env_vars(["FOO\n"], lookup(%{"FOO\n" => "x"}))
    end

    test "rejects a missing var, naming the NAME only" do
      assert {:error, %ErrorMessage{} = error} =
               Exec.resolve_env_vars(["MISSING_ONE"], lookup(%{}))

      assert ErrorMessage.to_string(error) =~ "MISSING_ONE"
    end

    test "rejects an empty value" do
      assert {:error, %ErrorMessage{}} =
               Exec.resolve_env_vars(["EMPTY"], lookup(%{"EMPTY" => ""}))
    end

    test "de-duplicates names" do
      assert {:ok, [{"A", "1"}]} = Exec.resolve_env_vars(["A", "A"], lookup(%{"A" => "1"}))
    end

    test "never echoes a KEY=value typo in message or details" do
      assert {:error, error} = Exec.resolve_env_vars(["CFX_API_KEY=sekret"], lookup(%{}))
      refute ErrorMessage.to_string(error) =~ "sekret"
      refute inspect(error) =~ "sekret"
    end

    test "never echoes the value in an error" do
      assert {:error, error} = Exec.resolve_env_vars(["A B"], lookup(%{"A B" => "sekret"}))
      refute inspect(error) =~ "sekret"
    end
  end

  describe "render_env_file/1" do
    test "single-quotes each value, one line per pair" do
      assert Exec.render_env_file([{"A", "1"}, {"B", "it's"}]) === "A='1'\nB='it'\\''s'\n"
    end

    test "hostile values stay literal when sourced by real sh" do
      file = Path.join(scratch_dir(), "env")
      File.write!(file, Exec.render_env_file([{"NAME", @hostile_value}]))

      assert {@hostile_value, 0} = System.cmd("sh", ["-c", ". #{file}; printf %s \"$NAME\""])
    end
  end

  describe "wrap_remote_command/2" do
    test "no names keeps today's command" do
      command = "TARGET_URL=http://a:1 k6 run /srv/k6/scripts/x.js"
      assert Exec.wrap_remote_command(command, []) === "sudo " <> command
    end

    test "names produce a wrapper without any value" do
      wrapped = Exec.wrap_remote_command("k6 run /x.js", ["NAME"])
      assert wrapped =~ "sudo sh -c '"
      assert wrapped =~ "exec env k6 run /x.js"
      refute wrapped =~ @hostile_value
    end

    test "real sh: prefixes, env-file values and a quoted arg reach k6; file removed" do
      dir = scratch_dir()
      env_path = Path.join(dir, "k6-env")
      File.write!(env_path, Exec.render_env_file([{"NAME", @hostile_value}]))

      write_stub_k6(dir, """
      echo "TU=$TARGET_URL"
      echo "PR=$K6_PROMETHEUS_RW_SERVER_URL"
      echo "NAME=$NAME"
      for arg in "$@"; do echo "ARG=$arg"; done
      """)

      command = "TARGET_URL=http://a:1 K6_PROMETHEUS_RW_SERVER_URL=http://p:2 k6 run '/a b.js'"
      {output, status} = command |> Exec.wrap_remote_command(["NAME"]) |> run_wrapped(dir, env_path)

      assert status === 0
      assert output =~ "TU=http://a:1\n"
      assert output =~ "PR=http://p:2\n"
      assert output =~ "NAME=#{@hostile_value}\n"
      assert output =~ "ARG=/a b.js\n"
      refute File.exists?(env_path)
    end

    test "real sh: command without env prefix" do
      dir = scratch_dir()
      env_path = Path.join(dir, "k6-env")
      File.write!(env_path, Exec.render_env_file([{"NAME", "v"}]))
      write_stub_k6(dir, "echo \"NAME=$NAME $*\"\n")

      assert {"NAME=v run /x.js\n", 0} =
               "k6 run /x.js" |> Exec.wrap_remote_command(["NAME"]) |> run_wrapped(dir, env_path)

      refute File.exists?(env_path)
    end
  end

  describe "parse_args/1" do
    test "keeps --env-var repeated" do
      {opts, extra} = Exec.parse_args(["app", "--env-var", "A", "--env-var", "B"])
      assert Keyword.get_values(opts, :env_var) === ["A", "B"]
      assert extra === ["app"]
    end
  end

  describe "with_env_file/2" do
    test "UTF-8 content arrives byte for byte" do
      for content <- ["café", "key✓"] do
        test_pid = self()

        assert :ok =
                 Exec.with_env_file(content, fn path ->
                   send(test_pid, {:bytes, File.read!(path)})
                   :ok
                 end)

        assert_received {:bytes, bytes}
        assert bytes === content
      end
    end

    test "each call uses a different, random-named path" do
      test_pid = self()
      copy_fn = fn path -> send(test_pid, {:path, path}) && :ok end

      assert :ok = Exec.with_env_file("x", copy_fn)
      assert :ok = Exec.with_env_file("x", copy_fn)

      assert_received {:path, first}
      assert_received {:path, second}
      assert first !== second
      refute Regex.match?(~r/k6-env-\d{1,6}\z/, first)
    end

    test "file exists with mode 0600 and content inside copy_fn" do
      test_pid = self()

      assert :ok =
               Exec.with_env_file("A='1'\n", fn path ->
                 send(test_pid, {:seen, path, File.read!(path), Bitwise.band(File.stat!(path).mode, 0o777)})
                 :ok
               end)

      assert_received {:seen, path, "A='1'\n", 0o600}
      refute File.exists?(path)
    end

    test "file is gone after an error return" do
      test_pid = self()

      assert {:error, :boom} =
               Exec.with_env_file("x", fn path ->
                 send(test_pid, {:path, path})
                 {:error, :boom}
               end)

      assert_received {:path, path}
      refute File.exists?(path)
    end

    test "file is gone when copy_fn raises" do
      test_pid = self()

      assert_raise RuntimeError, fn ->
        Exec.with_env_file("x", fn path ->
          send(test_pid, {:path, path})
          raise "boom"
        end)
      end

      assert_received {:path, path}
      refute File.exists?(path)
    end
  end
end
