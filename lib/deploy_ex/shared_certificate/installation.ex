defmodule DeployEx.SharedCertificate.Installation do
  @moduledoc """
  Writes a verified set into a directory, atomically per file.

  Every file is first written under a temporary name inside a private (0700)
  staging directory beside the target, so nothing is readable by others whatever
  the default file mode is; the private key is created exclusively and chmod-ed
  to 0600 before any byte is written. Only when all four are on disk are they
  moved into place with `File.rename/2`: `cert.pem` and `chain.pem` first, then
  `fullchain.pem`, then `privkey.pem` last. When anything fails before the
  renames, the target directory is untouched and the staging directory is
  removed.

  `rename_fn` (default `&File.rename/2`) is a seam for tests that record the
  order and the staging state.
  """

  @type set :: %{cert: String.t(), chain: String.t(), privkey: String.t()}

  @spec install(Path.t(), set(), keyword()) :: :ok | {:error, ErrorMessage.t()}
  def install(dir, set, opts \\ []) do
    rename_fn = opts[:rename_fn] || (&File.rename/2)

    with :ok <- make_directory(dir),
         :ok <- remove_dead_staging_directories(dir),
         {:ok, stage_dir} <- make_staging_directory(dir) do
      try do
        with {:ok, staged} <- stage_files(stage_dir, dir, build_files(set)) do
          move_into_place(staged, rename_fn)
        end
      after
        File.rm_rf(stage_dir)
      end
    end
  end

  defp build_files(set) do
    [
      {"cert.pem", set.cert, 0o644},
      {"chain.pem", set.chain, 0o644},
      {"fullchain.pem", set.cert <> set.chain, 0o644},
      {"privkey.pem", set.privkey, 0o600}
    ]
  end

  defp make_directory(dir) do
    with {:error, reason} <- File.mkdir_p(dir) do
      {:error, ErrorMessage.internal_server_error("could not create #{dir}", %{reason: reason})}
    end
  end

  # A staging directory is left behind when the VM dies mid-install; it can
  # hold a key, so its files are overwritten before the directory is removed.
  defp remove_dead_staging_directories(dir) do
    dir
    |> Path.join(".stage-*")
    |> Path.wildcard(match_dot: true)
    |> Enum.each(fn stage_dir ->
      overwrite_regular_files(stage_dir)
      File.rm_rf(stage_dir)
    end)
  end

  defp overwrite_regular_files(stage_dir) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(stage_dir),
         {:ok, names} <- File.ls(stage_dir) do
      Enum.each(names, &overwrite_entry(Path.join(stage_dir, &1)))
    end
  end

  defp overwrite_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> overwrite_regular_files(path)
      {:ok, %File.Stat{type: :regular, size: size}} -> overwrite_with_zeros(path, size)
      _ -> :ok
    end
  end

  defp overwrite_with_zeros(path, size) do
    with {:ok, file} <- File.open(path, [:read, :write, :binary]) do
      IO.binwrite(file, :binary.copy(<<0>>, size))
      File.close(file)
    end
  end

  defp make_staging_directory(dir) do
    stage_dir = Path.join(dir, ".stage-#{random_suffix()}")

    with :ok <- File.mkdir(stage_dir),
         :ok <- File.chmod(stage_dir, 0o700) do
      {:ok, stage_dir}
    else
      {:error, reason} ->
        {:error, ErrorMessage.internal_server_error("could not create #{stage_dir}", %{reason: reason})}
    end
  end

  defp stage_files(stage_dir, target_dir, files) do
    Enum.reduce_while(files, {:ok, []}, fn {name, content, mode}, {:ok, staged} ->
      temp_path = Path.join(stage_dir, name)

      case write_with_mode(temp_path, content, mode) do
        :ok -> {:cont, {:ok, staged ++ [{temp_path, Path.join(target_dir, name)}]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp write_with_mode(path, content, mode) do
    with {:ok, file} <- File.open(path, [:write, :exclusive, :binary]),
         :ok <- File.chmod(path, mode),
         :ok <- IO.binwrite(file, content),
         :ok <- File.close(file) do
      :ok
    else
      {:error, reason} ->
        {:error, ErrorMessage.internal_server_error("could not write #{path}", %{reason: reason})}
    end
  end

  defp move_into_place(staged, rename_fn) do
    Enum.reduce_while(staged, :ok, fn {temp_path, target_path}, :ok ->
      case rename_fn.(temp_path, target_path) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error,
            ErrorMessage.internal_server_error("could not replace #{target_path}", %{reason: reason})}}
      end
    end)
  end

  defp random_suffix, do: 6 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
