defmodule DeployEx.Test.Container do
  @moduledoc false
  # A throwaway container with real systemd as init, from the existing erlang
  # image only: no pull, no build, no volume, no network, removed on exit.

  @image "erlang:28.3.3"

  def start! do
    name = "deploy-ex-test-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

    docker!(["run", "-d", "--rm", "--privileged", "--network", "none", "--name", name, @image, "/sbin/init"])
    wait_for_systemd!(name)

    name
  end

  def stop(name), do: docker(["rm", "-f", name])

  def docker(args), do: System.cmd("docker", args, stderr_to_stdout: true)

  def docker!(args) do
    {output, 0} = docker(args)
    output
  end

  def exec(name, args), do: docker(["exec", name | args])

  # docker cp does not reach tmpfs mounts, so files go under /opt.
  def copy_in!(name, source, destination), do: docker!(["cp", source, "#{name}:#{destination}"])

  defp wait_for_systemd!(name, attempts \\ 60) do
    {state, _status} = exec(name, ["systemctl", "is-system-running"])

    cond do
      String.trim(state) in ["running", "degraded"] -> :ok
      attempts === 0 -> raise "systemd did not come up: #{state}"
      true -> Process.sleep(1000) && wait_for_systemd!(name, attempts - 1)
    end
  end
end
