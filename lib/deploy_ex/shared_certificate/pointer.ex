defmodule DeployEx.SharedCertificate.Pointer do
  @moduledoc """
  The `<prefix>/<host>/current` parameter: JSON naming the set a node must
  install, `{"set_id": "<serial in hex>", "rollback": false}`.

  The renewer always writes `rollback` false. Only the rollback task writes it
  true, and only then may a node install a certificate that ends earlier than
  the installed one.
  """

  @type t :: %{set_id: String.t(), rollback: boolean()}

  @spec encode(String.t(), boolean()) :: String.t()
  def encode(set_id, rollback), do: Jason.encode!(%{"set_id" => set_id, "rollback" => rollback})

  @spec decode(String.t(), String.t()) :: {:ok, t()} | {:error, ErrorMessage.t()}
  def decode(value, name) do
    with {:ok, %{"set_id" => set_id, "rollback" => rollback}} <- Jason.decode(value),
         true <- set_id?(set_id) and is_boolean(rollback) do
      {:ok, %{set_id: set_id, rollback: rollback}}
    else
      _ -> {:error, ErrorMessage.unprocessable_entity("invalid certificate pointer", %{name: name})}
    end
  end

  defp set_id?(set_id), do: is_binary(set_id) and set_id =~ ~r/\A[0-9a-f]+\z/
end
