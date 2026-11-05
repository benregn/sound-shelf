defmodule SoundShelfWeb.Api.RequestProtectionTest do
  @moduledoc """
  The early request protection of the extension API.

  The gate runs in the endpoint before the body parsers and the routers. A
  request under `/api` passes only with a configured, exactly trusted origin
  or no origin at all, the `x-sound-shelf-client: extension` header, the
  JSON:API content type on writes and no body on reads. Anything else is
  refused with a native JSON:API error before a parser, a route or a side
  effect can run. The domain declares no JSON:API routes yet, so a passing
  request still reaches the native 404.
  """

  use SoundShelfWeb.ConnCase, async: false

  import PhoenixTest
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Repo
  alias SoundShelfWeb.Api.RequestProtectionTest.Sentinel

  @moduletag :tmp_dir

  @trusted "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  @trusted_two "chrome-extension://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  @hostile "https://hostile.example"
  @json_api "application/vnd.api+json"
  @uuid "00000000-0000-7000-8000-000000000000"

  setup %{tmp_dir: tmp_dir} do
    storage_root = Path.join(tmp_dir, "storage")
    File.mkdir_p!(storage_root)
    storage_root |> Path.join(".sentinel") |> File.write!("the storage is not touched")

    plug_tmp = Path.join(tmp_dir, "plug-tmp")
    File.mkdir_p!(plug_tmp)

    previous_origins = Application.get_env(:sound_shelf, :trusted_extension_origins)
    previous_storage = Application.get_env(:sound_shelf, SoundShelf.Storage)
    previous_plug_tmpdir = System.get_env("PLUG_TMPDIR")

    storage_config = Keyword.put(previous_storage || [], :root, storage_root)
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, SoundShelf.Storage, storage_config)
    System.put_env("PLUG_TMPDIR", plug_tmp)

    on_exit(fn ->
      restore_app_env(:trusted_extension_origins, previous_origins)
      restore_app_env(SoundShelf.Storage, previous_storage)
      restore_system_env("PLUG_TMPDIR", previous_plug_tmpdir)
    end)

    {:ok, storage_root: storage_root, plug_tmp: plug_tmp}
  end

  describe "a simple or unprotected request" do
    test "a urlencoded submission without an origin is forbidden", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers: [{"content-type", "application/x-www-form-urlencoded"}],
          body: "title=not-an-import"
        )

      assert_forbidden(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == []
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a status request without the client header is forbidden", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)
      conn = request(conn, :get, "/api/audiobooks/#{@uuid}")

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a retry without the client header is forbidden", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :patch, "/api/audiobooks/#{@uuid}/retry",
          headers: [{"content-type", @json_api}],
          body: ~s|{"data":{"type":"audiobooks","id":"#{@uuid}","attributes":{}}}|
        )

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a trusted origin without the client header is still forbidden", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: [{"origin", @trusted}, {"content-type", @json_api}],
          body: "{}"
        )

      assert_forbidden(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
    end

    test "a trusted origin with the wrong client header is still forbidden", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: [
            {"origin", @trusted},
            {"x-sound-shelf-client", "website"},
            {"content-type", @json_api}
          ],
          body: "{}"
        )

      assert_forbidden(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
    end
  end

  describe "the origin check" do
    test "a fully protected trusted request reaches the native not-found", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks","attributes":{"title":"x"}}}|
        )

      assert_no_route(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
      assert get_resp_header(conn, "vary") == ["Origin"]
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a fully protected absent-origin request reaches the native not-found", %{conn: conn} do
      for {method, path} <- [
            {:get, "/api/audiobooks/#{@uuid}"},
            {:post, "/api/audiobooks"},
            {:patch, "/api/audiobooks/#{@uuid}/retry"}
          ] do
        headers = [{"x-sound-shelf-client", "extension"}]

        headers =
          if method == :get, do: headers, else: headers ++ [{"content-type", @json_api}]

        conn =
          request(conn, method, path,
            headers: headers,
            body: if(method == :get, do: nil, else: ~s|{"data":{"type":"audiobooks"}}|)
          )

        assert_no_route(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end

    test "a trusted request reaches the native not-found on every future path", %{conn: conn} do
      for {method, path, body} <- [
            {:get, "/api/audiobooks", nil},
            {:get, "/api/audiobooks/#{@uuid}", nil},
            {:post, "/api/audiobooks", ~s|{"data":{"type":"audiobooks","attributes":{}}}|},
            {:patch, "/api/audiobooks/#{@uuid}/retry", ~s|{"data":{"type":"audiobooks"}}|}
          ] do
        headers = [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]
        headers = if body, do: headers ++ [{"content-type", @json_api}], else: headers

        conn = request(conn, method, path, headers: headers, body: body)
        assert_no_route(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
      end
    end

    test "a hostile origin fails even with perfect headers and body", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @hostile, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks","attributes":{}}}|
        )

      assert_forbidden(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == []
    end

    test "origin matching is exact", %{conn: conn} do
      for origin <- [
            "null",
            "",
            " #{@trusted}",
            "#{@trusted} ",
            "#{@trusted}/",
            "x#{@trusted}",
            "#{@trusted}.evil.example",
            "chrome-extension://cccccccccccccccccccccccccccccccc",
            "https://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "chrome-extension://AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
          ] do
        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}",
            headers: [{"origin", origin}, {"x-sound-shelf-client", "extension"}]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end

    test "a duplicated origin header fails", %{conn: conn} do
      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"x-sound-shelf-client", "extension"}],
          extra_req_headers: [{"origin", @trusted}, {"origin", @trusted}]
        )

      assert_forbidden(conn)
      assert get_resp_header(conn, "access-control-allow-origin") == []
    end

    test "several configured trusted origins are each accepted", %{conn: conn} do
      put_trusted([@trusted, @trusted_two])

      for origin <- [@trusted, @trusted_two] do
        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}",
            headers: [{"origin", origin}, {"x-sound-shelf-client", "extension"}]
          )

        assert_no_route(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == [origin]
      end
    end

    test "missing, empty and invalid configuration denies every request", %{conn: conn} do
      for value <- [nil, [], "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 42] do
        put_trusted(value)

        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}",
            headers: [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]
          )

        assert_forbidden(conn)

        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}", headers: [{"x-sound-shelf-client", "extension"}])

        assert_forbidden(conn)

        conn =
          request(conn, :options, "/api/audiobooks",
            headers: [
              {"origin", @trusted},
              {"access-control-request-method", "POST"},
              {"access-control-request-headers", "x-sound-shelf-client, content-type"}
            ]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end

    test "invalid entries in the configured list deny every request", %{conn: conn} do
      for value <- [
            [@hostile],
            ["null"],
            [""],
            ["chrome-extension://AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"],
            [42],
            [@trusted, @hostile]
          ] do
        put_trusted(value)

        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}",
            headers: [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []

        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}", headers: [{"x-sound-shelf-client", "extension"}])

        assert_forbidden(conn)

        conn =
          request(conn, :options, "/api/audiobooks",
            headers: [
              {"origin", @trusted},
              {"access-control-request-method", "POST"},
              {"access-control-request-headers", "x-sound-shelf-client, content-type"}
            ]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end
  end

  describe "the method check" do
    test "methods outside the allowed three are forbidden", %{conn: conn} do
      for method <- [:head, :put, :delete, :options, :trace] do
        headers = [{"x-sound-shelf-client", "extension"}]

        headers =
          if method == :options do
            [
              {"origin", @trusted},
              {"access-control-request-method", "OPTIONS"},
              {"access-control-request-headers", "x-sound-shelf-client"}
            ]
          else
            headers ++ [{"origin", @trusted}]
          end

        conn = request(conn, method, "/api/audiobooks/#{@uuid}", headers: headers)

        # A real HEAD response carries headers only, so the forbidden
        # document is only checked on the other methods.
        if method == :head do
          assert conn.status == 403
          assert conn.resp_body == ""
        else
          assert_forbidden(conn)
        end
      end
    end

    test "a method override attempt gains nothing", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers:
            protected_headers(
              origin: @trusted,
              content_type: "application/x-www-form-urlencoded"
            ),
          body: "_method=DELETE"
        )

      assert_unsupported_media_type(conn)

      # A JSON body is parsed, so Plug.MethodOverride rewrites the method the
      # router sees; the post-override check refuses the verb the gate never
      # approved instead of handing it to the router.
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: ~s|{"_method":"DELETE"}|
        )

      assert_forbidden(conn)

      # The query-string form is never read by Plug.MethodOverride, so the
      # request stays a protected POST and reaches the native not-found.
      conn =
        request(conn, :post, "/api/audiobooks?_method=DELETE",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks"}}|
        )

      assert_no_route(conn)
    end
  end

  describe "the client header check" do
    test "a missing, wrong, empty or doubled client header is forbidden", %{conn: conn} do
      for headers <- [
            [],
            [{"x-sound-shelf-client", "website"}],
            [{"x-sound-shelf-client", "Extension"}],
            [{"x-sound-shelf-client", ""}],
            [{"x-sound-shelf-client", "extension,extension"}],
            [{"x-sound-shelf-client", " extension"}]
          ] do
        conn =
          request(conn, :get, "/api/audiobooks/#{@uuid}", headers: [{"origin", @trusted}] ++ headers)

        assert_forbidden(conn)
      end

      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"origin", @trusted}],
          extra_req_headers: [
            {"x-sound-shelf-client", "extension"},
            {"x-sound-shelf-client", "extension"}
          ]
        )

      assert_forbidden(conn)
    end
  end

  describe "the content type check" do
    test "writes without the JSON:API content type are refused", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      for content_type <- [
            nil,
            "application/json",
            "text/plain",
            "application/x-www-form-urlencoded",
            "multipart/form-data; boundary=plug_test",
            "application/vnd.api+json; charset=utf-8",
            "application/vnd.api+json; ext=bulk",
            "application/vnd.api+json;",
            "application/vnd.api+json; charset",
            "application/vnd.api+json; charset=",
            "application/vnd.api+json ;",
            "x y"
          ] do
        for method <- [:post, :patch] do
          path =
            if method == :post do
              "/api/audiobooks"
            else
              "/api/audiobooks/#{@uuid}/retry"
            end

          headers = [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]

          headers =
            if content_type, do: headers ++ [{"content-type", content_type}], else: headers

          before = snapshot(storage_root, plug_tmp)
          conn = request(conn, method, path, headers: headers, body: content_type && "{}")
          assert_unsupported_media_type(conn)
          assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
          assert snapshot(storage_root, plug_tmp) == before
        end
      end
    end

    test "a duplicated content type header is refused", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}],
          extra_req_headers: [
            {"content-type", @json_api},
            {"content-type", @json_api}
          ],
          body: "{}"
        )

      assert_unsupported_media_type(conn)
    end

    test "the JSON:API media type token is case-insensitive", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers:
            protected_headers(
              origin: @trusted,
              content_type: "Application/VND.API+JSON"
            ),
          body: ~s|{"data":{"type":"audiobooks","attributes":{}}}|
        )

      assert_no_route(conn)
    end

    test "an empty body still needs the content type", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks", headers: [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}])

      assert_unsupported_media_type(conn)
    end

    test "a status request needs no content type but no body", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"x-sound-shelf-client", "extension"}, {"content-length", "3"}]
        )

      assert_forbidden(conn)

      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"x-sound-shelf-client", "extension"}, {"transfer-encoding", "chunked"}]
        )

      assert_forbidden(conn)

      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"x-sound-shelf-client", "extension"}, {"content-type", "text/plain"}]
        )

      assert_unsupported_media_type(conn)

      conn =
        request(conn, :get, "/api/audiobooks/#{@uuid}",
          headers: [{"x-sound-shelf-client", "extension"}, {"content-type", @json_api}]
        )

      assert_no_route(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a status read carrying bytes without framing headers (HTTP/2 DATA) is refused", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      # Bandit's HTTP/2 framing carries a body with neither Content-Length nor
      # Transfer-Encoding. The test adapter frames a binary body the same way,
      # so dispatch's content-type guard cannot express it.
      for headers <- [
            [{"x-sound-shelf-client", "extension"}],
            [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]
          ] do
        conn =
          conn
          |> recycle()
          |> put_headers(headers)
          |> Plug.Adapters.Test.Conn.conn(:get, "/api/audiobooks/#{@uuid}", "bytes")
          |> @endpoint.call(@endpoint.init([]))

        assert_forbidden(conn)
      end

      assert snapshot(storage_root, plug_tmp) == before
    end
  end

  describe "a preflight" do
    test "a trusted valid preflight gets the exact allow response", %{conn: conn} do
      for {method, allow_headers} <- [
            {"GET", "x-sound-shelf-client, accept"},
            {"POST", "x-sound-shelf-client, content-type, accept"},
            {"PATCH", "x-sound-shelf-client, content-type, accept"}
          ] do
        requested =
          if method == "GET",
            do: "x-sound-shelf-client",
            else: "x-sound-shelf-client, content-type"

        conn =
          request(conn, :options, "/api/audiobooks",
            headers: [
              {"origin", @trusted},
              {"access-control-request-method", method},
              {"access-control-request-headers", requested}
            ]
          )

        assert conn.status == 204
        assert conn.resp_body == ""
        assert conn.halted
        assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
        assert get_resp_header(conn, "access-control-allow-methods") == [method]
        assert get_resp_header(conn, "access-control-allow-headers") == [allow_headers]

        assert get_resp_header(conn, "vary") == [
                 "Origin, Access-Control-Request-Method, Access-Control-Request-Headers"
               ]

        assert get_resp_header(conn, "access-control-allow-credentials") == []
        assert get_resp_header(conn, "access-control-max-age") == []
      end
    end

    test "requested header names are trimmed, case-insensitive and accept is optional", %{
      conn: conn
    } do
      conn =
        request(conn, :options, "/api/audiobooks",
          headers: [
            {"origin", @trusted},
            {"access-control-request-method", "POST"},
            {"access-control-request-headers", " X-Sound-Shelf-Client ,CONTENT-TYPE, Accept "}
          ]
        )

      assert conn.status == 204
      assert get_resp_header(conn, "access-control-allow-methods") == ["POST"]
    end

    test "hostile, absent and null origins are refused", %{conn: conn} do
      for origin_headers <- [
            [{"origin", @hostile}],
            [{"origin", "null"}],
            [{"origin", ""}],
            [],
            [{"origin", @trusted}, {"origin", @hostile}]
          ] do
        conn =
          request(conn, :options, "/api/audiobooks",
            extra_req_headers:
              origin_headers ++
                [
                  {"access-control-request-method", "POST"},
                  {"access-control-request-headers", "x-sound-shelf-client, content-type"}
                ]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end

    test "missing, doubled and unexpected request methods are refused", %{conn: conn} do
      for method_headers <- [
            [],
            [{"access-control-request-method", "POST, GET"}],
            [{"access-control-request-method", "DELETE"}],
            [{"access-control-request-method", "OPTIONS"}],
            [{"access-control-request-method", "HEAD"}],
            [{"access-control-request-method", "post"}],
            [{"access-control-request-method", "POST"}, {"access-control-request-method", "GET"}]
          ] do
        conn =
          request(conn, :options, "/api/audiobooks",
            extra_req_headers:
              [{"origin", @trusted}] ++
                method_headers ++
                [{"access-control-request-headers", "x-sound-shelf-client, content-type"}]
          )

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end

    test "missing, empty, unknown and write-incomplete request headers are refused", %{
      conn: conn
    } do
      for {method, requested} <- [
            {"POST", nil},
            {"POST", ""},
            {"POST", "x-sound-shelf-client"},
            {"POST", "x-sound-shelf-client, content-type, authorization"},
            {"POST", "x-sound-shelf-client, content-type, cookie"},
            {"POST", "x-sound-shelf-client, , content-type"},
            {"POST", "content-type, *"},
            {"POST", "x-sound-shelf-client, content-type,"},
            {"GET", "x-sound-shelf-client, content-type"},
            {"GET", "accept"},
            {"GET", "x-sound-shelf-client, authorization"},
            {"PATCH", "x-sound-shelf-client"}
          ] do
        headers = [
          {"origin", @trusted},
          {"access-control-request-method", method}
        ]

        headers =
          if requested == nil do
            headers
          else
            headers ++ [{"access-control-request-headers", requested}]
          end

        conn = request(conn, :options, "/api/audiobooks", headers: headers)

        assert_forbidden(conn)
        assert get_resp_header(conn, "access-control-allow-origin") == []
      end
    end
  end

  describe "the parser order" do
    test "a hostile malformed body is forbidden before it is parsed", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @hostile, content_type: @json_api),
          body: "{invalid"
        )

      assert_forbidden(conn)
    end

    test "a protected malformed body of the wrong type is refused", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: "application/json"),
          body: "not json"
        )

      assert_unsupported_media_type(conn)
    end

    test "a protected malformed JSON body gets the native invalid-json error", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: "{invalid"
        )

      error = assert_json_api_error(conn, 400)

      assert error == %{
               "status" => "400",
               "code" => "invalid_json",
               "title" => "InvalidJson",
               "detail" => "The request body must be valid JSON.",
               "meta" => %{}
             }

      assert get_resp_header(conn, "access-control-allow-origin") == [@trusted]
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a hostile multipart is refused before a temporary file can exist", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers:
            protected_headers(
              origin: @hostile,
              content_type: "multipart/form-data; boundary=hostile"
            ),
          body: ~s|--hostile\r\ncontent-disposition: form-data; name="f"; filename="f"\r\n\r\nx\r\n--hostile--\r\n|
        )

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a protected multipart is refused before a temporary file can exist", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers:
            protected_headers(
              origin: @trusted,
              content_type: "multipart/form-data; boundary=hostile"
            ),
          body: ~s|--hostile\r\ncontent-disposition: form-data; name="f"; filename="f"\r\n\r\nx\r\n--hostile--\r\n|
        )

      assert_unsupported_media_type(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a protected valid JSON body reaches the native not-found", %{conn: conn} do
      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks","attributes":{"title":"The Long Book","author":"A. Writer"}}}|
        )

      assert_no_route(conn)

      assert conn.body_params == %{
               "data" => %{
                 "type" => "audiobooks",
                 "attributes" => %{"title" => "The Long Book", "author" => "A. Writer"}
               }
             }
    end
  end

  describe "the api scoping" do
    test "every unrecognized api path reaches the native not-found", %{conn: conn} do
      for path <- ["/api", "/api/", "/api/anything", "/api/audiobooks/#{@uuid}/edit"] do
        conn =
          request(conn, :get, path, headers: [{"x-sound-shelf-client", "extension"}, {"origin", @trusted}])

        assert_no_route(conn)
      end
    end

    test "no business route is enabled", %{conn: conn} do
      assert SoundShelfWeb.JsonApiRouter.formatted_routes([]) == []
      assert AshJsonApi.Domain.Info.routes(Library) == []
      assert AshJsonApi.Resource.Info.routes(Audiobook) == []

      for {method, path} <- [
            {:get, "/api/audiobooks"},
            {:post, "/api/audiobooks"},
            {:get, "/api/audiobooks/#{@uuid}"},
            {:patch, "/api/audiobooks/#{@uuid}/retry"},
            {:get, "/api/audiobooks/#{@uuid}/download"}
          ] do
        headers = [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}]

        headers =
          if method in [:post, :patch] do
            headers ++ [{"content-type", @json_api}]
          else
            headers
          end

        body = if method in [:post, :patch], do: ~s|{"data":{"type":"audiobooks"}}|, else: nil

        conn = request(conn, method, path, headers: headers, body: body)
        assert_no_route(conn)

        document = Jason.decode!(conn.resp_body)
        refute Map.has_key?(document, "data")
      end
    end

    test "lookalike paths are not api paths", %{conn: conn} do
      conn = request(conn, :get, "/apix")
      assert conn.status == 404
      refute conn.resp_body =~ ~s|"jsonapi"|

      conn = request(conn, :get, "/apix/audiobooks", headers: [{"origin", @hostile}])
      assert conn.status == 404
      refute conn.resp_body =~ ~s|"jsonapi"|
    end
  end

  describe "the encoded prefix" do
    test "a hostile urlencoded submission to an encoded api prefix is refused before the decoded route",
         %{
           conn: conn,
           storage_root: storage_root,
           plug_tmp: plug_tmp
         } do
      for path <- ["/%61pi/audiobooks", "/%61%70%69/audiobooks"] do
        before = snapshot(storage_root, plug_tmp)

        conn =
          request(conn, :post, path,
            headers: [{"content-type", "application/x-www-form-urlencoded"}],
            body: "title=x"
          )

        assert_forbidden(conn)
        assert snapshot(storage_root, plug_tmp) == before
      end
    end

    test "a hostile multipart to an encoded api prefix is refused before a temporary file can exist",
         %{
           conn: conn,
           storage_root: storage_root,
           plug_tmp: plug_tmp
         } do
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/%61pi/audiobooks",
          headers:
            protected_headers(
              origin: @hostile,
              content_type: "multipart/form-data; boundary=hostile"
            ),
          body: ~s|--hostile\r\ncontent-disposition: form-data; name="f"; filename="f"\r\n\r\nx\r\n--hostile--\r\n|
        )

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a missing configuration denies an encoded api prefix too", %{conn: conn} do
      put_trusted(nil)

      conn =
        request(conn, :get, "/%61pi/audiobooks", headers: [{"x-sound-shelf-client", "extension"}])

      assert_forbidden(conn)
    end

    test "a protected request on an encoded api prefix is gated and then routed", %{conn: conn} do
      conn =
        request(conn, :get, "/%61pi/audiobooks", headers: [{"origin", @trusted}, {"x-sound-shelf-client", "extension"}])

      assert_no_route(conn)
    end

    test "a protected malformed body on an encoded api prefix gets the narrowed bad-request", %{
      conn: conn
    } do
      conn =
        request(conn, :post, "/%61pi/audiobooks",
          headers: protected_headers(origin: @trusted, content_type: @json_api),
          body: "{invalid"
        )

      error = assert_json_api_error(conn, 400)
      assert error["code"] == "invalid_json"
    end

    test "an encoded slash decodes inside one segment, so it stays outside the api boundary and cannot bypass",
         %{conn: conn} do
      conn =
        request(conn, :get, "/%61pi%2Faudiobooks",
          headers: [{"origin", @hostile}, {"x-sound-shelf-client", "extension"}]
        )

      assert conn.status == 404
      refute conn.resp_body =~ ~s|"jsonapi"|
    end
  end

  describe "no side effects" do
    test "a rejected retry changes nothing for a seeded failed audiobook", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      audiobook = generate(hls_audiobook())

      {:ok, failed} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

      assert failed.state == :failed
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :patch, "/api/audiobooks/#{failed.id}/retry",
          headers: protected_headers(origin: @hostile, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks","id":"#{failed.id}","attributes":{}}}|
        )

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end

    test "a rejected submission stores and queues nothing", %{
      conn: conn,
      storage_root: storage_root,
      plug_tmp: plug_tmp
    } do
      assert Repo.all(Audiobook) == []
      assert Repo.all(Oban.Job) == []
      before = snapshot(storage_root, plug_tmp)

      conn =
        request(conn, :post, "/api/audiobooks",
          headers: protected_headers(origin: @hostile, content_type: @json_api),
          body: ~s|{"data":{"type":"audiobooks","attributes":{"title":"x","author":"y"}}}|
        )

      assert_forbidden(conn)
      assert snapshot(storage_root, plug_tmp) == before
    end
  end

  describe "the downstream boundary" do
    test "a rejected request or preflight never reaches a downstream plug" do
      :post
      |> Plug.Test.conn("/api/audiobooks", "title=x")
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Sentinel.call([])
      |> assert_forbidden()

      refute_received :downstream_called

      :options
      |> Plug.Test.conn("/api/audiobooks")
      |> put_req_header("origin", @trusted)
      |> put_req_header("access-control-request-method", "POST")
      |> put_req_header("access-control-request-headers", "x-sound-shelf-client, content-type")
      |> Sentinel.call([])
      |> then(fn conn ->
        assert conn.status == 204
        conn
      end)

      refute_received :downstream_called
    end

    test "a valid protected request reaches a downstream plug" do
      conn =
        :get
        |> Plug.Test.conn("/api/audiobooks/#{@uuid}")
        |> put_req_header("x-sound-shelf-client", "extension")
        |> Sentinel.call([])

      assert_received :downstream_called
      assert conn.status == 200
    end
  end

  describe "the browser interface" do
    test "the import page keeps working without extension configuration", %{conn: conn} do
      put_trusted(nil)

      conn
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/imports/new")
      |> assert_has("h1", text: "New import")
    end

    test "browser and health paths keep their headers without the api gate", %{conn: conn} do
      put_trusted(nil)

      conn = get(conn, ~p"/imports/new")
      assert conn.status == 200
      assert conn.resp_body =~ ~s|name="csrf-token"|
      assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "frame-ancestors"
      assert get_resp_header(conn, "access-control-allow-origin") == []

      conn = get(conn, ~p"/health")
      assert conn.status == 200
    end
  end

  # --- helpers ---

  defp request(conn, method, path, opts \\ []) do
    conn
    |> recycle()
    |> put_headers(Keyword.get(opts, :headers, []))
    |> prepend_headers(Keyword.get(opts, :extra_req_headers, []))
    |> dispatch(@endpoint, method, path, Keyword.get(opts, :body))
  end

  defp put_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
  end

  # Duplicated headers need the raw list: put_req_header replaces earlier
  # values, so it cannot send two origins.
  defp prepend_headers(conn, headers) do
    %{conn | req_headers: headers ++ conn.req_headers}
  end

  defp protected_headers(opts) do
    [{"origin", Keyword.fetch!(opts, :origin)}, {"x-sound-shelf-client", "extension"}] ++
      case Keyword.fetch(opts, :content_type) do
        {:ok, content_type} -> [{"content-type", content_type}]
        :error -> []
      end
  end

  defp put_trusted(value) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, :trusted_extension_origins, value)
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:sound_shelf, key)

  defp restore_app_env(key, value) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, key, value)
  end

  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  # The records, the queue and both directory trees of a moment in time. The
  # tree stores contents, so a changed sentinel file is caught, not only an
  # added file.
  defp snapshot(storage_root, plug_tmp) do
    %{
      audiobooks: Repo.all(Audiobook),
      jobs: Repo.all(Oban.Job),
      storage: tree(storage_root),
      uploads: tree(plug_tmp)
    }
  end

  defp tree(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Map.new(fn path ->
      relative = Path.relative_to(path, root)
      if File.dir?(path), do: {relative, :dir}, else: {relative, {:file, File.read!(path)}}
    end)
  end

  defp assert_json_api_error(conn, status) do
    assert conn.status == status
    assert conn.halted
    assert [content_type] = get_resp_header(conn, "content-type")
    assert String.starts_with?(content_type, "application/vnd.api+json")

    %{"errors" => [error], "jsonapi" => %{"version" => "1.0"}} = Jason.decode!(conn.resp_body)
    error
  end

  defp assert_forbidden(conn) do
    error = assert_json_api_error(conn, 403)

    assert error == %{
             "status" => "403",
             "code" => "request_protection_failed",
             "title" => "RequestProtectionFailed",
             "detail" => "This API request is not permitted.",
             "meta" => %{}
           }
  end

  defp assert_unsupported_media_type(conn) do
    error = assert_json_api_error(conn, 415)

    assert error == %{
             "status" => "415",
             "code" => "unsupported_media_type",
             "title" => "UnsupportedMediaType",
             "detail" => "Use Content-Type: application/vnd.api+json without parameters.",
             "meta" => %{}
           }
  end

  defp assert_no_route(conn) do
    error = assert_json_api_error(conn, 404)
    assert error["status"] == "404"
    assert error["code"] == "no_route_found"
    assert error["title"] == "NoRouteFound"
  end
end

defmodule SoundShelfWeb.Api.RequestProtectionTest.Sentinel do
  use Plug.Builder

  plug :protect
  plug :sentinel

  defp protect(conn, _opts) do
    SoundShelfWeb.Plugs.ExtensionRequestProtection.call(conn, [])
  end

  defp sentinel(conn, _opts) do
    send(self(), :downstream_called)
    send_resp(conn, :ok, "ok")
  end
end
