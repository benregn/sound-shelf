defmodule SoundShelf.HLS.HTTPTest do
  @moduledoc """
  Tests for the bounded public-HTTPS transport.

  The policy tests run without any network: they inject a resolver and check
  that non-public, mixed and hostile destinations are refused. The transport
  capability tests use a generated loopback TLS server with a generated
  certificate authority. Those tests prove what the transport can do; they do
  not claim that a public destination was allowed by the default policy.
  """
  use ExUnit.Case, async: true

  alias SoundShelf.HLS.HTTP
  alias SoundShelf.HLS.HTTP.Destination
  alias SoundShelf.TLSFixture

  @hostname "media.test"
  @loopback {127, 0, 0, 1}
  @ipv6_loopback {0, 0, 0, 0, 0, 0, 0, 1}
  @public_address {93, 184, 216, 34}
  @private_address {10, 0, 0, 7}

  setup_all do
    {:ok, certificates} = TLSFixture.certificates()
    {:ok, certificates: certificates}
  end

  describe "URL policy" do
    test "refuses a scheme other than https" do
      assert Destination.parse_url("http://media.test/playlist.m3u8") ==
               {:error, :unsupported_scheme}

      assert Destination.parse_url("file:///etc/passwd") == {:error, :unsupported_scheme}
    end

    test "refuses credentials in the URL" do
      assert Destination.parse_url("https://user:secret@media.test/x") ==
               {:error, :url_credentials}

      assert Destination.parse_url("https://user@media.test/x") == {:error, :url_credentials}
    end

    test "refuses a URL longer than 2048 bytes" do
      long = "https://media.test/" <> String.duplicate("a", 2_048)

      assert Destination.parse_url(long) == {:error, :url_too_long}
    end

    test "refuses a port outside the valid range" do
      assert Destination.parse_url("https://media.test:99999/x") == {:error, :invalid_url}
    end

    test "refuses an IP literal host" do
      assert Destination.parse_url("https://93.184.216.34/x") == {:error, :ip_literal_host}

      assert Destination.parse_url("https://[2606:2800:220:1:248:1893:25c8:1946]/x") ==
               {:error, :ip_literal_host}
    end

    test "refuses a URL without a host" do
      assert Destination.parse_url("https:///playlist.m3u8") == {:error, :invalid_url}
      assert Destination.parse_url("not a url") == {:error, :unsupported_scheme}
    end

    test "refuses a request target that could smuggle a request" do
      assert Destination.parse_url("https://media.test/a b") == {:error, :invalid_url}

      assert Destination.parse_url("https://media.test/a\r\nX-Injected: 1") ==
               {:error, :invalid_url}

      assert Destination.parse_url("https://media.test/%zz") == {:error, :invalid_url}
    end

    test "accepts an ordinary request target" do
      assert {:ok, uri} =
               Destination.parse_url("https://media.test/v1/stream/hls/1/playlist.m3u8?token=a%2Fb")

      assert Destination.request_target(uri) == "/v1/stream/hls/1/playlist.m3u8?token=a%2Fb"
    end
  end

  describe "address policy" do
    test "refuses non-public IPv4 addresses" do
      for address <- [
            {0, 0, 0, 0},
            {10, 0, 0, 1},
            {100, 64, 0, 1},
            {127, 0, 0, 1},
            {169, 254, 1, 1},
            {172, 16, 0, 1},
            {192, 0, 2, 1},
            {192, 168, 1, 1},
            {198, 18, 0, 1},
            {198, 51, 100, 1},
            {203, 0, 113, 1},
            {224, 0, 0, 1},
            {255, 255, 255, 255}
          ] do
        refute Destination.public_address?(address), "expected #{inspect(address)} to be refused"
      end
    end

    test "refuses IPv6 addresses outside the global unicast space" do
      for address <- [
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
            {0, 0, 0, 0, 0, 0, 0x7F00, 0x0001},
            {0x64, 0xFF9B, 0, 0, 0, 0, 0, 0},
            {0x100, 0, 0, 0, 0, 0, 0, 0},
            {0xFC00, 0, 0, 0, 0, 0, 0, 0},
            {0xFE80, 0, 0, 0, 0, 0, 0, 0},
            {0xFF00, 0, 0, 0, 0, 0, 0, 0},
            {0xFEC0, 0, 0, 0, 0, 0, 0, 1},
            {0x4000, 0, 0, 0, 0, 0, 0, 1}
          ] do
        refute Destination.public_address?(address), "expected #{inspect(address)} to be refused"
      end
    end

    test "refuses special-use IPv6 addresses inside the global unicast space" do
      for address <- [
            {0x2001, 0x0000, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x0002, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
            {0x2002, 0, 0, 0, 0, 0, 0, 1},
            {0x2620, 0x004F, 0x8000, 0, 0, 0, 0, 1},
            {0x3FFF, 0, 0, 0, 0, 0, 0, 1}
          ] do
        refute Destination.public_address?(address), "expected #{inspect(address)} to be refused"
      end
    end

    test "accepts public IPv4 and IPv6 addresses" do
      assert Destination.public_address?({93, 184, 216, 34})
      assert Destination.public_address?({0x2001, 0x4860, 0x4860, 0, 0, 0, 0, 0x8888})
      assert Destination.public_address?({0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111})
    end

    test "keeps the boundary of the special-use IPv6 ranges" do
      assert Destination.public_address?({0x2001, 0x0200, 0, 0, 0, 0, 0, 1})
      refute Destination.public_address?({0x2001, 0x01FF, 0, 0, 0, 0, 0, 1})
      refute Destination.public_address?({0x3FFF, 0x0FFF, 0, 0, 0, 0, 0, 1})
      assert Destination.public_address?({0x3FFF, 0x1000, 0, 0, 0, 0, 0, 1})
    end
  end

  describe "name resolution policy" do
    test "accepts an answer of one family when the other family has no record" do
      assert Destination.combine({:ok, [{93, 184, 216, 34}]}, {:error, :no_records}) ==
               {:ok, [{93, 184, 216, 34}]}

      assert Destination.combine(
               {:error, :no_records},
               {:ok, [{0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111}]}
             ) ==
               {:ok, [{0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111}]}
    end

    test "refuses an incomplete resolution" do
      assert Destination.combine({:ok, [{93, 184, 216, 34}]}, {:error, :resolution_failed}) ==
               {:error, :resolution_failed}

      assert Destination.combine({:error, :resolution_failed}, {:ok, [{93, 184, 216, 34}]}) ==
               {:error, :resolution_failed}

      assert Destination.combine({:error, :no_records}, {:error, :no_records}) ==
               {:error, :dns_failure}
    end

    test "resolves the loopback name into addresses and refuses it" do
      assert {:ok, addresses} = Destination.system_resolver("localhost", 5_000)
      assert is_list(addresses)
      assert addresses != []

      assert {:error, :non_public_address, _budget} =
               fetch("https://localhost/playlist.m3u8",
                 dns_resolver: &Destination.system_resolver/2
               )
    end
  end

  describe "destination policy" do
    test "refuses a hostname that resolves to a private address" do
      resolver = fn _host, _timeout -> {:ok, [@private_address]} end

      assert {:error, :non_public_address, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a hostname with mixed public and private answers" do
      resolver = fn _host, _timeout -> {:ok, [@public_address, @private_address]} end

      assert {:error, :mixed_dns_answers, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a hostname that does not resolve" do
      resolver = fn _host, _timeout -> {:error, :dns_failure} end

      assert {:error, :dns_failure, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a URL with credentials before resolving anything" do
      resolver = fn _host, _timeout -> flunk("the resolver must not run for a refused URL") end

      assert {:error, :url_credentials, _budget} =
               fetch("https://user:secret@media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "charges every refused request to the shared budget" do
      resolver = fn _host, _timeout -> {:ok, [@private_address]} end
      budget = HTTP.new_budget()

      assert {:error, :non_public_address, budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver, budget: budget)

      assert budget.requests == 1
    end
  end

  describe "deadlines during work" do
    test "refuses a name resolution that outlives the request deadline" do
      resolver = fn _host, _timeout ->
        Process.sleep(300)
        {:ok, [@public_address]}
      end

      started = System.monotonic_time(:millisecond)

      assert {:error, :request_timeout, _budget} =
               fetch("https://media.test/playlist.m3u8",
                 dns_resolver: resolver,
                 request_timeout_ms: 50
               )

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 250, "the fetch waited #{elapsed}ms for a 50ms request deadline"
    end

    test "refuses a connection that outlives the request deadline", %{certificates: certificates} do
      server = start_server(fn _request, _socket -> :ok end, handshake: false)

      started = System.monotonic_time(:millisecond)

      assert {:error, :request_timeout, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, request_timeout_ms: 200)

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 1_500, "the fetch waited #{elapsed}ms for a 200ms request deadline"
    end

    test "refuses work after the overall acquisition deadline passed" do
      resolver = fn _host, _timeout ->
        Process.sleep(300)
        {:ok, [@public_address]}
      end

      budget = HTTP.new_budget(overall_timeout_ms: 50)

      assert {:error, :acquisition_timeout, _budget} =
               fetch("https://media.test/playlist.m3u8",
                 dns_resolver: resolver,
                 request_timeout_ms: 10_000,
                 budget: budget
               )
    end

    test "leaves nothing behind when a name resolution times out" do
      resolver = fn _host, _timeout ->
        Process.sleep(300)
        {:ok, [@public_address]}
      end

      assert {:error, :request_timeout, _budget} =
               fetch("https://media.test/playlist.m3u8",
                 dns_resolver: resolver,
                 request_timeout_ms: 50
               )

      refute_receive _, 50
    end

    test "accepts a name resolution that finishes just in time", %{certificates: certificates} do
      resolver = fn _host, timeout ->
        wait = max(timeout - 100, 0)
        Process.sleep(wait)
        {:ok, [@loopback]}
      end

      handler = fn _request, socket -> TLSFixture.respond(socket, 200, [], "ok") end
      server = start_server(handler)

      assert {:ok, %{status: 200}, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates,
                 dns_resolver: resolver,
                 request_timeout_ms: 500
               )

      refute_receive {:DOWN, _monitor, _process, _pid, _reason}, 20
    end

    test "refuses a name resolution that fails" do
      resolver = fn _host, _timeout -> raise "resolver failure" end

      assert {:error, :dns_resolution_failed, _budget} =
               fetch("https://media.test/playlist.m3u8",
                 dns_resolver: resolver,
                 request_timeout_ms: 500
               )

      refute_receive {:DOWN, _monitor, _process, _pid, _reason}, 20
    end
  end

  describe "transport capability with a generated loopback TLS server" do
    test "fetches over real TLS while verifying the hostname", %{certificates: certificates} do
      server =
        start_server(fn request, socket ->
          assert request.peer == @loopback
          TLSFixture.respond(socket, 200, [{"content-type", "text/plain"}], "playlist")
        end)

      assert {:ok, response, budget} = fixture_fetch("/playlist.m3u8", server, certificates)

      assert response.status == 200
      assert response.body == "playlist"
      assert budget.requests == 1
      assert budget.bytes == byte_size("playlist")
    end

    test "fetches over real IPv6 loopback TLS", %{certificates: certificates} do
      server =
        start_server(
          fn request, socket ->
            assert request.peer == @ipv6_loopback
            TLSFixture.respond(socket, 200, [], "playlist")
          end,
          family: :inet6
        )

      assert {:ok, response, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, address: @ipv6_loopback)

      assert response.status == 200
      assert response.body == "playlist"
    end

    test "resolves the hostname only once and connects to that address", %{
      certificates: certificates
    } do
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      resolver = fn _host, _timeout ->
        Agent.update(agent, &(&1 + 1))
        {:ok, [@loopback]}
      end

      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "pinned")
        end)

      assert {:ok, %{status: 200}, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, dns_resolver: resolver)

      assert Agent.get(agent, & &1) == 1
    end

    test "refuses a certificate signed by an untrusted authority", %{certificates: certificates} do
      server =
        start_server(
          fn _request, socket ->
            TLSFixture.respond(socket, 200, [], "nope")
          end,
          certificate: :untrusted
        )

      assert {:error, :tls_verification_failed, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a certificate for another hostname", %{certificates: certificates} do
      server =
        start_server(
          fn _request, socket ->
            TLSFixture.respond(socket, 200, [], "nope")
          end,
          certificate: :other
        )

      assert {:error, :tls_verification_failed, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "follows an explicit redirect and charges it to the budget", %{
      certificates: certificates
    } do
      server =
        start_server(fn request, socket ->
          if request.path == "/playlist.m3u8" do
            TLSFixture.respond(socket, 302, [{"location", "/segments/one.ts"}], "moved")
          else
            TLSFixture.respond(socket, 200, [], "segment")
          end
        end)

      assert {:ok, response, budget} = fixture_fetch("/playlist.m3u8", server, certificates)

      assert response.status == 200
      assert response.body == "segment"
      assert budget.requests == 2
      assert budget.bytes == byte_size("moved") + byte_size("segment")
    end

    test "keeps the case of a redirect target", %{certificates: certificates} do
      parent = self()

      server =
        start_server(fn request, socket ->
          send(parent, {:path, request.path})

          if request.path == "/start" do
            TLSFixture.respond(
              socket,
              302,
              [{"location", "/MixedCase/Key?Signature=AbCd"}],
              "moved"
            )
          else
            TLSFixture.respond(socket, 200, [], "segment")
          end
        end)

      assert {:ok, response, _budget} = fixture_fetch("/start", server, certificates)

      assert response.status == 200
      assert_receive {:path, "/start"}
      assert_receive {:path, "/MixedCase/Key?Signature=AbCd"}
    end

    test "returns the effective URL of the fetched snapshot", %{certificates: certificates} do
      server =
        start_server(fn request, socket ->
          if request.path == "/playlist.m3u8" do
            TLSFixture.respond(socket, 302, [{"location", "/nested/playlist.m3u8"}], "moved")
          else
            TLSFixture.respond(socket, 200, [], "playlist")
          end
        end)

      assert {:ok, response, _budget} = fixture_fetch("/playlist.m3u8", server, certificates)

      assert response.effective_url.host == @hostname
      assert response.effective_url.path == "/nested/playlist.m3u8"
    end

    test "refuses a redirect to a private destination", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 302, [{"location", "https://private.test/secret"}], "moved")
        end)

      resolver = fn
        @hostname, _timeout -> {:ok, [@loopback]}
        _host, _timeout -> {:ok, [@private_address]}
      end

      assert {:error, :non_public_address, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, dns_resolver: resolver)
    end

    test "refuses a redirect to a scheme other than https", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(
            socket,
            302,
            [{"location", "http://media.test/playlist.m3u8"}],
            "moved"
          )
        end)

      assert {:error, :unsupported_scheme, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a redirect to a URL with credentials", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(
            socket,
            302,
            [{"location", "https://user:secret@media.test/x"}],
            "moved"
          )
        end)

      assert {:error, :url_credentials, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a redirect chain longer than three hops", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 302, [{"location", "/next"}], "moved")
        end)

      assert {:error, :too_many_redirects, budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)

      assert budget.requests == 4
    end

    test "refuses a body larger than the caller cap", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [], String.duplicate("x", 4_096))
        end)

      assert {:error, :response_too_large, budget} =
               fixture_fetch("/segment.ts", server, certificates, max_body_bytes: 1_024)

      assert budget.bytes == 4_096
    end

    test "refuses to spend more than the shared request budget", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "ok")
        end)

      budget = HTTP.new_budget(max_requests: 1)

      assert {:ok, _response, budget} =
               fixture_fetch("/one", server, certificates, budget: budget)

      assert {:error, :request_budget_exhausted, _budget} =
               fixture_fetch("/two", server, certificates, budget: budget)
    end

    test "refuses to receive more than the shared byte budget", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [], String.duplicate("x", 4_096))
        end)

      budget = HTTP.new_budget(max_bytes: 1_024)

      assert {:error, :byte_budget_exhausted, budget} =
               fixture_fetch("/segment.ts", server, certificates, budget: budget)

      assert budget.bytes > 1_024
    end

    test "fails when the server stays silent for longer than the idle timeout", %{
      certificates: certificates
    } do
      server = start_server(fn _request, _socket -> Process.sleep(2_000) end)

      assert {:error, :idle_timeout, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, idle_timeout_ms: 200)
    end

    test "fails when a response takes longer than the absolute request deadline", %{
      certificates: certificates
    } do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond_head(socket, 200, [], 100)
          Process.sleep(1_000)
        end)

      assert {:error, :request_timeout, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates,
                 request_timeout_ms: 200,
                 idle_timeout_ms: 2_000
               )
    end

    test "fails when the overall acquisition deadline has passed", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "ok")
        end)

      budget = HTTP.new_budget(overall_timeout_ms: 1)
      Process.sleep(5)

      assert {:error, :acquisition_timeout, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, budget: budget)
    end

    test "reports an ordinary error status without exposing the URL", %{
      certificates: certificates
    } do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 404, [], "missing")
        end)

      assert {:error, {:http_status, 404}, _budget} =
               fixture_fetch("/missing.ts", server, certificates)
    end

    test "refuses a compressed response", %{certificates: certificates} do
      server =
        start_server(fn _request, socket ->
          TLSFixture.respond(socket, 200, [{"content-encoding", "gzip"}], "compressed")
        end)

      assert {:error, :unsupported_content_encoding, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a compressed response that carries a trailer", %{certificates: certificates} do
      wire =
        "HTTP/1.1 200 OK\r\n" <>
          "Content-Encoding: gzip\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Trailer: X-End\r\n\r\n" <>
          "3\r\nabc\r\n" <>
          "0\r\nX-End: yes\r\n\r\n"

      server = start_server(fn _request, socket -> :ssl.send(socket, wire) end)

      assert {:error, :unsupported_content_encoding, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a compressed response that follows an informational response", %{
      certificates: certificates
    } do
      wire =
        "HTTP/1.1 103 Early Hints\r\n" <>
          "Link: </style.css>; rel=preload\r\n\r\n" <>
          "HTTP/1.1 200 OK\r\n" <>
          "Content-Encoding: gzip\r\n" <>
          "Content-Length: 3\r\n\r\n" <>
          "abc"

      server = start_server(fn _request, socket -> :ssl.send(socket, wire) end)

      assert {:error, :unsupported_content_encoding, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "keeps the redirect location of the final response", %{certificates: certificates} do
      parent = self()

      wire =
        "HTTP/1.1 103 Early Hints\r\n" <>
          "Link: </style.css>; rel=preload\r\n\r\n" <>
          "HTTP/1.1 302 Found\r\n" <>
          "Location: /segments/one.ts\r\n" <>
          "Content-Length: 0\r\n\r\n"

      server =
        start_server(fn request, socket ->
          send(parent, {:path, request.path})

          if request.path == "/playlist.m3u8" do
            :ssl.send(socket, wire)
          else
            TLSFixture.respond(socket, 200, [], "segment")
          end
        end)

      assert {:ok, response, _budget} = fixture_fetch("/playlist.m3u8", server, certificates)

      assert response.status == 200
      assert response.body == "segment"
      assert_receive {:path, "/playlist.m3u8"}
      assert_receive {:path, "/segments/one.ts"}
    end
  end

  defp fetch(url, opts) do
    HTTP.fetch(
      url,
      Keyword.merge(
        [
          budget: HTTP.new_budget(),
          max_body_bytes: 1_048_576,
          dns_resolver: fn _host, _timeout -> {:ok, [@loopback]} end
        ],
        opts
      )
    )
  end

  defp fixture_fetch(path, server, certificates, opts \\ []) do
    address = Keyword.get(opts, :address, @loopback)

    fetch(
      "https://#{@hostname}:#{server.port}#{path}",
      Keyword.merge(
        [
          dns_resolver: fn _host, _timeout -> {:ok, [address]} end,
          allowed_addresses: [address],
          trusted_certificates: certificates.trusted_ca
        ],
        opts
      )
    )
  end

  defp start_server(handler, opts \\ []) do
    {:ok, server} = TLSFixture.start_server(handler, opts)
    on_exit(fn -> :ssl.close(server.socket) end)
    server
  end
end
