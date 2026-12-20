defmodule DeployEx.SharedCertificate.Installation do
  @moduledoc """
  Writes a verified set into a directory, atomically per file.

  Every file is first written beside its target under a temporary name (the
  private key is created with mode 0600 before any byte is written), and only
  when all four are on disk are they moved into place with `File.rename/2`:
  `cert.pem` and `chain.pem` first, then `fullchain.pem`, then `privkey.pem`.
  When anything fails before the renames, the directory is untouched and the
  temporary files are removed.
  """

  @type set :: %{cert: String.t(), chain: String.t(), privkey: String.t()}

  @spec install(Path.t(), set()) :: :ok | {:error, ErrorMessage.t()}
  def install(dir, set) do
    with :ok <- make_directory(dir),
         {:ok, staged} <- stage_files(dir, build_files(set)),
         :ok <- move_into_place(staged) do
      :ok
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

  defp stage_files(dir, files) do
    Enum.reduce_while(files, {:ok, []}, fn {name, content, mode}, {:ok, staged} ->
      temp_path = Path.join(dir, ".#{name}.tmp-#{random_suffix()}")

      case write_with_mode(temp_path, content, mode) do
        :ok -> {:cont, {:ok, staged ++ [{temp_path, Path.join(dir, name)}]}}
        {:error, error} -> {:halt, {:error, discard_temp_files([{temp_path, nil} | staged], error)}}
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

  defp move_into_place(staged) do
    Enum.reduce_while(staged, :ok, fn {temp_path, target_path}, :ok ->
      case File.rename(temp_path, target_path) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          error = ErrorMessage.internal_server_error("could not replace #{target_path}", %{reason: reason})

          {:halt, {:error, discard_temp_files(staged, error)}}
      end
    end)
  end

  defp discard_temp_files(staged, error) do
    Enum.each(staged, fn {temp_path, _target_path} -> File.rm(temp_path) end)

    error
  end

  defp random_suffix, do: 6 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
