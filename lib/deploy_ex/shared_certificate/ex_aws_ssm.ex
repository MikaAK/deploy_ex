defmodule DeployEx.SharedCertificate.ExAwsSsm do
  @moduledoc """
  `DeployEx.SharedCertificate.Ssm` over ExAws, built on `ExAws.Operation.JSON`
  with `service: :ssm` so no extra dependency is needed.

  Options: `:region` (required), `:request_fn`, a `(operation, opts)` seam
  that defaults to `ExAws.request/2`, and for `get_parameters_by_path/2`
  `recursive: true` to list every parameter below the path.
  """

  @behaviour DeployEx.SharedCertificate.Ssm

  @impl true
  def get_parameter(name, opts) do
    data = %{"Name" => name, "WithDecryption" => true}

    with {:ok, %{"Parameter" => parameter}} <- request("GetParameter", data, opts, name) do
      {:ok, %{value: parameter["Value"], version: parameter["Version"]}}
    end
  end

  @impl true
  def get_parameters_by_path(path, opts) do
    data = %{"Path" => path, "WithDecryption" => true, "Recursive" => opts[:recursive] === true}

    collect_pages(data, opts, path, [])
  end

  @impl true
  def put_parameter(name, value, opts) do
    data = %{"Name" => name, "Value" => value, "Type" => "String", "Overwrite" => true}

    with {:ok, _response} <- request("PutParameter", data, opts, name) do
      :ok
    end
  end

  defp collect_pages(data, opts, path, acc) do
    with {:ok, response} <- request("GetParametersByPath", data, opts, path) do
      acc = acc ++ Enum.map(response["Parameters"] || [], &build_parameter/1)

      case response["NextToken"] do
        nil -> {:ok, acc}
        token -> collect_pages(Map.put(data, "NextToken", token), opts, path, acc)
      end
    end
  end

  defp build_parameter(parameter) do
    %{name: parameter["Name"], value: parameter["Value"], version: parameter["Version"]}
  end

  defp request(action, data, opts, name) do
    request_fn = opts[:request_fn] || (&ExAws.request/2)

    action
    |> build_operation(data)
    |> request_fn.(region: Keyword.fetch!(opts, :region))
    |> handle_response(action, name)
  end

  defp build_operation(action, data) do
    ExAws.Operation.JSON.new(:ssm,
      data: data,
      headers: [
        {"x-amz-target", "AmazonSSM.#{action}"},
        {"content-type", "application/x-amz-json-1.1"}
      ]
    )
  end

  defp handle_response({:ok, _response} = ok, _action, _name), do: ok

  defp handle_response({:error, {"ParameterNotFound", _message}}, _action, name) do
    {:error, ErrorMessage.not_found("parameter #{name} not found", %{name: name})}
  end

  defp handle_response({:error, error}, action, name) do
    {:error,
     ErrorMessage.failed_dependency("ssm #{action} failed for #{name}", %{
       name: name,
       error: inspect(error)
     })}
  end
end
