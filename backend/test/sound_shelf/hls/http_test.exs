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

    test "refuses non-public IPv6 addresses including mapped forms" do
      for address <- [
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
            {0, 0, 0, 0, 0, 0, 0x7F00, 0x0001},
            {0x64, 0xFF9B, 0, 0, 0, 0, 0, 0},
            {0x100, 0, 0, 0, 0, 0, 0, 0},
            {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0},
            {0x2002, 0, 0, 0, 0, 0, 0, 0},
            {0xFC00, 0, 0, 0, 0, 0, 0, 0},
            {0xFE80, 0, 0, 0, 0, 0, 0, 0},
            {0xFF00, 0, 0, 0, 0, 0, 0, 0}
          ] do
        refute Destination.public_address?(address), "expected #{inspect(address)} to be refused"
      end
    end

    test "accepts public IPv4 and IPv6 addresses" do
      assert Destination.public_address?({93, 184, 216, 34})
      assert Destination.public_address?({2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25C8, 0x1946})
    end
  end

  describe "destination policy" do
    test "refuses a hostname that resolves to a private address" do
      resolver = fn _host -> {:ok, [@private_address]} end

      assert {:error, :non_public_address, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a hostname with mixed public and private answers" do
      resolver = fn _host -> {:ok, [@public_address, @private_address]} end

      assert {:error, :mixed_dns_answers, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a hostname that does not resolve" do
      resolver = fn _host -> {:error, :dns_failure} end

      assert {:error, :dns_failure, _budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "refuses a URL with credentials before resolving anything" do
      resolver = fn _host -> flunk("the resolver must not run for a refused URL") end

      assert {:error, :url_credentials, _budget} =
               fetch("https://user:secret@media.test/playlist.m3u8", dns_resolver: resolver)
    end

    test "charges every refused request to the shared budget" do
      resolver = fn _host -> {:ok, [@private_address]} end
      budget = HTTP.new_budget()

      assert {:error, :non_public_address, budget} =
               fetch("https://media.test/playlist.m3u8", dns_resolver: resolver, budget: budget)

      assert budget.requests == 1
    end

    test "resolves the loopback name into addresses and refuses it" do
      assert {:ok, addresses} = Destination.system_resolver("localhost")
      assert is_list(addresses)
      assert addresses != []

      assert {:error, :non_public_address, _budget} =
               fetch("https://localhost/playlist.m3u8",
                 dns_resolver: &Destination.system_resolver/1
               )
    end
  end

  describe "transport capability with a generated loopback TLS server" do
    test "fetches over real TLS while verifying the hostname", %{certificates: certificates} do
      server =
        start_server(certificates, fn request, socket ->
          assert request.peer == @loopback
          TLSFixture.respond(socket, 200, [{"content-type", "text/plain"}], "playlist")
        end)

      assert {:ok, response, budget} = fixture_fetch("/playlist.m3u8", server, certificates)

      assert response.status == 200
      assert response.body == "playlist"
      assert budget.requests == 1
      assert budget.bytes == byte_size("playlist")
    end

    test "resolves the hostname only once and connects to that address", %{
      certificates: certificates
    } do
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      resolver = fn _host ->
        Agent.update(agent, &(&1 + 1))
        {:ok, [@loopback]}
      end

      server =
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "pinned")
        end)

      assert {:ok, %{status: 200}, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, dns_resolver: resolver)

      assert Agent.get(agent, & &1) == 1
    end

    test "refuses a certificate signed by an untrusted authority", %{certificates: certificates} do
      server =
        start_server(certificates, :untrusted, fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "nope")
        end)

      assert {:error, :tls_verification_failed, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "refuses a certificate for another hostname", %{certificates: certificates} do
      server =
        start_server(certificates, :other, fn _request, socket ->
          TLSFixture.respond(socket, 200, [], "nope")
        end)

      assert {:error, :tls_verification_failed, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end

    test "follows an explicit redirect and charges it to the budget", %{
      certificates: certificates
    } do
      server =
        start_server(certificates, fn request, socket ->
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

    test "refuses a redirect to a private destination", %{certificates: certificates} do
      server =
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 302, [{"location", "https://private.test/secret"}], "moved")
        end)

      resolver = fn
        @hostname -> {:ok, [@loopback]}
        _host -> {:ok, [@private_address]}
      end

      assert {:error, :non_public_address, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, dns_resolver: resolver)
    end

    test "refuses a redirect to a scheme other than https", %{certificates: certificates} do
      server =
        start_server(certificates, fn _request, socket ->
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
        start_server(certificates, fn _request, socket ->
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
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 302, [{"location", "/next"}], "moved")
        end)

      assert {:error, :too_many_redirects, budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)

      assert budget.requests == 4
    end

    test "refuses a body larger than the caller cap", %{certificates: certificates} do
      server =
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 200, [], String.duplicate("x", 4_096))
        end)

      assert {:error, :response_too_large, budget} =
               fixture_fetch("/segment.ts", server, certificates, max_body_bytes: 1_024)

      assert budget.bytes == 4_096
    end

    test "refuses to spend more than the shared request budget", %{certificates: certificates} do
      server =
        start_server(certificates, fn _request, socket ->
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
        start_server(certificates, fn _request, socket ->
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
      server = start_server(certificates, fn _request, _socket -> Process.sleep(2_000) end)

      assert {:error, :idle_timeout, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates, idle_timeout_ms: 200)
    end

    test "fails when a response takes longer than the absolute request deadline", %{
      certificates: certificates
    } do
      server =
        start_server(certificates, fn _request, socket ->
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
        start_server(certificates, fn _request, socket ->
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
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 404, [], "missing")
        end)

      assert {:error, {:http_status, 404}, _budget} =
               fixture_fetch("/missing.ts", server, certificates)
    end

    test "refuses a compressed response", %{certificates: certificates} do
      server =
        start_server(certificates, fn _request, socket ->
          TLSFixture.respond(socket, 200, [{"content-encoding", "gzip"}], "compressed")
        end)

      assert {:error, :unsupported_content_encoding, _budget} =
               fixture_fetch("/playlist.m3u8", server, certificates)
    end
  end

  defp fetch(url, opts) do
    HTTP.fetch(
      url,
      Keyword.merge(
        [
          budget: HTTP.new_budget(),
          max_body_bytes: 1_048_576,
          dns_resolver: fn _host -> {:ok, [@loopback]} end
        ],
        opts
      )
    )
  end

  defp fixture_fetch(path, server, certificates, opts \\ []) do
    fetch(
      "https://#{@hostname}:#{server.port}#{path}",
      Keyword.merge(
        [
          dns_resolver: fn _host -> {:ok, [@loopback]} end,
          allowed_addresses: [@loopback],
          trusted_certificates: certificates.trusted_ca
        ],
        opts
      )
    )
  end

  defp start_server(certificates, handler), do: start_server(certificates, :media, handler)

  defp start_server(certificates, certificate, handler) do
    {:ok, server} = TLSFixture.start_server(handler, certificate)
    on_exit(fn -> :ssl.close(server.socket) end)
    server
  end
end
