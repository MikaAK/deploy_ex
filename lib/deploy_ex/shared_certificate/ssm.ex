defmodule DeployEx.SharedCertificate.Ssm do
  @moduledoc """
  The slice of AWS Systems Manager Parameter Store the shared certificate code
  needs. `get_parameter/2` and `get_parameters_by_path/2` read (with
  decryption); `put_parameter/3` is used only by the rollback task to move the
  `current` pointer.

  Every callback takes `opts` (at least `:region`) and returns `{:error, %ErrorMessage{}}`
  on failure. A parameter that does not exist is `code: :not_found`.
  """

  @type parameter :: %{name: String.t(), value: String.t(), version: pos_integer()}

  @callback get_parameter(name :: String.t(), opts :: keyword()) ::
              {:ok, %{value: String.t(), version: pos_integer()}} | {:error, ErrorMessage.t()}

  @callback get_parameters_by_path(path :: String.t(), opts :: keyword()) ::
              {:ok, [parameter()]} | {:error, ErrorMessage.t()}

  @callback put_parameter(name :: String.t(), value :: String.t(), opts :: keyword()) ::
              :ok | {:error, ErrorMessage.t()}
end
