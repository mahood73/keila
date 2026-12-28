defmodule KeilaWeb.PutLocalePlugTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias KeilaWeb.PutLocalePlug

  setup do
    conn = conn(:get, "/") |> fetch_query_params() |> init_test_session(%{})
    {:ok, conn: conn}
  end

  test "absent, empty or malformed preferences leave the default unchanged", %{conn: conn} do
    default = Gettext.get_locale()
    PutLocalePlug.call(conn, [])
    assert Gettext.get_locale() == default

    for header <- ["", ", ,", "en;q=0.9;q=0.8", "de;q=bad, fr;q=", ";q=1", "de;q=0"] do
      PutLocalePlug.call(put_req_header(conn, "accept-language", header), [])
      assert Gettext.get_locale() == default
    end
  end

  test "skips malformed entries without dropping valid alternatives", %{conn: conn} do
    for weight <- ["0.9;q=0.8", "0.8junk", "", "bad", "-1", "1.1", "0.9999", "1e3"] do
      Gettext.put_locale("en")
      header = ", de;q=#{weight}, , fr;q=0.2"
      PutLocalePlug.call(put_req_header(conn, "accept-language", header), [])
      assert Gettext.get_locale() == "fr", header
    end
  end

  test "orders supported languages by weight, then header order", %{conn: conn} do
    for {header, expected} <- [
          {"de;q=0.001, es;Q=1.000", "es"},
          {"xx, en;q=0.1, pt-BR;q=0.95, fr;q=0.8", "pt_BR"},
          {"en;q=0.9, de, fr;q=1", "de"},
          {"en;q=0.8, fr; q=0.9, de;q=0.9", "fr"}
        ] do
      PutLocalePlug.call(put_req_header(conn, "accept-language", header), [])
      assert Gettext.get_locale() == expected
    end
  end

  test "user, query and session retain precedence over the header", %{conn: conn} do
    conn =
      conn
      |> put_session(:locale, "de")
      |> put_req_header("accept-language", "en;q=0.9;q=0.8, fr")

    PutLocalePlug.call(conn, [])
    assert Gettext.get_locale() == "de"

    conn = PutLocalePlug.call(%{conn | query_params: %{"lang" => "es"}}, [])
    assert Gettext.get_locale() == "es"
    assert get_session(conn, :locale) == "es"

    PutLocalePlug.call(assign(conn, :current_user, %Keila.Auth.User{locale: "it"}), [])
    assert Gettext.get_locale() == "it"
  end
end
