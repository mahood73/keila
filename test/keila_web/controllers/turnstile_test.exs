defmodule KeilaWeb.TurnstileTest do
  use KeilaWeb.ConnCase, async: false
  alias Keila.Contacts
  alias Keila.Mailings.Message
  alias Keila.Repo
  alias KeilaWeb.Turnstile
  @endpoint KeilaWeb.Endpoint
  @valid %{success: true, action: "signup", hostname: "site.example"}

  setup %{conn: conn} do
    {_, project} = with_login_and_project(conn)
    sender = insert!(:mailings_sender, project_id: project.id, config: %{type: "test"})
    {:ok, form} = Contacts.create_empty_form(project.id)

    {:ok, form} =
      Contacts.update_form(form.id, %{
        sender_id: sender.id,
        settings: %{
          id: form.settings.id,
          captcha_required: false,
          double_opt_in_required: true,
          double_opt_in_url: "https://site.example/pending",
          welcome_enabled: true
        },
        welcome_email: %{type: :markdown, subject: "Welcome", text_body: "Hello"}
      })

    previous = Application.fetch_env(:keila, Turnstile)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:keila, Turnstile)
        {:ok, value} -> Application.put_env(:keila, Turnstile, value)
      end
    end)

    Application.put_env(:keila, Turnstile,
      form_id: form.id,
      site_key: "public",
      secret_key: "server-only",
      hostnames: ["site.example", "hosted.example"],
      request_options: [plug: {Req.Test, __MODULE__}]
    )

    %{
      form: form,
      project: project,
      path: Routes.public_form_path(conn, :show, form.id),
      params: %{"contact" => %{"email" => "reader@example.invalid"}}
    }
  end

  test "only the selected form renders the widget", %{conn: conn, path: path, project: project} do
    html = get(conn, path) |> html_response(200)
    assert html =~ "cf-turnstile"
    assert html =~ ~s(data-action="signup")
    assert html =~ ~s(data-theme="auto")
    refute html =~ "server-only"
    other = insert!(:contacts_form, project_id: project.id, settings: %{captcha_required: false})
    url = Routes.public_form_path(conn, :show, other.id)
    refute get(conn, url) |> html_response(200) =~ "cf-turnstile"
    assert post(conn, url, contact: %{email: "other@example.invalid"}) |> html_response(200)
  end

  test "fails closed before signup", %{conn: conn, path: path, params: params, project: project} do
    for token <- [nil, "", %{}, String.duplicate("a", 2049)] do
      body = if token, do: Map.put(params, "cf-turnstile-response", token), else: params
      assert post(conn, path, body) |> html_response(400) =~ "Please complete the captcha"
    end

    for reply <- [
          &Req.Test.json(&1, %{@valid | success: false}),
          &Req.Test.json(&1, %{@valid | action: "login"}),
          &Req.Test.json(&1, %{@valid | hostname: "other.example"}),
          &Req.Test.json(&1, %{success: true}),
          &Req.Test.transport_error(&1, :timeout),
          &Plug.Conn.send_resp(&1, 200, "invalid"),
          &Plug.Conn.send_resp(&1, 503, Jason.encode!(@valid))
        ] do
      Req.Test.stub(__MODULE__, reply)

      assert post(conn, path, Map.put(params, "cf-turnstile-response", "invalid"))
             |> html_response(400)
    end

    assert post(conn, path, Map.put(params, "h", %{"url" => "spam"})) |> html_response(200)
    assert [] == Contacts.get_project_contacts(project.id)
    assert [] == Repo.all(Contacts.FormParams)
    assert [] == Repo.all(Message)
  end

  test "a timed-out verification cannot block the next signup", %{
    conn: conn,
    path: path,
    params: params
  } do
    # Keep the first HTTP/1 response outstanding until the second request finishes.
    # A mocked transport error cannot reproduce reuse of a timed-out socket.
    parent = self()

    verify = fn request, _ ->
      {:ok, body, _} = Plug.Conn.read_body(request)

      case URI.decode_query(body)["response"] do
        "slow" ->
          send(parent, {:waiting, self()})

          receive do
            :release -> Req.Test.json(request, %{success: false})
          after
            5000 -> Plug.Conn.send_resp(request, 503, "")
          end

        "fresh" ->
          Req.Test.json(request, @valid)
      end
    end

    start_supervised!(Turnstile.finch_spec())

    server =
      start_supervised!({Bandit, plug: verify, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    options = [url: "http://127.0.0.1:#{port}/turnstile/v0/siteverify", receive_timeout: 500]
    config = Application.fetch_env!(:keila, Turnstile)
    Application.put_env(:keila, Turnstile, Keyword.put(config, :request_options, options))

    submit = fn token -> post(conn, path, Map.put(params, "cf-turnstile-response", token)) end
    assert html_response(submit.("slow"), 400) =~ "Please complete the captcha"
    assert_receive {:waiting, worker}

    try do
      assert [] == Repo.all(Contacts.FormParams)
      assert [] == Repo.all(Message)
      assert redirected_to(submit.("fresh")) == "https://site.example/pending"
      assert [_] = Repo.all(Contacts.FormParams)
      assert [_] = Repo.all(Message)
    after
      send(worker, :release)
    end
  end

  test "signup, rejected replay and signed confirmation", %{
    conn: conn,
    path: path,
    params: params,
    form: form
  } do
    Req.Test.stub(__MODULE__, fn request ->
      assert request.request_path == "/turnstile/v0/siteverify"
      {:ok, body, _} = Plug.Conn.read_body(request)
      assert URI.decode_query(body) == %{"secret" => "server-only", "response" => "once"}
      Req.Test.json(request, @valid)
    end)

    body = Map.put(params, "cf-turnstile-response", "once")
    assert post(conn, path, body) |> redirected_to() == "https://site.example/pending"

    Req.Test.stub(
      __MODULE__,
      &Req.Test.json(&1, %{"success" => false, "error-codes" => ["timeout-or-duplicate"]})
    )

    assert post(conn, path, body) |> html_response(400)
    assert [pending] = Repo.all(Contacts.FormParams)
    assert [_] = Repo.all(Message)
    assert [] == Contacts.get_project_contacts(form.project_id)
    hmac = Contacts.double_opt_in_hmac(form.id, pending.id)
    url = Routes.public_form_path(conn, :double_opt_in, form.id, pending.id, hmac)
    assert post(conn, url, %{}) |> html_response(200)
    assert [_] = Contacts.get_project_contacts(form.project_id)
    assert [] == Repo.all(Contacts.FormParams)
    assert [_, _] = Repo.all(Message)
  end
end
