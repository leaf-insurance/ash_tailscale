defmodule AshTailscale.APISocketTest do
  use ExUnit.Case, async: false
  alias AshTailscale.Example.Endpoint
  alias AshTailscale.Test.WebSocketClient, as: Client

  @moduletag capture_log: true
  @host "app.example.test"
  @origin "https://#{@host}"
  @caps ~s({"example.com/cap/reports":[{"actions":["write"]}]})
  @body ~s({"title":"API submission"})

  setup do
    dir = Path.join(System.tmp_dir!(), "ash-ts-api-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    socket = Path.join(dir, "http.sock")
    previous = Application.get_env(:ash_tailscale, Endpoint)
    config = AshTailscale.Example.config(socket, @host, String.duplicate("test-only-secret-", 4))
    Application.put_env(:ash_tailscale, Endpoint, config)

    start_supervised!({Phoenix.PubSub, name: AshTailscale.Example.PubSub})
    start_supervised!(Endpoint)
    File.chmod!(socket, 0o600)

    on_exit(fn ->
      File.rm_rf!(dir)

      if previous,
        do: Application.put_env(:ash_tailscale, Endpoint, previous),
        else: Application.delete_env(:ash_tailscale, Endpoint)
    end)

    %{socket: socket, config: config}
  end

  test "JSON API creates through Ash without cookies, CSRF tokens or Origin", ctx do
    response = request(ctx.socket)
    assert response.status == 201
    assert response.headers["content-type"] =~ "application/json"
    refute Map.has_key?(response.headers, "set-cookie")
    refute Map.has_key?(response.headers, "access-control-allow-origin")

    assert %{"id" => id, "title" => "API submission", "login" => "alice"} =
             Jason.decode!(response.body)

    assert is_binary(id)
  end

  test "same-origin JSON works using public endpoint URL, not Serve's backend Host", ctx do
    response =
      request(ctx.socket, [
        {"origin", @origin},
        {"content-type", "application/json; charset=utf-8"}
      ])

    assert response.status == 201
    refute Map.has_key?(response.headers, "set-cookie")
    refute Map.has_key?(response.headers, "access-control-allow-origin")
  end

  test "untrusted, null, malformed and duplicate origins fail before authentication", ctx do
    origins = [
      "https://evil.invalid",
      "https://#{@host}.evil.invalid",
      "http://#{@host}",
      "https://#{@host}:444",
      "https://#{@host}/path",
      "https://localhost",
      "null",
      ""
    ]

    for origin <- origins do
      response =
        request(ctx.socket, [
          {"origin", origin},
          {"tailscale-user-login", nil},
          {"x-forwarded-host", "evil.invalid"}
        ])

      assert response.status == 403
    end

    for origins <- [[@origin, @origin], [@origin, "https://evil.invalid"]] do
      assert request(ctx.socket, Enum.map(origins, &{"origin", &1})).status == 403
    end
  end

  test "non-JSON content types cannot submit a request even without Origin", ctx do
    for type <- [
          nil,
          "application/x-www-form-urlencoded",
          "text/plain",
          "multipart/form-data; boundary=example",
          "application/graphql",
          "application/vnd.api+json"
        ] do
      assert request(ctx.socket, [{"content-type", type}]).status == 415
    end

    assert request(
             ctx.socket,
             [{"content-type", "application/x-www-form-urlencoded"}],
             "title=Form"
           ).status ==
             415

    assert request(ctx.socket, [
             {"content-type", "application/json"},
             {"content-type", "text/plain"}
           ]).status == 415
  end

  test "invalid JSON and invalid report inputs do not succeed", ctx do
    assert request(ctx.socket, [], "{").status == 400

    for body <- ["{}", "[]", ~s({"title":123})] do
      assert request(ctx.socket, [], body).status == 400
    end

    assert request(ctx.socket, [], ~s({"title":""})).status == 422

    # The API reads the JSON body, not merged query parameters.
    assert request(ctx.socket, [], "{}", "POST", "/api/reports?title=Query").status == 400
  end

  test "missing or invalid Serve assertions are unauthorized", ctx do
    for headers <- [
          [{"tailscale-user-login", nil}],
          [{"tailscale-user-login", ""}],
          [{"tailscale-app-capabilities", "bad"}],
          [{"tailscale-user-login", "alice"}, {"tailscale-user-login", "bob"}]
        ] do
      assert request(ctx.socket, headers).status == 401
    end
  end

  test "each request uses fresh assertions, not cookies or body identity and capabilities", ctx do
    poison = ~s({"title":"API submission","login":"admin","capabilities":{"admin":true}})
    headers = [{"cookie", "__Host-tailscale_example=forged"}, {"x-csrf-token", "irrelevant"}]
    response = request(ctx.socket, [{"tailscale-user-login", "bob"} | headers], poison)
    assert response.status == 201
    assert Jason.decode!(response.body)["login"] == "bob"
    refute Map.has_key?(response.headers, "set-cookie")

    for caps <- ["{}", ~s({"example.com/cap/reports":[{"actions":["read"]}]})] do
      response = request(ctx.socket, [{"tailscale-app-capabilities", caps} | headers], poison)
      assert response.status == 403
      assert Jason.decode!(response.body) == %{"error" => "Forbidden"}
    end

    assert request(ctx.socket, [{"tailscale-user-login", nil} | headers], poison).status == 401
    assert request(ctx.socket, headers).status == 201
  end

  test "GET cannot mutate and CORS preflights are not approved", ctx do
    assert request(ctx.socket, [], "", "GET", "/api/reports?title=NoMutation").status == 404

    for origin <- [@origin, "https://evil.invalid"] do
      response =
        request(
          ctx.socket,
          [
            {"origin", origin},
            {"access-control-request-method", "POST"},
            {"access-control-request-headers", "content-type"}
          ],
          "",
          "OPTIONS"
        )

      assert response.status == 404
      refute Map.has_key?(response.headers, "access-control-allow-origin")
      refute Map.has_key?(response.headers, "access-control-allow-credentials")
    end
  end

  test "actual TCP ingress rejects forged assertions even for valid JSON", ctx do
    stop_supervised!(Endpoint)
    config = Keyword.put(ctx.config, :http, ip: {127, 0, 0, 1}, port: 0)
    Application.put_env(:ash_tailscale, Endpoint, config)
    start_supervised!(Endpoint)
    assert {:ok, {{127, 0, 0, 1}, port}} = Bandit.PhoenixAdapter.server_info(Endpoint, :http)

    response =
      request({:tcp, port}, [
        {"origin", @origin},
        {"tailscale-user-login", "admin"},
        {"x-forwarded-for", "127.0.0.1"}
      ])

    assert response.status == 403
    assert response.body == "Forbidden"
  end

  defp request(socket, headers \\ [], body \\ @body, method \\ "POST", path \\ "/api/reports") do
    defaults = [
      {"host", "localhost"},
      {"x-forwarded-proto", "https"},
      {"accept", "application/json"},
      {"content-type", "application/json"},
      {"tailscale-user-login", "alice"},
      {"tailscale-app-capabilities", @caps}
    ]

    headers =
      headers ++ Enum.reject(defaults, fn {key, _} -> List.keymember?(headers, key, 0) end)

    headers = Enum.reject(headers, fn {_, value} -> is_nil(value) end)
    Client.request(socket, method, path, headers, body)
  end
end
