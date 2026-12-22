defmodule DeployEx.SharedCertificate.Verification do
  @moduledoc """
  The checks a joined set must pass before anything on disk is replaced. They
  run in this order and the first failure is returned, naming the check in
  `details.check`:

    0. `:pem_format` - `cert` is exactly one certificate block and `chain` one or
       more, with nothing else in either part (never a key)
    1. `:serial` - the certificate's serial equals the pointer's `set_id`
    2. `:key_mismatch` - the private key belongs to the certificate
    3. `:expired` - notAfter is in the future
    4. `:older_than_installed` - notAfter is not earlier than the installed
       certificate's, unless the pointer carries the rollback marker
    5. `:chain` - the chain links the certificate to a trusted root

  Options: `:now` (a `DateTime`) and `:trusted_cacerts` (a list of DER
  certificates, default the system trust store).
  """

  require Record

  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :subject_public_key_info,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: "public_key/include/public_key.hrl")
  )

  @certificate_block ~r/-----BEGIN CERTIFICATE-----[A-Za-z0-9+\/=\s]*?-----END CERTIFICATE-----/

  @type set :: %{cert: String.t(), chain: String.t(), privkey: String.t()}

  @spec verify(set(), DeployEx.SharedCertificate.Pointer.t(), DateTime.t() | nil, keyword()) ::
          :ok | {:error, ErrorMessage.t()}
  def verify(set, pointer, installed_not_after, opts) do
    with :ok <- check_certificate_blocks_only(set.cert, "cert", 1, 1),
         :ok <- check_certificate_blocks_only(set.chain, "chain", 1, :infinity),
         {:ok, leaf_der} <- decode_single_certificate(set.cert),
         :ok <- check_serial(leaf_der, pointer.set_id),
         :ok <- check_key(leaf_der, set.privkey),
         :ok <- check_expiry(leaf_der, opts),
         :ok <- check_not_older(leaf_der, installed_not_after, pointer.rollback),
         do: check_chain(leaf_der, set.chain, opts)
  end

  @spec not_after(binary()) :: DateTime.t()
  def not_after(der) do
    {:Validity, _not_before, time} = der |> decode_tbs() |> tbs_certificate(:validity)

    parse_asn1_time(time)
  end

  @spec not_after_from_pem(String.t()) :: {:ok, DateTime.t()} | :error
  def not_after_from_pem(pem) do
    case decode_single_certificate(pem) do
      {:ok, der} -> {:ok, not_after(der)}
      {:error, _error} -> :error
    end
  rescue
    _ -> :error
  end

  # CHECKS

  # Nothing but certificate blocks and whitespace, each of which parses as a
  # certificate: a private key or any other block in a part that is written
  # 0644 must never get as far as a file.
  defp check_certificate_blocks_only(pem, part, min, max) do
    blocks = @certificate_block |> Regex.scan(pem) |> List.flatten()
    count = length(blocks)
    leftovers = Regex.split(@certificate_block, pem)

    if Enum.all?(leftovers, &(String.trim(&1) === "")) and count >= min and count <= max and
         Enum.all?(blocks, &parses_as_certificate?/1) do
      :ok
    else
      failure(:pem_format, "#{part} is not made of certificate blocks only", %{part: part})
    end
  end

  # A block labelled CERTIFICATE whose body is something else (a key's base64)
  # is not a certificate.
  defp parses_as_certificate?(block) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(block)
    {:OTPCertificate, _tbs, _algorithm, _signature} = :public_key.pkix_decode_cert(der, :otp)

    true
  rescue
    _ -> false
  end

  defp check_serial(leaf_der, set_id) do
    serial = leaf_der |> decode_tbs() |> tbs_certificate(:serialNumber)

    if serial === String.to_integer(set_id, 16) do
      :ok
    else
      failure(:serial, "certificate serial #{Integer.to_string(serial, 16)} is not set id #{set_id}")
    end
  end

  defp check_key(leaf_der, privkey_pem) do
    with {:ok, private_key} <- decode_private_key(privkey_pem),
         true <- public_key_of(private_key) === certificate_public_key(leaf_der) do
      :ok
    else
      _ -> failure(:key_mismatch, "private key does not match the certificate")
    end
  end

  defp check_expiry(leaf_der, opts) do
    if DateTime.compare(not_after(leaf_der), opts[:now]) === :gt do
      :ok
    else
      failure(:expired, "certificate expired at #{DateTime.to_iso8601(not_after(leaf_der))}")
    end
  end

  defp check_not_older(_leaf_der, nil, _rollback), do: :ok
  defp check_not_older(_leaf_der, _installed, true), do: :ok

  defp check_not_older(leaf_der, installed_not_after, false) do
    if DateTime.compare(not_after(leaf_der), installed_not_after) === :lt do
      failure(:older_than_installed, "set ends earlier than the installed certificate")
    else
      :ok
    end
  end

  defp check_chain(leaf_der, chain_pem, opts) do
    chain_ders = for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(chain_pem), do: der
    ordered = order_by_issuer(leaf_der, chain_ders, [leaf_der])

    case validate_path(ordered, trusted_cacerts(opts)) do
      :ok -> :ok
      {:error, reason} -> failure(:chain, "chain does not validate the certificate: #{inspect(reason)}")
    end
  end

  # CHAIN

  defp order_by_issuer(current, remaining, acc) do
    case Enum.find(remaining, &:public_key.pkix_is_issuer(current, &1)) do
      nil -> Enum.reverse(acc)
      issuer -> order_by_issuer(issuer, List.delete(remaining, issuer), [issuer | acc])
    end
  end

  defp validate_path(ordered, trusted) do
    ordered
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value({:error, :no_trusted_issuer}, &validate_from_anchor(&1, ordered, trusted))
  end

  defp validate_from_anchor({cert, index}, ordered, trusted) do
    case Enum.find(trusted, &(&1 === cert or :public_key.pkix_is_issuer(cert, &1))) do
      nil -> nil
      anchor -> validate_below_anchor(anchor, path_below(ordered, index, anchor === cert))
    end
  end

  defp path_below(ordered, index, anchor_is_member?) do
    last = if anchor_is_member?, do: index - 1, else: index

    ordered |> Enum.take(last + 1) |> Enum.reverse()
  end

  defp validate_below_anchor(_anchor, []), do: {:error, :leaf_is_trust_anchor}

  defp validate_below_anchor(anchor, path) do
    case :public_key.pkix_path_validation(anchor, path, []) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp trusted_cacerts(opts) do
    opts[:trusted_cacerts] || Enum.map(:public_key.cacerts_get(), &cacert_der/1)
  end

  defp cacert_der({:cert, der, _otp}), do: der
  defp cacert_der(der) when is_binary(der), do: der

  # DECODING

  defp decode_single_certificate(pem) do
    case :public_key.pem_decode(pem) do
      [{:Certificate, der, :not_encrypted}] -> {:ok, der}
      _ -> failure(:certificate_format, "cert is not exactly one PEM certificate")
    end
  end

  defp decode_private_key(pem) do
    case :public_key.pem_decode(pem) do
      [{_type, _der, :not_encrypted} = entry] -> {:ok, :public_key.pem_entry_decode(entry)}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp public_key_of({:RSAPrivateKey, _version, modulus, exponent, _, _, _, _, _, _, _}) do
    {:RSAPublicKey, modulus, exponent}
  end

  defp public_key_of({:ECPrivateKey, _version, _private, _params, point, _attributes}) do
    {:ECPoint, point}
  end

  defp public_key_of(_other), do: :unsupported_key

  defp certificate_public_key(der) do
    der |> decode_tbs() |> tbs_certificate(:subjectPublicKeyInfo) |> subject_public_key_info(:subjectPublicKey)
  end

  defp decode_tbs(der) do
    {:OTPCertificate, tbs, _algorithm, _signature} = :public_key.pkix_decode_cert(der, :otp)
    tbs
  end

  defp parse_asn1_time({:utcTime, charlist}) do
    <<year::binary-size(2), rest::binary>> = List.to_string(charlist)
    two_digit_year = String.to_integer(year)
    century = if two_digit_year >= 50, do: "19", else: "20"

    parse_asn1_time({:generalTime, ~c"#{century}#{year}#{rest}"})
  end

  defp parse_asn1_time({:generalTime, charlist}) do
    <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
      minute::binary-size(2), second::binary-size(2), "Z">> = List.to_string(charlist)

    {:ok, date_time, 0} = DateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z")

    date_time
  end

  defp failure(check, reason, extra_details \\ %{}) do
    {:error,
     ErrorMessage.unprocessable_entity(
       "shared certificate not fetched: #{reason}",
       Map.put(extra_details, :check, check)
     )}
  end
end
