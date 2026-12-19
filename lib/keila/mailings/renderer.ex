defmodule Keila.Mailings.Renderer do
  @moduledoc """
  Module for rendering message content with Liquid and template logic.

  Message bodies are rendered with a `BodyRenderer` module specific to the input `type`.
  """

  alias Keila.Contacts
  alias Keila.Contacts.Contact
  alias KeilaWeb.Router.Helpers, as: Routes
  alias Keila.Templates.Template
  alias __MODULE__.Input
  alias __MODULE__.Output
  alias __MODULE__.BodyRenderer
  import __MODULE__.LiquidRenderer

  @doc """
  Renders an `Input` into an `Output` (subject + bodies).

  If an error occurred during rendering, the output stuct sets `valid?` to `false`
  and adds error strings to `errors`. Invalid outputs must not be sent out as emails.

  For more details on the `Input` and `Output` data structures refer to the
  respective module documentation.
  """
  @spec render(Input.t()) :: Output.t()
  def render(%Input{} = input) do
    assigns = build_assigns(input)

    %Output{}
    |> render_subject(input, assigns)
    |> render_body(input, assigns)
    |> then(fn output ->
      valid? = output.valid? and Enum.empty?(output.errors)
      errors = Enum.reverse(output.errors)
      %{output | valid?: valid?, errors: errors}
    end)
  rescue
    e ->
      %Output{valid?: false, errors: ["Unexpected render error: #{Exception.message(e)}"]}
  end

  defp build_assigns(input) do
    input.assigns
    |> put_template_assigns(input.template)
    |> Map.put_new("contact", contact_assigns(input))
    |> Map.put_new("assets_url", Routes.static_url(KeilaWeb.Endpoint, "/"))
    |> process_assigns()
  end

  defp put_template_assigns(assigns, %Template{assigns: template_assigns = %{}}),
    do: Map.merge(template_assigns, assigns)

  defp put_template_assigns(assigns, _), do: assigns

  defp contact_assigns(%Input{contact: contact = %Contact{}}) do
    contact
    |> process_assigns()
    |> Map.put("display_name", Contacts.display_name(contact))
  end

  defp contact_assigns(%Input{recipient_email: email, recipient_name: name}),
    do: %{"email" => email, "display_name" => name, "data" => %{}}

  defp render_subject(output, input, assigns) do
    case render_liquid(input.subject || "", assigns) do
      {:ok, rendered} ->
        %{output | subject: rendered}

      {:error, error} ->
        %{output | subject: input.subject, errors: [error | output.errors]}
    end
  end

  defp render_body(output, input = %Input{type: :mjml}, assigns),
    do: BodyRenderer.Mjml.render(output, input, assigns)

  defp render_body(output, input = %Input{type: :html}, assigns),
    do: BodyRenderer.Html.render(output, input, assigns)

  defp render_body(output, input = %Input{type: :text}, assigns),
    do: BodyRenderer.Text.render(output, input, assigns)

  defp render_body(output, input = %Input{type: :block}, assigns),
    do: BodyRenderer.Block.render(output, input, assigns)

  defp render_body(output, input = %Input{type: :markdown}, assigns),
    do: BodyRenderer.Markdown.render(output, input, assigns)

  @doc "Derives a plain-text representation from rendered HTML."
  @spec html_to_text(String.t()) :: String.t()
  def html_to_text(html) when is_binary(html) do
    case Floki.parse_document(html) do
      {:ok, tree} ->
        tree
        |> body_or_tree()
        |> Floki.traverse_and_update(&preserve_link_destination/1)
        |> text_with_breaks()
        |> IO.iodata_to_binary()
        |> String.replace(~r/[^\S\n]+/u, " ")
        |> String.replace(~r/ *\n */, "\n")
        |> String.replace(~r/\n{3,}/, "\n\n")
        |> String.trim()

      _ ->
        ""
    end
  end

  # Source whitespace is incidental; only HTML structure introduces line breaks.
  # Some parsers discard whitespace-only nodes between adjacent links.
  defp text_with_breaks([{"a", _, _} = link, {"a", _, _} = next | rest]),
    do: [text_with_breaks(link), " ", text_with_breaks([next | rest])]

  defp text_with_breaks([node | rest]), do: [text_with_breaks(node), text_with_breaks(rest)]
  defp text_with_breaks([]), do: []
  defp text_with_breaks(text) when is_binary(text), do: String.replace(text, ~r/\s+/u, " ")
  defp text_with_breaks({"br", _, _}), do: "\n"
  defp text_with_breaks({tag, _, _}) when tag in ["head", "script", "style"], do: ""

  defp text_with_breaks({tag, _, children})
       when tag in [
              "p",
              "div",
              "h1",
              "h2",
              "h3",
              "h4",
              "h5",
              "h6",
              "section",
              "article",
              "header",
              "footer",
              "blockquote",
              "ul",
              "ol",
              "dl",
              "table",
              "hr"
            ] do
    ["\n\n", text_with_breaks(children), "\n\n"]
  end

  defp text_with_breaks({tag, _, children}) when tag in ["tr", "li", "dt", "dd"],
    do: [text_with_breaks(children), "\n"]

  defp text_with_breaks({tag, _, children}) when tag in ["td", "th"],
    do: [" ", text_with_breaks(children), " "]

  defp text_with_breaks({_, _, children}), do: text_with_breaks(children)
  defp text_with_breaks(_), do: ""

  defp preserve_link_destination({"a", attributes, children} = node) do
    href =
      Enum.find_value(attributes, "", fn
        {"href", value} -> String.trim(value)
        _ -> nil
      end)

    label = children |> Floki.text(sep: " ", style: false) |> String.trim()

    cond do
      href == "" or label == href -> node
      label == "" -> {"a", attributes, [href]}
      true -> {"a", attributes, children ++ [" (#{href})"]}
    end
  end

  defp preserve_link_destination(node), do: node

  defp body_or_tree(tree) do
    case Floki.find(tree, "body") do
      [] -> tree
      body -> body
    end
  end

  @doc """
  Renders an `Input` as a preview: injects a placeholder unsubscribe link and no
  tracking. Same result shape as `render/1`. Callers build the input from their
  source and personalize it with a sample contact.
  """
  @spec render_preview(Input.t()) :: Output.t()
  def render_preview(%Input{} = input) do
    input
    |> assign("unsubscribe_link", "#unsubscribe-preview-link")
    |> render()
  end

  @doc """
  Puts an assign into an `Input`.
  """
  @spec assign(Input.t(), String.t(), term()) :: Input.t()
  def assign(%Input{} = input, key, value) do
    %{input | assigns: Map.put(input.assigns, key, value)}
  end
end
