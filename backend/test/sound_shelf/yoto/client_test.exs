defmodule SoundShelf.Yoto.ClientTest do
  @moduledoc """
  Controlled-provider coverage of the Yoto delivery HTTP boundary.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.FinchRewriteAdapter
  alias SoundShelf.Yoto.TransportServer

  @api_host "api.yotoplay.com"
  @token "synthetic-access-canary"
  @sha_256 String.duplicate("0123456789abcdef", 4)
  @upload_id "-JTCEUt18dYMVDUx_8Ncy"
  @transcoded_hash "ZCLKqoOhYCsXwwANZyIoaKSPHO8np9ohLD36dtGfjQE"
  @signed_url "https://signed-upload.example.test/upload/#{@upload_id}?X-Amz-Signature=signed-query-canary&x-id=PutObject"
  @cover_bytes <<255, 216, 255, 224, 0, 16, "JFIF", 0, 1, 1, 255, 217>>
  @cover_media_url "https://card-content.aws.fooropa.com/1bErAD2CBDPwN88jdjBO7aVSR1OGL5DOq05fyz6PioCs~/pub/uiM3MMWgQkG_zdd_EYHd93Z2OQSH5Hn069wDGdWANMc"

  setup do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    :ok
  end

  describe "request_upload/3" do
    test "requests an upload URL with the checksum and encoded safe filename" do
      stub_api(fn conn ->
        send(self(), {:request, observe_request(conn)})

        send_json(conn, 200, %{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })
      end)

      assert {:ok, %{upload_id: @upload_id, upload_url: @signed_url}} =
               Client.request_upload(@token, @sha_256, "A safe book.mp3")

      assert_received {:request, observation}
      assert observation.method == "GET"
      assert observation.host == @api_host
      assert observation.path == "/media/transcode/audio/uploadUrl"
      assert observation.query["sha256"] == @sha_256
      assert observation.query["filename"] == "A safe book.mp3"
      assert observation.authorization == "Bearer #{@token}"
      assert observation.accept == "application/json"
    end

    test "uses the real Finch transport for an upload-url request" do
      server = TransportServer.start(self())
      path = "/media/transcode/audio/uploadUrl"
      transport_key = FinchRewriteAdapter.install(server.port, server.cacertfile)

      on_exit(fn ->
        FinchRewriteAdapter.remove(transport_key)
        TransportServer.stop(server)
      end)

      Process.put({Client, :req_test_options},
        adapter: FinchRewriteAdapter,
        finch_private: %{yoto_transport_target: transport_key}
      )

      assert {:ok, %{upload_id: @upload_id, upload_url: @signed_url}} =
               Client.request_upload(@token, @sha_256, "A safe book.mp3")

      assert_received {:yoto_transport_request, "GET", ^path, query, "", headers}
      assert URI.decode_query(query)["sha256"] == @sha_256
      assert URI.decode_query(query)["filename"] == "A safe book.mp3"
      assert {"authorization", "Bearer #{@token}"} in headers
      assert {"accept", "application/json"} in headers
    end

    test "an explicit null upload URL reuses the upload ID without requiring a PUT" do
      stub_api(&send_json(&1, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => nil}}))

      assert {:ok, %{upload_id: @upload_id, upload_url: nil}} =
               Client.request_upload(@token, @sha_256, "book.mp3")
    end

    test "missing and malformed upload envelopes fail closed" do
      bodies = [
        %{},
        %{"upload" => %{}},
        %{"upload" => %{"uploadId" => @upload_id}},
        %{"upload" => %{"uploadId" => "", "uploadUrl" => @signed_url}},
        %{"upload" => %{"uploadId" => "../#{@upload_id}", "uploadUrl" => @signed_url}},
        %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => 42}},
        %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}, "error" => %{}}
      ]

      for body <- bodies do
        stub_api(&send_json(&1, 200, body))

        assert {:error, reason} = Client.request_upload(@token, @sha_256, "book.mp3")
        assert reason in [:invalid_response, :unsafe_upload_url]
      end
    end

    test "unsafe signed destinations are rejected before use" do
      unsafe_urls = [
        String.replace(@signed_url, "https://", "http://"),
        String.replace(@signed_url, "https://", "https://user@"),
        String.replace(@signed_url, ".example.test/", ".example.test:444/"),
        String.replace(@signed_url, "https://signed-upload.example.test", "https://"),
        @signed_url <> "#fragment"
      ]

      for url <- unsafe_urls do
        stub_api(&send_json(&1, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => url}}))

        assert {:error, :unsafe_upload_url} = Client.request_upload(@token, @sha_256, "book.mp3")
      end
    end

    test "redirects are not followed and do not issue a second request" do
      requests = request_counter()

      stub_api(fn conn ->
        count = next_request(requests)

        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.example.test/redir")
        |> send_json(302, %{})
        |> tap(fn _conn -> send(self(), {:redirect_response, count}) end)
      end)

      assert {:error, :upstream_error} = Client.request_upload(@token, @sha_256, "book.mp3")
      assert_received {:redirect_response, 1}
      refute_received {:redirect_response, 2}
    end

    test "client errors, server errors and transport errors use bounded reasons" do
      cases = [
        {&send_json(&1, 403, %{"error" => %{"code" => "denied"}}), :upstream_rejected},
        {&send_json(&1, 500, %{}), :upstream_error},
        {&Req.Test.transport_error(&1, :timeout), :request_failed}
      ]

      for {respond, reason} <- cases do
        stub_api(respond)
        assert {:error, ^reason} = Client.request_upload(@token, @sha_256, "book.mp3")
      end
    end
  end

  describe "put_master/4" do
    test "streams the master bytes with its media type, length and no bearer token" do
      path = temporary_master("0123456789abcdef" |> String.duplicate(1024))
      test = self()

      stub_api(fn conn ->
        {body, conn} = read_all(conn)

        send(
          test,
          {:put_request,
           %{
             method: conn.method,
             host: conn.host,
             path: conn.request_path,
             query_string: conn.query_string,
             content_type: header(conn, "content-type"),
             content_length: header(conn, "content-length"),
             authorization: header(conn, "authorization"),
             body: body
           }}
        )

        Plug.Conn.send_resp(conn, :ok, "")
      end)

      assert :ok = Client.put_master(@signed_url, path, "audio/mpeg", File.stat!(path).size)

      assert_received {:put_request, request}
      assert request.method == "PUT"
      assert request.host == "signed-upload.example.test"
      assert request.path == "/upload/#{@upload_id}"
      assert request.query_string == "X-Amz-Signature=signed-query-canary&x-id=PutObject"
      assert request.content_type == "audio/mpeg"
      assert request.content_length == Integer.to_string(File.stat!(path).size)
      assert request.authorization == nil
      assert request.body == File.read!(path)
    end

    test "streams the master bytes through the real Finch transport" do
      server = TransportServer.start(self())
      signed_uri = URI.parse(@signed_url)
      signed_path = signed_uri.path
      transport_key = FinchRewriteAdapter.install(server.port, server.cacertfile)

      on_exit(fn ->
        FinchRewriteAdapter.remove(transport_key)
        TransportServer.stop(server)
      end)

      Process.put({Client, :req_test_options},
        adapter: FinchRewriteAdapter,
        finch_private: %{yoto_transport_target: transport_key}
      )

      path = temporary_master(String.duplicate("0123456789abcdef", 1024))
      size = File.stat!(path).size

      assert :ok = Client.put_master(@signed_url, path, "audio/mpeg", size)

      assert_received {:yoto_transport_request, "PUT", ^signed_path, query, body, headers}
      assert query == "X-Amz-Signature=signed-query-canary&x-id=PutObject"
      assert body == File.read!(path)
      assert {"content-type", "audio/mpeg"} in headers
      assert {"content-length", Integer.to_string(size)} in headers
      refute Enum.any?(headers, fn {name, _value} -> String.downcase(name) == "authorization" end)
    end

    test "accepts every 2xx response and rejects redirects without following them" do
      path = temporary_master("master bytes")

      stub_api(&Plug.Conn.send_resp(&1, :no_content, ""))
      assert :ok = Client.put_master(@signed_url, path, "audio/mpeg", File.stat!(path).size)

      requests = request_counter()
      test = self()

      stub_api(fn conn ->
        count = next_request(requests)

        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.example.test/upload")
        |> Plug.Conn.send_resp(:temporary_redirect, "")
        |> tap(fn _conn -> send(test, {:put_redirect, count}) end)
      end)

      assert {:error, :upstream_error} =
               Client.put_master(@signed_url, path, "audio/mpeg", File.stat!(path).size)

      assert_received {:put_redirect, 1}
      refute_received {:put_redirect, 2}
    end

    test "rejects unsafe destinations before opening the master" do
      missing = Path.join(System.tmp_dir!(), "sound-shelf-no-such-master")

      for url <- [
            String.replace(@signed_url, "https://", "http://"),
            String.replace(@signed_url, "https://", "https://user@"),
            String.replace(@signed_url, ".example.test/", ".example.test:444/")
          ] do
        assert {:error, :unsafe_upload_url} = Client.put_master(url, missing, "audio/mpeg", 1)
      end
    end

    test "upload rejections and transport failures are bounded" do
      path = temporary_master("master bytes")

      cases = [
        {&Plug.Conn.send_resp(&1, :forbidden, ""), :upload_rejected},
        {&Plug.Conn.send_resp(&1, :internal_server_error, ""), :upstream_error},
        {&Req.Test.transport_error(&1, :closed), :request_failed}
      ]

      for {respond, reason} <- cases do
        stub_api(respond)

        assert {:error, ^reason} =
                 Client.put_master(@signed_url, path, "audio/mpeg", File.stat!(path).size)
      end
    end
  end

  describe "await_transcode/2" do
    test "polls with loudnorm disabled until a complete ready result" do
      install_fake_clock()
      responses = [pending_response(), pending_response(), ready_response()]
      poll_stub(responses)

      assert {:ok, media} = Client.await_transcode(@token, @upload_id)

      assert media == %{
               duration: 59.5,
               fileSize: 1_536_000,
               channels: "stereo",
               format: "aac",
               transcoded_sha256: @transcoded_hash
             }

      for _request_number <- 1..3 do
        assert_received {:transcode_request, request}
        assert request.method == "GET"
        assert request.host == @api_host
        assert request.path == "/media/upload/#{@upload_id}/transcoded"
        assert request.query == %{"loudnorm" => "false"}
        assert request.authorization == "Bearer #{@token}"
      end

      assert_received {:slept, 1_000}
      assert_received {:slept, 2_000}
      refute_received {:slept, 4_000}
    end

    test "waits at least a Retry-After integer and applies the backoff cap" do
      install_fake_clock()

      responses = [
        {429, %{}, [{"retry-after", "5"}]},
        pending_response(),
        pending_response(),
        pending_response(),
        ready_response()
      ]

      poll_stub(responses)

      assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      assert_received {:slept, 5_000}
      assert_received {:slept, 2_000}
      assert_received {:slept, 4_000}
      assert_received {:slept, 8_000}
      refute_received {:slept, 16_000}
    end

    test "parses a Retry-After HTTP date and ignores invalid headers" do
      install_fake_clock()

      responses = [
        {429, %{}, [{"retry-after", "Thu, 01 Jan 1970 00:00:07 GMT"}]},
        {429, %{}, [{"retry-after", "not-a-date"}]},
        ready_response()
      ]

      poll_stub(responses)

      assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      assert_received {:slept, 7_000}
      assert_received {:slept, 2_000}
    end

    test "parses obsolete Retry-After date formats" do
      install_fake_clock()

      now = DateTime.new!(~D[2026-06-02], ~T[00:00:05], "Etc/UTC")
      now_ms = DateTime.to_unix(now, :millisecond)

      headers = [
        "Tuesday, 02-Jun-26 00:00:10 GMT",
        "Tue Jun  2 00:00:10 2026"
      ]

      for header <- headers do
        Process.put({Client, :clock_time}, now_ms)
        poll_stub([{429, %{}, [{"retry-after", header}]}, ready_response()])

        assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
        assert_received {:slept, 5_000}
      end
    end

    test "uses the deliberate two-digit year pivot on both century branches" do
      install_fake_clock()

      cases = [
        {DateTime.new!(~D[2049-06-01], ~T[23:59:55], "Etc/UTC"), "Wednesday, 02-Jun-49 00:00:00 GMT"},
        {DateTime.new!(~D[1950-06-01], ~T[23:59:55], "Etc/UTC"), "Friday, 02-Jun-50 00:00:00 GMT"}
      ]

      for {now, header} <- cases do
        assert {:ok, _media} = await_after_date(now, header)
        assert_received {:slept, 5_000}
      end
    end

    test "accepts an asctime two-digit day with exactly one separator space" do
      install_fake_clock()
      now = DateTime.new!(~D[2076-06-11], ~T[23:59:55], "Etc/UTC")
      header = "Fri Jun 12 00:00:00 2076"

      assert {:ok, _media} = await_after_date(now, header)
      assert_received {:slept, 5_000}
    end

    test "strips only space and tab outer whitespace before parsing" do
      install_fake_clock()
      now = DateTime.new!(~D[2026-06-01], ~T[23:59:55], "Etc/UTC")
      header = "\tTuesday, 02-Jun-26 00:00:00 GMT "

      assert {:ok, _media} = await_after_date(now, header)
      assert_received {:slept, 5_000}
    end

    test "tolerates an inconsistent weekday while keeping the civil date strict" do
      install_fake_clock()
      now = DateTime.new!(~D[2026-06-01], ~T[23:59:55], "Etc/UTC")
      header = "Monday, 02-Jun-26 00:00:00 GMT"

      assert {:ok, _media} = await_after_date(now, header)
      assert_received {:slept, 5_000}
    end

    test "falls back for malformed HTTP-date shapes and impossible civil times" do
      install_fake_clock()
      now = DateTime.new!(~D[2026-06-01], ~T[23:59:55], "Etc/UTC")

      malformed = [
        "Tuesday, 02-Jun-26  00:00:00 GMT",
        "Tuesday, 2-Jun-26 00:00:00 GMT",
        "Tuesday, 02-Jun-2026 00:00:00 GMT",
        "tuesday, 02-Jun-26 00:00:00 GMT",
        "Tuesday, 02-Jun-26 00:00:00 UTC",
        "Tuesday, 02-Jun-26 00:00:00 gmt",
        "Tuesday, +2-Jun-26 00:00:00 GMT",
        "Tuesday, 02-Jun-26 00:00:00 GMT trailing",
        "Tuesday, 30-Feb-26 00:00:00 GMT",
        "Tuesday, 02-Jun-26 24:00:00 GMT",
        "Tue Jun 2 00:00:00 2026",
        "Tue Jun  02 00:00:00 2026",
        "Tue  Jun  2 00:00:00 2026",
        "\u00A0Tuesday, 02-Jun-26 00:00:00 GMT",
        "Tue, 02 Jun 2026 00:00:00 GMT\n",
        "Tuesday, 02-Jun-26 00:00:00 GMT\n",
        "Tue Jun  2 00:00:00 2026\n"
      ]

      for header <- malformed do
        assert {:ok, _media} = await_after_date(now, header)
        assert_received {:slept, 1_000}
      end
    end

    test "maps an HTTP leap second to the following POSIX second" do
      install_fake_clock()
      now = DateTime.new!(~D[2016-12-31], ~T[23:59:55], "Etc/UTC")
      header = "Sat, 31 Dec 2016 23:59:60 GMT"

      assert {:ok, _media} = await_after_date(now, header)
      assert_received {:slept, 5_000}
    end

    test "times out without another call when the server wait cannot fit the deadline" do
      install_fake_clock()
      poll_stub([{429, %{}, [{"retry-after", "1800"}]}, ready_response()])

      assert {:error, :transcode_timeout} = Client.await_transcode(@token, @upload_id)
      assert_received {:transcode_request, _request}
      refute_received {:slept, _milliseconds}
      refute_received {:transcode_request, _request}
    end

    test "does not accept a result returned after the overall deadline" do
      install_fake_clock()

      stub_api(fn conn ->
        send(self(), {:transcode_request, observe_request(conn)})
        advance_fake_clock(1_800_001)
        send_json(conn, 200, ready_response())
      end)

      assert {:error, :transcode_timeout} = Client.await_transcode(@token, @upload_id)
      assert_received {:transcode_request, _request}
      refute_received {:transcode_request, _request}
    end

    test "responses without a transcoded hash keep polling whatever their shape" do
      in_progress_shapes = [
        %{},
        %{"transcode" => nil},
        %{"transcode" => %{}},
        %{"transcode" => %{"unrelated" => true}},
        %{"transcode" => %{"transcodedSha256" => nil, "transcodedInfo" => 42}},
        %{"transcode" => %{"transcodedInfo" => %{"unrelated" => true}}}
      ]

      for body <- in_progress_shapes do
        poll_stub([body, ready_response()])
        assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      end
    end

    test "a present but malformed or invalid completed result fails fast" do
      fatal_bodies = [
        %{"transcode" => %{"transcodedSha256" => 42, "transcodedInfo" => nil}},
        %{"transcode" => %{"transcodedSha256" => "not-a-hash", "transcodedInfo" => nil}},
        %{"transcode" => %{"transcodedSha256" => @transcoded_hash, "transcodedInfo" => 42}}
      ]

      for body <- fatal_bodies do
        poll_stub([body, ready_response()])
        assert {:error, :invalid_response} = Client.await_transcode(@token, @upload_id)
      end
    end

    test "explicit provider errors are rejected without further polling" do
      for body <- [
            %{"error" => %{"code" => "failed"}},
            %{"transcode" => %{"error" => "failed"}}
          ] do
        poll_stub([body])
        assert {:error, :transcode_rejected} = Client.await_transcode(@token, @upload_id)
      end
    end

    test "a completed result whose media information has only unknown keys stays pending" do
      body = %{
        "transcode" => %{
          "transcodedSha256" => @transcoded_hash,
          "transcodedInfo" => %{"unrelated" => true}
        }
      }

      poll_stub([body, ready_response()])
      assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
    end

    test "incomplete but well-formed transcode results keep polling until complete" do
      incomplete = [
        %{"transcodedSha256" => @transcoded_hash},
        %{"transcodedSha256" => @transcoded_hash, "transcodedInfo" => %{}},
        %{"transcodedInfo" => %{"duration" => 59.5}},
        %{
          "transcodedSha256" => @transcoded_hash,
          "transcodedInfo" => %{"duration" => 59.5, "fileSize" => nil}
        }
      ]

      for transcode <- incomplete do
        poll_stub([%{"transcode" => transcode}, ready_response()])
        assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      end
    end

    test "present but invalid partial media information fails immediately" do
      transcode = %{
        "transcodedSha256" => @transcoded_hash,
        "transcodedInfo" => %{"duration" => 0}
      }

      poll_stub([%{"transcode" => transcode}, ready_response()])
      assert {:error, :invalid_response} = Client.await_transcode(@token, @upload_id)
    end

    test "returned media limits and representations are exact" do
      base = ready_response()

      invalid_infos = [
        %{"duration" => 0, "fileSize" => 1, "channels" => 2, "format" => "aac"},
        %{"duration" => 1, "fileSize" => 0, "channels" => 2, "format" => "aac"},
        %{"duration" => 1, "fileSize" => 100_000_001, "channels" => 2, "format" => "aac"},
        %{"duration" => 1, "fileSize" => 1.5, "channels" => 2, "format" => "aac"},
        %{"duration" => 1, "fileSize" => 1, "channels" => 3, "format" => "aac"},
        %{"duration" => 1, "fileSize" => 1, "channels" => 2, "format" => "exe"}
      ]

      for info <- invalid_infos do
        body = put_in(base, ["transcode", "transcodedInfo"], info)
        poll_stub([body])
        assert {:error, :invalid_response} = Client.await_transcode(@token, @upload_id)
      end

      # Exactly one hour and fractional over-hour durations are ordinary
      # positive media values: they pass through unchanged.
      for duration <- [3600, 3600.000001, 3660.5] do
        body = put_in(base, ["transcode", "transcodedInfo", "duration"], duration)
        poll_stub([body])
        assert {:ok, media} = Client.await_transcode(@token, @upload_id)
        assert media.duration == duration
      end

      for {channels, expected} <- [
            {1, "mono"},
            {2, "stereo"},
            {"mono", "mono"},
            {"stereo", "stereo"}
          ] do
        body = put_in(base, ["transcode", "transcodedInfo", "channels"], channels)
        poll_stub([body])
        assert {:ok, media} = Client.await_transcode(@token, @upload_id)
        assert media.channels == expected
      end

      empty_format = put_in(base, ["transcode", "transcodedInfo", "format"], "")
      poll_stub([empty_format])
      assert {:ok, media} = Client.await_transcode(@token, @upload_id)
      assert media.format == ""

      for hash <- [
            "a" |> String.duplicate(64) |> String.downcase(),
            "a" |> String.duplicate(64) |> String.upcase()
          ] do
        body = put_in(base, ["transcode", "transcodedSha256"], hash)
        poll_stub([body])
        assert {:ok, media} = Client.await_transcode(@token, @upload_id)
        assert media.transcoded_sha256 == hash
      end
    end

    test "4xx responses are rejected while 5xx responses remain inside the bounded poll" do
      install_fake_clock()
      poll_stub([{503, %{}, []}, ready_response()])

      assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      assert_received {:slept, 1_000}

      poll_stub([{400, %{}, []}])
      assert {:error, :transcode_rejected} = Client.await_transcode(@token, @upload_id)

      poll_stub([{404, %{}, []}, ready_response()])
      assert {:ok, _media} = Client.await_transcode(@token, @upload_id)
      assert_received {:slept, 1_000}
    end
  end

  describe "create_playlist/2" do
    test "posts one create without a cardId and accepts only a valid returned card id" do
      payload = playlist_payload()

      stub_api(fn conn ->
        {body, conn} = read_all(conn)
        decoded = Jason.decode!(body)

        send(
          self(),
          {:create_request,
           %{
             method: conn.method,
             host: conn.host,
             path: conn.request_path,
             authorization: header(conn, "authorization"),
             content_type: header(conn, "content-type"),
             json: decoded
           }}
        )

        send_json(conn, 200, %{"card" => %{"cardId" => "31yYU"}})
      end)

      assert {:ok, "31yYU"} = Client.create_playlist(@token, payload)

      assert_received {:create_request, request}
      assert request.method == "POST"
      assert request.host == @api_host
      assert request.path == "/content"
      assert request.authorization == "Bearer #{@token}"
      assert request.content_type =~ "application/json"
      assert request.json == payload
      refute Map.has_key?(request.json, "cardId")
    end

    test "invalid returned card IDs and malformed success bodies are ambiguous" do
      bodies = [
        %{},
        %{"card" => %{}},
        %{"card" => %{"cardId" => "TOOLONG"}},
        %{"card" => %{"cardId" => "ab-cd"}},
        %{"card" => %{"cardId" => 12_345}}
      ]

      for body <- bodies do
        stub_api(&send_json(&1, 200, body))
        assert {:error, :ambiguous} = Client.create_playlist(@token, playlist_payload())
      end
    end

    test "5xx, rejection, redirect and timeout are ambiguous and never retried" do
      cases = [
        &send_json(&1, 500, %{}),
        &send_json(&1, 400, %{"error" => %{"code" => "bad-request"}}),
        fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://elsewhere.example.test/content")
          |> Plug.Conn.send_resp(:found, "")
        end,
        &Req.Test.transport_error(&1, :timeout)
      ]

      for respond <- cases do
        requests = request_counter()

        stub_api(fn conn ->
          next_request(requests)
          respond.(conn)
        end)

        assert {:error, :ambiguous} = Client.create_playlist(@token, playlist_payload())
        assert_received {:request_counted, 1}
        refute_received {:request_counted, 2}
      end
    end
  end

  describe "update_playlist/2" do
    test "posts one update carrying the cardId and accepts only a 200" do
      payload = Map.put(playlist_payload(), "cardId", "31yYU")

      stub_api(fn conn ->
        {body, conn} = read_all(conn)
        decoded = Jason.decode!(body)

        send(
          self(),
          {:update_request,
           %{
             method: conn.method,
             host: conn.host,
             path: conn.request_path,
             json: decoded
           }}
        )

        send_json(conn, 200, %{"card" => %{"cardId" => "31yYU"}})
      end)

      assert :ok = Client.update_playlist(@token, payload)

      assert_received {:update_request, request}
      assert request.method == "POST"
      assert request.host == @api_host
      assert request.path == "/content"
      assert request.json["cardId"] == "31yYU"
    end

    test "missing, nil, blank or malformed card IDs are refused before any request" do
      invalid_payloads = [
        playlist_payload(),
        Map.put(playlist_payload(), "cardId", nil),
        Map.put(playlist_payload(), "cardId", ""),
        Map.put(playlist_payload(), "cardId", "AB1"),
        Map.put(playlist_payload(), "cardId", "AB12CD"),
        Map.put(playlist_payload(), "cardId", "ab-cd"),
        Map.put(playlist_payload(), "cardId", 12_345)
      ]

      requests = request_counter()

      stub_api(fn conn ->
        next_request(requests)
        send_json(conn, 200, %{"card" => %{"cardId" => "31yYU"}})
      end)

      for payload <- invalid_payloads do
        assert {:error, :invalid_card_id} = Client.update_playlist(@token, payload)
      end

      # The same endpoint without a cardId creates: none of these may ever
      # leave the process. No request was sent for any of them.
      refute_received {:request_counted, _count}
    end

    test "400, 408, 429, 5xx and transport failure are all ambiguous, never proof of no-apply" do
      cases = [
        &send_json(&1, 400, %{"error" => %{"code" => "bad-request"}}),
        &send_json(&1, 408, %{"error" => %{"code" => "timeout"}}),
        &send_json(&1, 429, %{"error" => %{"code" => "rate-limited"}}),
        &send_json(&1, 500, %{}),
        &Req.Test.transport_error(&1, :timeout)
      ]

      payload = Map.put(playlist_payload(), "cardId", "31yYU")

      for respond <- cases do
        requests = request_counter()

        stub_api(fn conn ->
          next_request(requests)
          respond.(conn)
        end)

        assert {:error, :ambiguous} = Client.update_playlist(@token, payload)
        assert_received {:request_counted, 1}
        refute_received {:request_counted, 2}
      end
    end
  end

  describe "upload_cover/3" do
    test "posts the cover bytes with the saved media type and the exact conversion query" do
      stub_api(fn conn ->
        {body, conn} = read_all(conn)
        observation = observe_request(conn)

        send(
          self(),
          {:cover_request,
           Map.merge(observation, %{
             content_type: header(conn, "content-type"),
             body: body
           })}
        )

        send_json(conn, 200, documented_cover_response())
      end)

      assert {:ok, @cover_media_url} = Client.upload_cover(@token, @cover_bytes, "image/jpeg")

      assert_received {:cover_request, request}
      assert request.method == "POST"
      assert request.host == @api_host
      assert request.path == "/media/coverImage/user/me/upload"
      assert request.query == %{"autoconvert" => "true", "coverType" => "default"}
      assert request.authorization == "Bearer #{@token}"
      assert request.accept == "application/json"
      assert request.content_type == "image/jpeg"
      assert request.body == @cover_bytes
    end

    test "passes the saved PNG media type through unchanged" do
      stub_api(fn conn ->
        {_body, conn} = read_all(conn)
        send(self(), {:cover_content_type, header(conn, "content-type")})
        send_json(conn, 200, documented_cover_response())
      end)

      assert {:ok, @cover_media_url} = Client.upload_cover(@token, @cover_bytes, "image/png")
      assert_received {:cover_content_type, "image/png"}
    end

    test "client errors, server errors and transport errors use bounded reasons" do
      cases = [
        {&send_json(&1, 403, %{"error" => %{"code" => "forbidden"}}), :upstream_rejected},
        {&send_json(&1, 400, %{"error" => %{"code" => "bad-request"}}), :upstream_rejected},
        {&send_json(&1, 500, %{}), :upstream_error},
        {&Req.Test.transport_error(&1, :timeout), :request_failed}
      ]

      for {respond, reason} <- cases do
        stub_api(respond)
        assert {:error, ^reason} = Client.upload_cover(@token, @cover_bytes, "image/jpeg")
      end
    end

    test "malformed success bodies and missing or unusable media URLs fail closed" do
      overlong_url =
        "https://card-content.aws.fooropa.com/pub/" <> String.duplicate("a", 8_192)

      unusable_url_bodies =
        for url <- [
              "/relative/pub/media-id",
              "http://card-content.aws.fooropa.com/pub/media-id",
              "https://user@card-content.aws.fooropa.com/pub/media-id",
              "https:///pub/media-id",
              "https://card-content.aws.fooropa.com/pub/malformed media id",
              overlong_url,
              42,
              nil
            ] do
          %{"coverImage" => %{"mediaId" => "media-id", "mediaUrl" => url}}
        end

      bodies =
        [
          %{},
          %{"coverImage" => nil},
          %{"coverImage" => %{}},
          %{"coverImage" => 42},
          %{"coverImage" => %{"mediaId" => "media-id"}},
          Map.put(documented_cover_response(), "error", %{"code" => "failed"})
        ] ++ unusable_url_bodies

      for body <- bodies do
        stub_api(&send_json(&1, 200, body))

        assert {:error, :invalid_response} =
                 Client.upload_cover(@token, @cover_bytes, "image/jpeg")
      end

      stub_api(&Plug.Conn.send_resp(&1, :ok, "not json"))
      assert {:error, :invalid_response} = Client.upload_cover(@token, @cover_bytes, "image/jpeg")
    end

    test "redirects are not followed and do not issue a second request" do
      requests = request_counter()

      stub_api(fn conn ->
        count = next_request(requests)

        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.example.test/upload")
        |> send_json(302, %{})
        |> tap(fn _conn -> send(self(), {:cover_redirect_response, count}) end)
      end)

      assert {:error, :upstream_error} = Client.upload_cover(@token, @cover_bytes, "image/jpeg")
      assert_received {:cover_redirect_response, 1}
      refute_received {:cover_redirect_response, 2}
    end

    test "a media type outside the backend allowlist is refused without a request" do
      requests = request_counter()

      stub_api(fn conn ->
        next_request(requests)
        send_json(conn, 200, documented_cover_response())
      end)

      for media_type <- ["image/gif", "text/html", "image/jpeg\r\nx-injected: yes"] do
        assert {:error, :invalid_response} =
                 Client.upload_cover(@token, @cover_bytes, media_type)
      end

      refute_received {:request_counted, _count}
    end
  end

  describe "TLS verification of the real transport" do
    test "an untrusted certificate is rejected before any request reaches the server" do
      server = TransportServer.start(self())
      foreign = TransportServer.start(self())
      # Trust only the foreign CA while connecting to the first server: the
      # presented chain cannot verify, however genuine the certificate is.
      transport_key = FinchRewriteAdapter.install(server.port, foreign.cacertfile)

      on_exit(fn ->
        FinchRewriteAdapter.remove(transport_key)
        TransportServer.stop(server)
        TransportServer.stop(foreign)
      end)

      Process.put({Client, :req_test_options},
        adapter: FinchRewriteAdapter,
        finch_private: %{yoto_transport_target: transport_key}
      )

      assert {:error, :request_failed} = Client.request_upload(@token, @sha_256, "book.mp3")

      refute_received {:yoto_transport_request, _, _, _, _, _}
    end

    test "a certificate for a different hostname is rejected before any request reaches the server" do
      server = TransportServer.start(self())
      # The certificate covers only the DNS name localhost and is signed by
      # the pinned CA, so connecting through the loopback address exercises
      # exactly one defect: the presented name is not the requested one.
      transport_key = FinchRewriteAdapter.install(server.port, server.cacertfile, "127.0.0.1")

      on_exit(fn ->
        FinchRewriteAdapter.remove(transport_key)
        TransportServer.stop(server)
      end)

      Process.put({Client, :req_test_options},
        adapter: FinchRewriteAdapter,
        finch_private: %{yoto_transport_target: transport_key}
      )

      assert {:error, :request_failed} = Client.request_upload(@token, @sha_256, "book.mp3")

      refute_received {:yoto_transport_request, _, _, _, _, _}
    end
  end

  describe "privacy" do
    test "signed query and bearer canaries never appear in errors or logs" do
      path = temporary_master("master bytes")

      stub_api(&Req.Test.transport_error(&1, :closed))

      log =
        capture_log(fn ->
          assert {:error, :request_failed} =
                   Client.put_master(@signed_url, path, "audio/mpeg", File.stat!(path).size)
        end)

      refute log =~ "signed-query-canary"
      refute log =~ @token
      refute inspect({:error, :request_failed}) =~ "signed-query-canary"
    end
  end

  describe "list_mine/1" do
    test "reads the owned listing with the bearer token and returns bounded identities" do
      stub_api(fn conn ->
        send(self(), {:request, observe_request(conn)})

        send_json(conn, 200, %{
          "cards" => [
            %{"cardId" => "hyR7v", "title" => "Bedtime Stories"},
            %{"cardId" => "3JJ14", "title" => "SoundShelf playlist"}
          ]
        })
      end)

      assert {:ok, cards} = Client.list_mine(@token)

      assert cards == [
               %{card_id: "hyR7v", title: "Bedtime Stories"},
               %{card_id: "3JJ14", title: "SoundShelf playlist"}
             ]

      assert_received {:request, observation}
      assert observation.method == "GET"
      assert observation.host == @api_host
      assert observation.path == "/content/mine"
      assert observation.authorization == "Bearer #{@token}"
    end

    test "an empty owned listing is a valid empty answer" do
      stub_api(&send_json(&1, 200, %{"cards" => []}))

      assert {:ok, []} = Client.list_mine(@token)
    end

    test "malformed entries, error envelopes and non-list cards fail closed" do
      bodies = [
        %{},
        %{"cards" => %{}},
        %{"cards" => [%{"cardId" => "hyR7v"}]},
        %{"cards" => [%{"cardId" => "not valid!", "title" => "T"}]},
        %{"cards" => [%{"cardId" => "hyR7v", "title" => 42}]},
        %{"cards" => [%{"cardId" => "hyR7v", "title" => "T", "deleted" => true}]},
        %{"cards" => [], "error" => %{"code" => "bad-request"}}
      ]

      for body <- bodies do
        stub_api(&send_json(&1, 200, body))

        assert {:error, :invalid_response} = Client.list_mine(@token)
      end
    end

    test "rejections, server errors and transport failures collapse to safe atoms" do
      stub_api(&send_json(&1, 403, %{"error" => %{}}))
      assert {:error, :upstream_rejected} = Client.list_mine(@token)

      stub_api(&send_json(&1, 500, %{}))
      assert {:error, :upstream_error} = Client.list_mine(@token)

      stub_api(&Req.Test.transport_error(&1, :closed))
      assert {:error, :request_failed} = Client.list_mine(@token)
    end
  end

  describe "get_card/2" do
    test "reads the canonical detail of the asked card" do
      detail = %{
        "card" => %{
          "cardId" => "hyR7v",
          "title" => "Bedtime Stories",
          "content" => %{"chapters" => [], "playbackType" => "linear"},
          "metadata" => %{"media" => %{"duration" => 0, "fileSize" => 0}},
          "userId" => "auth0|owner"
        }
      }

      stub_api(fn conn ->
        send(self(), {:request, observe_request(conn)})
        send_json(conn, 200, detail)
      end)

      assert {:ok, card} = Client.get_card(@token, "hyR7v")
      assert card["cardId"] == "hyR7v"
      assert card["content"]["playbackType"] == "linear"
      assert card["userId"] == "auth0|owner"

      assert_received {:request, observation}
      assert observation.method == "GET"
      assert observation.path == "/content/hyR7v"
      assert observation.authorization == "Bearer #{@token}"
    end

    test "a missing card is not_found and a foreign one is forbidden" do
      stub_api(&send_json(&1, 404, %{"error" => %{"code" => "not-found"}}))
      assert {:error, :not_found} = Client.get_card(@token, "ZZZZ1")

      stub_api(&send_json(&1, 403, %{"error" => %{"message" => "Access to card forbidden."}}))
      assert {:error, :forbidden} = Client.get_card(@token, "37KwQ")
    end

    test "a detail answering a different card fails closed" do
      stub_api(&send_json(&1, 200, %{"card" => %{"cardId" => "3JJ14", "title" => "Other"}}))

      assert {:error, :invalid_response} = Client.get_card(@token, "hyR7v")
    end

    test "error envelopes, malformed bodies and non-map cards fail closed" do
      bodies = [
        %{},
        %{"card" => nil},
        %{"card" => "hyR7v"},
        %{"card" => %{"cardId" => nil}},
        %{"card" => %{"cardId" => "hyR7v"}, "error" => %{"code" => "bad"}}
      ]

      for body <- bodies do
        stub_api(&send_json(&1, 200, body))

        assert {:error, :invalid_response} = Client.get_card(@token, "hyR7v")
      end
    end

    test "other client rejections, server errors and transport failures collapse" do
      stub_api(&send_json(&1, 400, %{}))
      assert {:error, :upstream_rejected} = Client.get_card(@token, "hyR7v")

      stub_api(&send_json(&1, 500, %{}))
      assert {:error, :upstream_error} = Client.get_card(@token, "hyR7v")

      stub_api(&Req.Test.transport_error(&1, :timeout))
      assert {:error, :request_failed} = Client.get_card(@token, "hyR7v")
    end

    test "a malformed target ID never reaches the provider" do
      stub_api(fn conn ->
        send(self(), {:unexpected_request, observe_request(conn)})
        send_json(conn, 200, %{})
      end)

      assert {:error, :invalid_response} = Client.get_card(@token, "not valid!")
      refute_received {:unexpected_request, _observation}
    end
  end

  defp documented_cover_response do
    %{
      "coverImage" => %{
        "mediaId" => "uiM3MMWgQkG_zdd_EYHd93Z2OQSH5Hn069wDGdWANMc",
        "mediaUrl" => @cover_media_url
      }
    }
  end

  defp playlist_payload do
    %{
      "title" => "A book",
      "content" => %{"chapters" => []},
      "metadata" => %{"media" => %{"duration" => 1, "fileSize" => 1}}
    }
  end

  defp pending_response do
    %{"transcode" => %{"transcodedSha256" => nil, "transcodedInfo" => nil}}
  end

  defp ready_response do
    %{
      "transcode" => %{
        "transcodedSha256" => @transcoded_hash,
        "transcodedInfo" => %{
          "duration" => 59.5,
          "fileSize" => 1_536_000,
          "channels" => 2,
          "format" => "aac"
        }
      }
    }
  end

  defp await_after_date(now, header) do
    Process.put({Client, :clock_time}, DateTime.to_unix(now, :millisecond))
    poll_stub([{429, %{}, [{"retry-after", header}]}, ready_response()])
    Client.await_transcode(@token, @upload_id)
  end

  defp poll_stub(responses) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> responses end)

    Req.Test.stub(self(), fn conn ->
      response = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      send(test, {:transcode_request, observe_request(conn)})

      respond_poll(conn, response)
    end)
  end

  defp respond_poll(conn, {status, body, headers}) do
    conn =
      Enum.reduce(headers, conn, fn {name, value}, acc ->
        if String.contains?(value, ["\n", "\r", "\0"]) do
          # Plug rejects control characters in helpers. Install the malformed
          # test value directly so the parser's own rejection is still tested.
          %{acc | resp_headers: [{name, value} | acc.resp_headers]}
        else
          Plug.Conn.put_resp_header(acc, name, value)
        end
      end)

    send_json(conn, status, body)
  end

  defp respond_poll(conn, body), do: send_json(conn, 200, body)

  defp stub_api(plug) do
    Req.Test.stub(self(), plug)
  end

  defp observe_request(conn) do
    conn = Plug.Conn.fetch_query_params(conn)

    %{
      method: conn.method,
      host: conn.host,
      path: conn.request_path,
      query: conn.query_params,
      authorization: header(conn, "authorization"),
      accept: header(conn, "accept")
    }
  end

  defp header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp read_all(conn, body \\ "") do
    case Plug.Conn.read_body(conn, length: 7) do
      {:ok, chunk, conn} -> {body <> chunk, conn}
      {:more, chunk, conn} -> read_all(conn, body <> chunk)
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp temporary_master(bytes) do
    path =
      Path.join(System.tmp_dir!(), "sound-shelf-client-#{System.unique_integer([:positive])}.mp3")

    File.write!(path, bytes)

    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)

    path
  end

  defp request_counter do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    {agent, test}
  end

  defp next_request({agent, test}) do
    count = Agent.get_and_update(agent, fn count -> {count + 1, count + 1} end)
    send(test, {:request_counted, count})
    count
  end

  defp install_fake_clock do
    Process.put({Client, :clock_time}, 0)

    Process.put({Client, :monotonic_ms}, fn ->
      Process.get({Client, :clock_time})
    end)

    Process.put({Client, :system_time_ms}, fn ->
      Process.get({Client, :clock_time})
    end)

    Process.put({Client, :sleep}, fn milliseconds ->
      send(self(), {:slept, milliseconds})
      advance_fake_clock(milliseconds)
      :ok
    end)
  end

  defp advance_fake_clock(milliseconds) do
    Process.put({Client, :clock_time}, Process.get({Client, :clock_time}) + milliseconds)
  end
end
