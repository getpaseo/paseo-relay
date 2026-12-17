defmodule PaseoRelay.Admission do
  @moduledoc """
  Decides whether a WebSocket upgrade may enter the relay at all.

  Admission runs before the relay touches any state: before Placement records a
  daemon arrival, before Ownership resolves the route and before Capacity
  reserves a connection. A rejected upgrade changes nothing and is answered with
  `403` and an `x-paseo-relay-error` header carrying the reason.

  A route identifier `rt-<52 base32>` is derived from a 32-byte secret:

      "rt-" <> base32lower(sha256("paseo-relay-route/1" <> secret))

  The daemon that holds the secret proves it with
  `Authorization: Bearer preimage.v1.<base64url(secret)>`, so only that daemon
  can publish on the route. The relay stores nothing to check this. Every other
  string that starts with `rt-`, in any case, is reserved and denied; it never falls through
  to a legacy route. Legacy routes and clients are admitted as before.

  `admit/2` returns the admission policy of the connection. A later credential
  scheme adds a tier here without changing the caller.
  """

  alias PaseoRelay.Connection

  @route_domain "paseo-relay-route/1"
  @secret_bytes 32
  @secret_characters 43

  @type tier :: :legacy | :anonymous | :client
  @type reason :: :missing_auth | :invalid_auth | :route_denied
  @type result :: {:ok, %{tier: tier()}} | {:rejected, reason()}

  @doc "The reasons a publisher can be rejected, as sent in `x-paseo-relay-error`."
  @spec reasons() :: [reason()]
  def reasons, do: [:missing_auth, :invalid_auth, :route_denied]

  @doc """
  Admits `connection` given the value of its `Authorization` header, or `nil`
  when the request has none. Never raises on any input.
  """
  @spec admit(Connection.t(), String.t() | nil) :: result()
  def admit(%Connection{role: :client}, _authorization), do: {:ok, %{tier: :client}}

  def admit(%Connection{role: :server, server_id: route_id}, authorization) do
    cond do
      not reserved_prefix?(route_id) -> {:ok, %{tier: :legacy}}
      preimage_route?(route_id) -> verify_preimage(route_id, authorization)
      true -> {:rejected, :route_denied}
    end
  end

  # The prefix is reserved in any case, so `RT-...` cannot become a legacy route
  # that another implementation would treat as a preimage route.
  defp reserved_prefix?(<<prefix::binary-size(3), _rest::binary>>),
    do: String.downcase(prefix, :ascii) == "rt-"

  defp reserved_prefix?(_route_id), do: false

  # \A and \z: `$` would also match before a trailing newline.
  defp preimage_route?(route_id), do: Regex.match?(~r/\Art-[a-z2-7]{52}\z/, route_id)

  defp verify_preimage(_route_id, nil), do: {:rejected, :missing_auth}

  defp verify_preimage(route_id, authorization) do
    with {:ok, secret} <- preimage_secret(authorization),
         true <- derives_route?(secret, route_id) do
      {:ok, %{tier: :anonymous}}
    else
      _invalid -> {:rejected, :invalid_auth}
    end
  end

  # `Bearer preimage.v1.<secret>` with one token: Cowboy joins repeated headers
  # with ", ", so a comma or any whitespace means more than one credential.
  defp preimage_secret(<<scheme::binary-size(7), token::binary>>) do
    with true <- String.downcase(scheme, :ascii) == "bearer ",
         false <- token =~ ~r/[\s,]/,
         ["preimage", "v1", encoded] <- String.split(token, "."),
         {:ok, secret} <- decode_secret(encoded) do
      {:ok, secret}
    else
      _invalid -> :error
    end
  end

  defp preimage_secret(_authorization), do: :error

  # Exactly the unpadded encoding of 32 bytes: re-encoding rejects non-canonical
  # trailing bits that a lenient decoder would accept.
  defp decode_secret(encoded) when byte_size(encoded) == @secret_characters do
    with {:ok, secret} when byte_size(secret) == @secret_bytes <-
           Base.url_decode64(encoded, padding: false),
         true <- Base.url_encode64(secret, padding: false) == encoded do
      {:ok, secret}
    else
      _invalid -> :error
    end
  end

  defp decode_secret(_encoded), do: :error

  # Re-encoding the derived identifier avoids decoding the base32 of the route,
  # which accepts non-canonical forms. hash_equals/2 requires equal sizes.
  defp derives_route?(secret, route_id) do
    derived =
      "rt-" <>
        Base.encode32(:crypto.hash(:sha256, @route_domain <> secret),
          case: :lower,
          padding: false
        )

    byte_size(derived) == byte_size(route_id) and :crypto.hash_equals(derived, route_id)
  end
end
