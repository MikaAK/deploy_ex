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

  # Feeds the wrapped command (sudo stripped) the stdin line, like ssh would.
  defp run_wrapped(wrapped, dir, stdin_content) do
    "sudo " <> rest = wrapped
    stdin_file = Path.join(dir, "stdin")
    File.write!(stdin_file, stdin_content)

    System.cmd("sh", ["-c", "exec < \"$1\"; " <> rest, "sh", stdin_file],
      env: [{"PATH", dir <> ":" <> System.get_env("PATH")}]
    )
  end

  defp stub_k6_printing_everything(dir) do
    write_stub_k6(dir, """
    echo "RAN"
    echo "TU=$TARGET_URL"
    echo "PR=$K6_PROMETHEUS_RW_SERVER_URL"
    echo "NAME=$NAME"
    for arg in "$@"; do echo "ARG=$arg"; done
    """)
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

    test "names produce a wrapper without any value, plain or base64" do
      pairs = [{"NAME", @hostile_value}]
      wrapped = Exec.wrap_remote_command("k6 run /x.js", ["NAME"])
      assert wrapped =~ "sudo sh -c '"
      assert wrapped =~ "exec env k6 run /x.js"
      refute wrapped =~ @hostile_value
      refute wrapped =~ Base.encode64(Exec.render_env_file(pairs))
    end

    test "real sh: prefixes, quoted arg and hostile values arrive unchanged" do
      for value <- [@hostile_value, "café ✓ it's", "a&b;c $(x)"] do
        dir = scratch_dir()
        stub_k6_printing_everything(dir)
        command = "TARGET_URL=http://a:1 K6_PROMETHEUS_RW_SERVER_URL=http://p:2 k6 run '/a b.js'"
        line = Exec.encode_env_line([{"NAME", value}])

        {output, status} = command |> Exec.wrap_remote_command(["NAME"]) |> run_wrapped(dir, line)

        assert status === 0
        assert output =~ "TU=http://a:1\n"
        assert output =~ "PR=http://p:2\n"
        assert output =~ "NAME=#{value}\n"
        assert output =~ "ARG=/a b.js\n"
      end
    end

    test "real sh: build_k6_command with a spaced script path and & ; in the target URL" do
      dir = scratch_dir()
      stub_k6_printing_everything(dir)
      command = Exec.build_k6_command("my script.js", "http://10.0.0.1:9090", "http://a/?x=1&y=2;z")
      line = Exec.encode_env_line([{"NAME", "sekret-value"}])

      {output, status} = command |> Exec.wrap_remote_command(["NAME"]) |> run_wrapped(dir, line)

      assert status === 0
      assert output =~ "TU=http://a/?x=1&y=2;z\n"
      assert output =~ "PR=http://10.0.0.1:9090/api/v1/write\n"
      assert output =~ "ARG=/srv/k6/scripts/my script.js\n"
      assert output =~ "NAME=sekret-value\n"
    end

    test "real sh: secret is not printed when the target URL holds &" do
      dir = scratch_dir()
      write_stub_k6(dir, "echo \"TU=$TARGET_URL\"\n")
      command = Exec.build_k6_command("x.js", nil, "http://a/?x=1&y=2;z")
      line = Exec.encode_env_line([{"CFX_API_KEY", "sekret-value"}])

      {output, 0} = command |> Exec.wrap_remote_command(["CFX_API_KEY"]) |> run_wrapped(dir, line)

      assert output === "TU=http://a/?x=1&y=2;z\n"
      refute output =~ "sekret-value"
    end

    test "real sh: empty stdin and a non-base64 line exit non-zero without running k6" do
      for stdin <- ["", "!!!not base64!!!\n"] do
        dir = scratch_dir()
        stub_k6_printing_everything(dir)

        {output, status} = "k6 run /x.js" |> Exec.wrap_remote_command(["NAME"]) |> run_wrapped(dir, stdin)

        assert status !== 0
        refute output =~ "RAN"
      end
    end
  end

  describe "encode_env_line/1" do
    test "is one base64 line ending in a newline that decodes to the env file" do
      pairs = [{"A", "it's"}, {"B", "line\nbreak"}]
      line = Exec.encode_env_line(pairs)

      assert String.ends_with?(line, "\n")
      assert length(String.split(line, "\n", trim: true)) === 1
      assert line |> String.trim() |> Base.decode64!() === Exec.render_env_file(pairs)
    end
  end

  describe "stream_command/3" do
    test "the stdin line reaches the child and the exit code comes back" do
      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, "k6 test exited with code 4"} =
                   Exec.stream_command("sh", ["-c", "read -r line; echo got:$line; exit 4"], "hello\n")
        end)

      assert output =~ "got:hello"
    end

    test "returns :ok on exit 0" do
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Exec.stream_command("sh", ["-c", "read -r line; exit 0"], "x\n")
      end)
    end

    test "child that exits without reading gives an error, no crash, no secret" do
      ExUnit.CaptureIO.capture_io(fn ->
        assert {:error, message} = Exec.stream_command("sh", ["-c", "exit 3"], "sekret-line\n")
        refute inspect(message) =~ "sekret-line"
      end)
    end

    test "no stdin line runs the child as before" do
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Exec.stream_command("sh", ["-c", "exit 0"], nil)
      end)
    end
  end

  describe "build_k6_command/3 quoting" do
    test "safe values stay byte-identical" do
      assert Exec.build_k6_command("load_test.js", "http://10.0.101.171:9090", "http://app:4000") ===
               "TARGET_URL=http://app:4000 K6_PROMETHEUS_RW_SERVER_URL=http://10.0.101.171:9090/api/v1/write k6 run -o experimental-prometheus-rw /srv/k6/scripts/load_test.js"
    end

    test "unsafe values are single-quoted" do
      command = Exec.build_k6_command("a b.js", nil, "http://a/?x=1&y=2")
      assert command === "TARGET_URL='http://a/?x=1&y=2' k6 run '/srv/k6/scripts/a b.js'"
    end
  end

  describe "parse_args/1" do
    test "keeps --env-var repeated" do
      {opts, extra} = Exec.parse_args(["app", "--env-var", "A", "--env-var", "B"])
      assert Keyword.get_values(opts, :env_var) === ["A", "B"]
      assert extra === ["app"]
    end
  end
end
