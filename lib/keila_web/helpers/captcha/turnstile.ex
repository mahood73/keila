defmodule KeilaWeb.Turnstile do
  @moduledoc """
  Optional override for one public form, independent of the authentication CAPTCHA.
  Match the resolved form, never an ID supplied in the request body.
  """
  use PhoenixHTMLHelpers

  @url "https://challenges.cloudflare.com/turnstile/v0/siteverify"
  @action "signup"

  def finch_spec do
    # After a receive timeout a late HTTP/1 response can still arrive on the socket.
    # Use a fresh connection per verification without changing other Req clients.
    pool = [conn_max_idle_time: 0, conn_opts: [transport_opts: [timeout: 3000]]]
    {Finch, name: __MODULE__.Finch, pools: %{default: pool}}
  end

  def enabled?(%{id: id}) when is_binary(id), do: config()[:form_id] == id
  def enabled?(_), do: false

  def tag do
    [
      content_tag(:div, nil,
        class: "cf-turnstile",
        data_sitekey: config()[:site_key],
        data_action: @action,
        data_theme: "auto",
        data_size: "compact"
      ),
      content_tag(:script, nil,
        src: "https://challenges.cloudflare.com/turnstile/v0/api.js",
        async: true,
        defer: true
      )
    ]
  end

  def valid?(token) when is_binary(token) and byte_size(token) in 1..2048 do
    opts = [
      form: [secret: config()[:secret_key], response: token],
      finch: __MODULE__.Finch,
      receive_timeout: 5000,
      retry: false,
      redirect: false,
      decode_body: false
    ]

    with {:ok, %{status: 200, body: body}} <- Req.post(@url, opts ++ config()[:request_options]),
         {:ok, %{"success" => true, "action" => @action, "hostname" => host}} <-
           Jason.decode(body) do
      host in config()[:hostnames]
    else
      _ -> false
    end
  end

  def valid?(_), do: false

  defp config, do: Application.get_env(:keila, __MODULE__, [])
end
