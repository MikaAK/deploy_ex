defmodule DeployEx.Test.CertFactory do
  @moduledoc false
  # Builds throwaway certificate sets with :public_key at test time. Nothing is
  # read from disk and no private key is committed anywhere.

  @key {:namedCurve, :secp256r1}

  @doc """
  Returns a map with the PEM parts of one set (`cert_pem`, `chain_pem`,
  `privkey_pem`), the matching `root_der` to use as a trust anchor, and the
  `serial`/`set_id` of the leaf. `validity_days: {from, to}` sets the leaf's
  validity as day offsets from today; the certificate's notAfter is then
  `not_after/1`, which is always 13:00:00Z on that day.
  """
  def build(opts \\ []) do
    {from_days, to_days} = Keyword.get(opts, :validity_days, {-1, 30})
    today = Date.utc_today()

    validity =
      {date_tuple(Date.add(today, from_days)), date_tuple(Date.add(today, to_days))}

    %{server_config: config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: @key],
          intermediates: [[key: @key]],
          peer: [key: @key, validity: validity]
        },
        client_chain: %{root: [], peer: []}
      })

    {root_der, intermediate_ders} = split_cacerts(config[:cacerts])
    serial = serial_of(config[:cert])

    %{
      cert_der: config[:cert],
      cert_pem: pem(:Certificate, [config[:cert]]),
      chain_pem: pem(:Certificate, intermediate_ders),
      privkey_pem: private_key_pem(config[:key]),
      root_der: root_der,
      serial: serial,
      set_id: serial |> Integer.to_string(16) |> String.downcase(),
      not_after: DateTime.new!(Date.add(today, to_days), ~T[13:00:00], "Etc/UTC")
    }
  end

  defp date_tuple(date), do: {date.year, date.month, date.day}

  # server_config[:cacerts] also carries the client chain's root; the server's
  # root is the self-signed one that issued the intermediate.
  defp split_cacerts(cacerts) do
    {selfs, intermediates} = Enum.split_with(cacerts, &:public_key.pkix_is_self_signed/1)
    root = Enum.find(selfs, fn root -> Enum.any?(intermediates, &:public_key.pkix_is_issuer(&1, root)) end)

    {root, intermediates}
  end

  defp serial_of(der) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
    elem(tbs, 2)
  end

  defp private_key_pem({type, der}), do: pem(type, [der])

  defp pem(type, ders) do
    ders
    |> Enum.map(&{type, &1, :not_encrypted})
    |> :public_key.pem_encode()
  end
end
