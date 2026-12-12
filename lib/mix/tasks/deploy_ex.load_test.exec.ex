defmodule Mix.Tasks.DeployEx.LoadTest.Exec do
  use Mix.Task

  @terraform_default_path DeployEx.Config.terraform_folder_path()
  @prometheus_monitoring_tag {"MonitoringKey", "prometheus_db"}

  @shortdoc "Executes a k6 test on a runner"
  @moduledoc """
  Runs a k6 load test on a runner instance via SSH, streaming output back.

  Results are pushed to Prometheus via remote write for Grafana visualization.
  When no `--prometheus-url` is given, the running prometheus node's private IP
  is discovered by tag; if none is found, the test runs without metrics export.

  ## Example
  ```bash
  mix deploy_ex.load_test.exec my_app
  mix deploy_ex.load_test.exec my_app --target-url http://my-app:4000
  mix deploy_ex.load_test.exec my_app --script custom_test.js
  mix deploy_ex.load_test.exec my_app --prometheus-url http://10.0.101.171:9090
  mix deploy_ex.load_test.exec my_app --env-var API_KEY --env-var BASE_URL
  ```

  ## Options
  - `--script` - Script filename on runner (default: load_test.js)
  - `--target-url` - Application endpoint URL passed as TARGET_URL env var
  - `--prometheus-url` - Prometheus remote write base URL (default: discovered by tag)
  - `--instance-id, -i` - Specific runner instance ID
  - `--pem` - Path to PEM file
  - `--env-var` - Name of a local env var to pass to k6 (repeatable). Values travel in a
    0600 file, never on a command line, and are never printed
  - `--quiet, -q` - Suppress output messages
  """

  def run(args) do
    :ssh.start()
    Application.ensure_all_started(:hackney)
    Application.ensure_all_started(:telemetry)
    Application.ensure_all_started(:ex_aws)

    with :ok <- DeployExHelpers.check_valid_project() do
      {opts, extra_args} = parse_args(args)

      app_name = case extra_args do
        [name | _] -> name
        [] -> Mix.raise("App name is required: mix deploy_ex.load_test.exec <app_name>")
      end

      env_var_names = Keyword.get_values(opts, :env_var)

      with {:ok, env_pairs} <- resolve_env_vars(env_var_names),
           {:ok, runner} <- resolve_runner(opts),
           {:ok, pem_file} <- DeployEx.Terraform.find_pem_file(@terraform_default_path, opts[:pem]),
           {:ok, prometheus_url} <- resolve_prometheus_url(opts) do
        ip = runner.public_ip || runner.ipv6_address

        if is_nil(ip) do
          Mix.raise("Runner has no reachable IP address")
        end

        unless opts[:quiet] do
          if is_nil(prometheus_url) do
            Mix.shell().info([
              :yellow,
              "⚠ No prometheus node found and --prometheus-url not set — running without metrics export"
            ])
          end
        end

        script = opts[:script] || "load_test.js"
        target_url = opts[:target_url]

        unless opts[:quiet] do
          Mix.shell().info([
            :cyan, "\nRunning k6 load test", :reset, "\n",
            "  Runner:     ", :cyan, ip, :reset, "\n",
            "  App:        ", :cyan, app_name, :reset, "\n",
            "  Script:     ", :cyan, script, :reset, "\n",
            "  Prometheus: ", :cyan, prometheus_url || "(disabled)", :reset, "\n",
            "  Target URL: ", :cyan, target_url || "(from script)", :reset, "\n",
            env_vars_banner_line(env_pairs),
            "\n"
          ])
        end

        with :ok <- preflight_k6(ip, pem_file) do
          command = build_k6_command(script, prometheus_url, target_url)

          case run_k6_with_env_file(ip, pem_file, command, env_pairs) do
            :ok -> :ok
            {:error, %ErrorMessage{} = error} -> Mix.raise(ErrorMessage.to_string(error))
            {:error, reason} -> Mix.raise(reason)
          end
        else
          {:error, error} -> Mix.raise(ErrorMessage.to_string(error))
        end
      else
        {:error, error} -> Mix.raise(ErrorMessage.to_string(error))
      end
    end
  end

  @doc false
  def parse_args(args) do
    OptionParser.parse!(args,
      aliases: [i: :instance_id, q: :quiet],
      switches: [
        script: :string,
        target_url: :string,
        prometheus_url: :string,
        instance_id: :string,
        pem: :string,
        quiet: :boolean,
        env_var: :keep
      ]
    )
  end

  defdelegate resolve_runner(opts, k6_runner_impl \\ DeployEx.K6Runner), to: DeployEx.K6Runner

  def resolve_prometheus_url(opts, discover_fn \\ &discover_prometheus_ip/0) do
    case opts[:prometheus_url] do
      url when is_binary(url) -> {:ok, url}
      _ -> resolve_discovered_prometheus_url(discover_fn)
    end
  end

  defp resolve_discovered_prometheus_url(discover_fn) do
    case discover_fn.() do
      {:ok, ip} when is_binary(ip) -> {:ok, "http://#{ip}:9090"}
      {:ok, nil} -> {:ok, nil}

      # `not_found` today conflates "no prometheus configured for this fleet" with
      # "prometheus is configured but nothing is running" — both mean "no URL to hand
      # the load test" to every caller that exists right now. If anyone ever needs to
      # alarm on down-ness specifically, that distinction has to be pushed into the
      # provider and this clause split in two.
      {:error, %ErrorMessage{code: :not_found}} -> {:ok, nil}

      {:error, error} -> {:error, error}
    end
  end

  defp discover_prometheus_ip do
    case DeployEx.AwsMachine.find_instances_by_tags([@prometheus_monitoring_tag]) do
      {:ok, instances} -> find_running_prometheus_ip(instances)
      error -> error
    end
  end

  defp find_running_prometheus_ip(instances) do
    case Enum.find(instances, &running_instance?/1) do
      nil -> {:error, ErrorMessage.not_found("no running prometheus node found")}
      instance -> {:ok, instance["privateIpAddress"]}
    end
  end

  defp running_instance?(instance), do: get_in(instance, ["instanceState", "name"]) === "running"

  defp preflight_k6(ip, pem_file) do
    case run_ssh_command(ip, pem_file, "k6 version") do
      {:ok, _output} ->
        :ok

      {:error, reason} ->
        {:error, ErrorMessage.failed_dependency(
          "k6 is not available on the runner — verify setup completed via mix deploy_ex.load_test.create_instance",
          %{reason: reason}
        )}
    end
  end

  # SSH transport shell-out — dev-tooling exemption (spawns the ssh binary, no pure
  # logic to unit test; behavior is pinned by run_k6_via_ssh's Port-based sibling below).
  defp run_ssh_command(ip, pem_file, command) do
    abs_pem = Path.expand(pem_file)

    case System.cmd("ssh", [
      "-i", abs_pem,
      "-o", "StrictHostKeyChecking=no",
      "-o", "UserKnownHostsFile=/dev/null",
      "admin@#{ip}",
      command
    ], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _code} -> {:error, output}
    end
  end

  def build_k6_command(script, prometheus_url, target_url) do
    env_vars = []
    |> maybe_add_env_var("TARGET_URL", target_url)
    |> maybe_add_env_var("K6_PROMETHEUS_RW_SERVER_URL", prometheus_write_url(prometheus_url))

    "#{env_var_prefix(env_vars)}k6 run#{prometheus_flag(prometheus_url)} /srv/k6/scripts/#{script}"
  end

  defp maybe_add_env_var(env_vars, _name, nil), do: env_vars
  defp maybe_add_env_var(env_vars, name, value), do: env_vars ++ ["#{name}=#{value}"]

  defp prometheus_write_url(nil), do: nil
  defp prometheus_write_url(prometheus_url), do: "#{prometheus_url}/api/v1/write"

  defp prometheus_flag(nil), do: ""
  defp prometheus_flag(_prometheus_url), do: " -o experimental-prometheus-rw"

  defp env_var_prefix([]), do: ""
  defp env_var_prefix(env_vars), do: "#{Enum.join(env_vars, " ")} "

  @remote_env_path "/srv/k6/.k6-env"
  @env_var_name_regex ~r/^[A-Za-z_][A-Za-z0-9_]*\z/

  @doc false
  def resolve_env_vars(names, lookup_fn \\ &System.get_env/1) do
    names
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, pairs} ->
      case resolve_env_var(name, lookup_fn) do
        {:ok, pair} -> {:cont, {:ok, [pair | pairs]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      error -> error
    end)
  end

  defp resolve_env_var(name, lookup_fn) do
    if Regex.match?(@env_var_name_regex, name) do
      case lookup_fn.(name) do
        value when is_binary(value) and value !== "" -> {:ok, {name, value}}
        _ -> {:error, ErrorMessage.bad_request("env var is not set or empty: #{name}", %{name: name})}
      end
    else
      {:error, ErrorMessage.bad_request("invalid env var name: pass the NAME only, not NAME=value", %{})}
    end
  end

  @doc false
  def render_env_file(pairs) do
    Enum.map_join(pairs, fn {name, value} -> "#{name}=#{single_quote(value)}\n" end)
  end

  defp single_quote(value), do: "'" <> escape_single_quotes(value) <> "'"

  defp escape_single_quotes(value), do: String.replace(value, "'", "'\\''")

  # `exec env` because the command may start with VAR=value assignments, which
  # a bare `exec` would try to run as a program.
  @doc false
  def wrap_remote_command(command, []), do: "sudo " <> command

  def wrap_remote_command(command, [_ | _]) do
    inner =
      "set -a; . #{@remote_env_path}; set +a; rm -f #{@remote_env_path}; exec env #{command}"

    "sudo sh -c " <> single_quote(inner)
  end

  # Exclusive create, chmod 0600, then write: values never sit in a readable file.
  # The file is removed as soon as copy_fn returns, so a later Ctrl-C cannot leave it.
  @doc false
  def with_env_file(content, copy_fn) do
    path = Path.join(System.tmp_dir!(), "k6-env-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}")

    case File.open(path, [:write, :exclusive]) do
      {:ok, io} -> write_and_copy(io, path, content, copy_fn)
      {:error, reason} -> {:error, env_file_error(reason)}
    end
  end

  # Only reached once this call created the file, so the rm never hits someone else's.
  defp write_and_copy(io, path, content, copy_fn) do
    with :ok <- File.chmod(path, 0o600),
         :ok <- IO.binwrite(io, content),
         :ok <- File.close(io) do
      copy_fn.(path)
    else
      {:error, reason} -> {:error, env_file_error(reason)}
    end
  after
    File.rm(path)
  end

  defp env_file_error(reason), do: ErrorMessage.internal_server_error("could not write env file", %{reason: reason})

  defp env_vars_banner_line([]), do: []

  defp env_vars_banner_line(env_pairs) do
    names = Enum.map_join(env_pairs, ", ", fn {name, _value} -> name end)
    ["  Env vars:   ", :cyan, names, :reset, "\n"]
  end

  defp run_k6_with_env_file(ip, pem_file, command, []) do
    run_k6_via_ssh(ip, pem_file, wrap_remote_command(command, []))
  end

  defp run_k6_with_env_file(ip, pem_file, command, env_pairs) do
    names = Enum.map(env_pairs, fn {name, _value} -> name end)

    with :ok <- with_env_file(render_env_file(env_pairs), &scp_env_file(&1, ip, pem_file)) do
      run_k6_via_ssh(ip, pem_file, wrap_remote_command(command, names))
    end
  end

  # scp shell-out — same dev-tooling exemption as run_ssh_command. Output is dropped
  # from the error: it is not needed and must never risk echoing file content.
  defp scp_env_file(local_path, ip, pem_file) do
    abs_pem = Path.expand(pem_file)

    case System.cmd("scp", [
      "-i", abs_pem,
      "-o", "StrictHostKeyChecking=no",
      "-o", "UserKnownHostsFile=/dev/null",
      local_path,
      "admin@#{ip}:#{@remote_env_path}"
    ], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {_output, code} -> {:error, ErrorMessage.failed_dependency("scp of env file failed", %{exit_code: code})}
    end
  end

  defp run_k6_via_ssh(ip, pem_file, remote_command) do
    abs_pem = Path.expand(pem_file)

    port = Port.open({:spawn_executable, System.find_executable("ssh")}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: [
        "-i", abs_pem,
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "admin@#{ip}",
        remote_command
      ]
    ])

    stream_output(port)
  end

  @idle_timeout_ms :timer.minutes(5)

  defp stream_output(port) do
    receive do
      {^port, {:data, data}} ->
        IO.write(data)
        stream_output(port)

      {^port, {:exit_status, 0}} ->
        Mix.shell().info([:green, "\n✓ k6 test completed successfully"])
        :ok

      {^port, {:exit_status, code}} ->
        {:error, "k6 test exited with code #{code}"}
    after
      @idle_timeout_ms ->
        Port.close(port)
        {:error, "k6 test produced no output for 5 minutes — aborting"}
    end
  end
end
