defmodule PaseoRelay.RouteAdmissionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PaseoRelay.Ownership
  alias PaseoRelay.Placement

  # Frozen cross-language vector: SECRET = 32 zero bytes.
  @route "rt-2nrmx77olntinarpfhkhs7win5pheswrd3tjcup6foc3uqkiz4dq"
  @secret "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
  @bearer "Authorization: Bearer preimage.v1.#{@secret}\r\n"

  setup do
    assert_eventually(fn -> PaseoRelay.Metrics.value(:active_websockets) == 0 end)

    on_exit(fn ->
      assert_eventually(fn -> PaseoRelay.Metrics.value(:active_websockets) == 0 end)
    end)

    reference = {:route_admission, System.unique_integer([:positive])}

    start_supervised!(
      {PaseoRelay.Listener,
       ref: reference,
       config: PaseoRelay.Config.defaults(),
       ip: {127, 0, 0, 1},
       port: 0,
       acceptors: 2,
       max_connections: 100}
    )

    # A fresh route for each test: sessions and homes outlive their sockets.
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    %{
      port: PaseoRelay.Listener.port(reference),
      route: route_for(secret),
      secret: secret,
      bearer: "Authorization: Bearer preimage.v1.#{secret}\r\n"
    }
  end

  describe "an authenticated publisher" do
    test "opens the control socket and a data socket on the frozen vector route", %{port: port} do
      {control, response} = upgrade(port, query(@route, "server", connection_id: ""), [@bearer])
      assert "HTTP/1.1 101" <> _ = response

      {data, response} = upgrade(port, query(@route, "server", connection_id: "c1"), [@bearer])
      assert "HTTP/1.1 101" <> _ = response

      :gen_tcp.close(data)
      :gen_tcp.close(control)
    end

    test "is accepted on the v1 protocol too", %{port: port, route: route, bearer: bearer} do
      {socket, response} = upgrade(port, "serverId=#{route}&role=server", [bearer])
      assert "HTTP/1.1 101" <> _ = response
      :gen_tcp.close(socket)
    end
  end

  describe "a publisher that fails admission" do
    test "gets 403 with the reason, before it can claim anything", %{
      port: port,
      route: route,
      bearer: bearer,
      secret: secret
    } do
      other = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      padded = secret <> "="

      cases = [
        {"missing_auth", route, []},
        {"invalid_auth", route, ["Authorization: Bearer preimage.v1.#{other}\r\n"]},
        {"invalid_auth", route, ["Authorization: Basic abc\r\n"]},
        {"invalid_auth", route, ["Authorization: Bearer preimage.v1.#{padded}\r\n"]},
        {"invalid_auth", route, ["Authorization: Bearer preimage.v1.#{secret} x\r\n"]},
        {"invalid_auth", route, [bearer, bearer]},
        {"route_denied", "rt-1" <> binary_part(route, 4, 51), [bearer]},
        {"route_denied", String.upcase(route) |> String.replace("RT-", "rt-"), [bearer]},
        {"route_denied", "RT-" <> binary_part(route, 3, 52), [bearer]},
        {"route_denied", "Rt-" <> binary_part(route, 3, 52), []},
        {"route_denied", "rt-short", []},
        {"route_denied", "rt-", [bearer]}
      ]

      before = rejections()
      connection_rejections = PaseoRelay.Metrics.value(:connection_rejections)

      log =
        capture_log(fn ->
          for {reason, route, headers} <- cases, role_query <- ["", "&connectionId=c1"] do
            {socket, response} =
              upgrade(port, "serverId=#{route}&role=server&v=2#{role_query}", headers)

            assert "HTTP/1.1 403" <> _ = response,
                   "#{reason} #{inspect(headers)} on #{route}: #{response}"

            assert response =~ "x-paseo-relay-error: #{reason}\r\n"
            :gen_tcp.close(socket)
            assert Ownership.owner_pid(route) == :undefined
          end
        end)

      assert log == ""

      for reason <- ["missing_auth", "invalid_auth", "route_denied"] do
        expected = Enum.count(cases, &(elem(&1, 0) == reason)) * 2
        assert rejections()[reason] - before[reason] == expected
      end

      assert PaseoRelay.Metrics.value(:connection_rejections) == connection_rejections
      assert PaseoRelay.Metrics.value(:active_websockets) == 0
    end

    test "never reveals the credential it was given", %{port: port, route: route} do
      log =
        capture_log(fn ->
          {socket, response} =
            upgrade(port, query(route, "server", connection_id: ""), [
              "Authorization: Bearer preimage.v1.#{Base.url_encode64(<<1::256>>, padding: false)}\r\n"
            ])

          assert "HTTP/1.1 403" <> _ = response
          refute response =~ "preimage"
          :gen_tcp.close(socket)
        end)

      refute log =~ "preimage"
    end

    test "does not record a placement home", %{port: port, route: route, bearer: bearer} do
      denied = "rt-" <> String.duplicate("a", 52)

      {socket, response} = upgrade(port, query(denied, "server", connection_id: ""), [bearer])
      assert "HTTP/1.1 403" <> _ = response
      :gen_tcp.close(socket)

      {socket, response} = upgrade(port, query(route, "server", connection_id: ""), [])
      assert "HTTP/1.1 403" <> _ = response
      :gen_tcp.close(socket)

      # A later direct arrival is processed after the rejected ones.
      barrier = "srv_barrier_#{System.unique_integer([:positive])}"
      {socket, response} = upgrade(port, query(barrier, "server", connection_id: ""), [])
      assert "HTTP/1.1 101" <> _ = response
      assert await_home(barrier) == node()
      :gen_tcp.close(socket)

      assert Placement.home(denied) == nil
      assert Placement.home(route) == nil
    end

    test "cannot displace the live publisher of the route", %{
      port: port,
      route: route,
      bearer: bearer
    } do
      {live, response} = upgrade(port, query(route, "server", connection_id: ""), [bearer])
      assert "HTTP/1.1 101" <> _ = response
      owner = Ownership.owner_pid(route)
      assert is_pid(owner)

      {intruder, response} = upgrade(port, query(route, "server", connection_id: ""), [])
      assert "HTTP/1.1 403" <> _ = response
      :gen_tcp.close(intruder)

      assert Ownership.owner_pid(route) == owner
      assert PaseoRelay.Metrics.value(:active_websockets) == 1
      assert answers_ping?(live)
      :gen_tcp.close(live)
    end
  end

  describe "clients and legacy publishers" do
    test "a client needs no credential on any route", %{port: port, route: route} do
      for route <- [route, "rt-malformed", "srv_legacy_client"] do
        {socket, response} = upgrade(port, "serverId=#{route}&role=client&v=2", [])
        assert "HTTP/1.1 101" <> _ = response, "client on #{route}"
        :gen_tcp.close(socket)
      end
    end

    test "a legacy publisher needs no credential", %{port: port, bearer: bearer} do
      for headers <- [[], [bearer], ["Authorization: nonsense\r\n"]] do
        route = "srv_legacy_#{System.unique_integer([:positive])}"
        {socket, response} = upgrade(port, query(route, "server", connection_id: ""), headers)
        assert "HTTP/1.1 101" <> _ = response
        :gen_tcp.close(socket)
      end
    end
  end

  describe "request header limit" do
    test "lets a credential of several KiB arrive and bounds it", %{port: port} do
      route = "srv_headers_#{System.unique_integer([:positive])}"
      query = query(route, "server", connection_id: "")
      long = fn bytes -> "Authorization: Bearer " <> String.duplicate("a", bytes) end

      # Cowboy checks the limit while a header line is still arriving. 6 KiB is
      # over its default limit of 4 KiB.
      socket = open(port, query, [long.(6_000)], :partial)
      Process.sleep(50)
      :ok = :gen_tcp.send(socket, "\r\n\r\n")
      assert {:ok, "HTTP/1.1 101" <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.close(socket)

      socket = open(port, query, [long.(9_000)], :partial)
      assert {:ok, "HTTP/1.1 431" <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.close(socket)
    end

    test "leaves the limit of every other header at Cowboy's default", %{port: port} do
      route = "srv_headers_#{System.unique_integer([:positive])}"
      other = "X-Other: " <> String.duplicate("a", 5_000)

      socket = open(port, query(route, "server", connection_id: ""), [other], :partial)
      assert {:ok, "HTTP/1.1 431" <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.close(socket)
    end
  end

  defp route_for(encoded_secret) do
    secret = Base.url_decode64!(encoded_secret, padding: false)
    digest = :crypto.hash(:sha256, "paseo-relay-route/1" <> secret)
    "rt-" <> Base.encode32(digest, case: :lower, padding: false)
  end

  defp query(route, role, connection_id: connection_id) do
    "serverId=#{route}&role=#{role}&v=2&connectionId=#{connection_id}"
  end

  defp upgrade(port, query, headers) do
    socket = open(port, query, headers, :complete)
    {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
    {socket, response}
  end

  # `:partial` leaves the last header unfinished, as a slow sender would.
  defp open(port, query, headers, head) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    request = [
      "GET /ws?",
      query,
      " HTTP/1.1\r\nHost: relay.test\r\n",
      "Upgrade: websocket\r\nConnection: Upgrade\r\n",
      "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
      headers,
      if(head == :complete, do: "\r\n", else: "")
    ]

    :ok = :gen_tcp.send(socket, request)
    socket
  end

  # An unmasked ping from a client with an all-zero mask key leaves the payload as is.
  defp answers_ping?(socket) do
    payload = ~s({"type":"ping"})
    :ok = :gen_tcp.send(socket, [<<0x81, 0x80 + byte_size(payload), 0, 0, 0, 0>>, payload])
    receive_until(socket, "pong", "", System.monotonic_time(:millisecond) + 2_000)
  end

  defp receive_until(socket, needle, received, deadline) do
    cond do
      received =~ needle ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        case :gen_tcp.recv(socket, 0, 100) do
          {:ok, data} -> receive_until(socket, needle, received <> data, deadline)
          {:error, :timeout} -> receive_until(socket, needle, received, deadline)
          {:error, _closed} -> false
        end
    end
  end

  defp rejections do
    ~r/paseo_relay_server_auth_rejections_total\{reason="(\w+)"\} (\d+)/
    |> Regex.scan(PaseoRelay.Metrics.render(:unavailable))
    |> Map.new(fn [_line, reason, count] -> {reason, String.to_integer(count)} end)
  end

  defp await_home(server_id, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    case Placement.home(server_id) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline, do: flunk("no home recorded")
        Process.sleep(10)
        await_home(server_id, deadline)

      home ->
        home
    end
  end

  defp assert_eventually(check, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      check.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition did not become true")

      true ->
        Process.sleep(10)
        assert_eventually(check, deadline)
    end
  end
end
