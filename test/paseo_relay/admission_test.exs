defmodule PaseoRelay.AdmissionTest do
  use ExUnit.Case, async: true

  alias PaseoRelay.Admission
  alias PaseoRelay.Connection

  # Frozen cross-language vector: SECRET = 32 zero bytes.
  @vector_route "rt-2nrmx77olntinarpfhkhs7win5pheswrd3tjcup6foc3uqkiz4dq"
  @vector_header "Bearer preimage.v1.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

  describe "publisher on a preimage route" do
    test "admits the frozen vector as an anonymous route" do
      assert {:ok, %{tier: :anonymous}} = Admission.admit(server(@vector_route), @vector_header)
    end

    test "admits a data connection with the same credential" do
      connection = server(@vector_route, connection_id: "conn_1")

      assert {:ok, %{tier: :anonymous}} = Admission.admit(connection, @vector_header)
    end

    test "admits any route derived from its own secret" do
      for _ <- 1..20 do
        secret = :crypto.strong_rand_bytes(32)

        assert {:ok, %{tier: :anonymous}} =
                 Admission.admit(server(route_for(secret)), header_for(secret))
      end
    end

    test "matches the Bearer scheme without regard to case" do
      for scheme <- ["bearer", "BEARER", "BeArEr"] do
        header = scheme <> " preimage.v1.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

        assert {:ok, %{tier: :anonymous}} = Admission.admit(server(@vector_route), header)
      end
    end

    test "requires a credential" do
      assert {:rejected, :missing_auth} = Admission.admit(server(@vector_route), nil)
    end

    test "rejects a secret that does not derive the route" do
      other = :crypto.strong_rand_bytes(32)

      assert {:rejected, :invalid_auth} =
               Admission.admit(server(@vector_route), header_for(other))
    end

    test "rejects credentials that are not a single preimage token" do
      secret = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

      malformed = [
        "",
        "Bearer",
        "Bearer ",
        "Basic preimage.v1.#{secret}",
        "preimage.v1.#{secret}",
        "Bearer  preimage.v1.#{secret}",
        "Bearer preimage.v1.#{secret} ",
        "Bearer preimage.v1.#{secret}\t",
        "Bearer preimage.v1.#{secret}, Bearer preimage.v1.#{secret}",
        "Bearer preimage.v1.#{secret},",
        "Bearer preimage.v2.#{secret}",
        "Bearer Preimage.v1.#{secret}",
        "Bearer grant.v1.#{secret}",
        "Bearer preimage.v1",
        "Bearer preimage.v1.#{secret}.extra",
        "Bearer preimage.v1.",
        "Bearer #{secret}"
      ]

      for header <- malformed do
        assert {:rejected, :invalid_auth} = Admission.admit(server(@vector_route), header),
               "expected #{inspect(header)} to be rejected"
      end
    end

    test "rejects secrets that are not the canonical encoding of 32 bytes" do
      canonical = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

      secrets = [
        # padded
        canonical <> "=",
        # standard alphabet instead of url-safe
        String.duplicate("+", 43),
        String.duplicate("/", 43),
        # non-zero trailing bits that decode to the same 32 bytes
        String.slice(canonical, 0, 42) <> "B",
        # 31 and 33 bytes
        Base.url_encode64(<<0::248>>, padding: false),
        Base.url_encode64(<<0::264>>, padding: false),
        # not base64url at all
        String.duplicate("!", 43)
      ]

      for secret <- secrets do
        assert {:rejected, :invalid_auth} =
                 Admission.admit(server(@vector_route), "Bearer preimage.v1." <> secret),
               "expected #{inspect(secret)} to be rejected"
      end
    end

    test "never raises on arbitrary credential bytes" do
      for _ <- 1..200 do
        header = "Bearer preimage.v1." <> :crypto.strong_rand_bytes(Enum.random(0..80))

        assert {:rejected, reason} = Admission.admit(server(@vector_route), header)
        assert reason == :invalid_auth
      end

      for _ <- 1..200 do
        header = :crypto.strong_rand_bytes(Enum.random(0..80))

        assert {:rejected, :invalid_auth} = Admission.admit(server(@vector_route), header)
      end
    end
  end

  describe "a route that merely looks like a preimage route" do
    test "is denied however it is spelled, even with a credential" do
      routes = [
        "rt-",
        "rt-short",
        # uppercase body
        String.upcase(@vector_route) |> String.replace_prefix("RT-", "rt-"),
        # the prefix is reserved in any case
        String.replace_prefix(@vector_route, "rt-", "RT-"),
        String.replace_prefix(@vector_route, "rt-", "Rt-"),
        String.replace_prefix(@vector_route, "rt-", "rT-"),
        "RT-short",
        # one character too many and too few
        @vector_route <> "a",
        String.slice(@vector_route, 0..-2//1),
        # base32 alphabet excludes 0, 1, 8 and 9
        "rt-" <> String.duplicate("1", 52),
        # padding and separators
        "rt-" <> String.duplicate("a", 51) <> "=",
        "rt-" <> String.duplicate("a", 51) <> "-",
        "rt-" <> String.duplicate("a", 51) <> "\n"
      ]

      for route <- routes, header <- [nil, @vector_header] do
        assert {:rejected, :route_denied} = Admission.admit(server(route), header),
               "expected #{inspect(route)} to be denied"
      end
    end

    test "is denied for the data connection as well" do
      connection = server("rt-nope", connection_id: "conn_1")

      assert {:rejected, :route_denied} = Admission.admit(connection, @vector_header)
    end
  end

  describe "legacy routes and clients" do
    test "admit a legacy publisher exactly as before" do
      for header <- [nil, "", "Bearer anything", @vector_header] do
        assert {:ok, %{tier: :legacy}} = Admission.admit(server("srv_abc123"), header)
      end
    end

    test "admit a client without a credential on any route" do
      for route <- ["srv_abc123", @vector_route, "rt-malformed"] do
        assert {:ok, %{tier: :client}} = Admission.admit(client(route), nil)
        assert {:ok, %{tier: :client}} = Admission.admit(client(route), "Bearer junk")
      end
    end
  end

  defp server(route, options \\ []) do
    %Connection{
      server_id: route,
      role: :server,
      version: 2,
      connection_id: Keyword.get(options, :connection_id, "")
    }
  end

  defp client(route) do
    %Connection{server_id: route, role: :client, version: 2, connection_id: "conn_c"}
  end

  defp route_for(secret) do
    digest = :crypto.hash(:sha256, "paseo-relay-route/1" <> secret)
    "rt-" <> Base.encode32(digest, case: :lower, padding: false)
  end

  defp header_for(secret), do: "Bearer preimage.v1." <> Base.url_encode64(secret, padding: false)
end
