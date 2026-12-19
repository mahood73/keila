defmodule Keila.Mailings.Renderer.RenderTest do
  use ExUnit.Case, async: true
  alias Keila.Mailings.Renderer
  alias Keila.Mailings.Renderer.Input
  alias Keila.Contacts.Contact

  defp contact, do: %Contact{id: "c_1", first_name: "Jane", email: "jane@example.com", data: %{}}

  test "renders the subject and text body, interpolating contact + unsubscribe_link" do
    r = %Input{
      type: :text,
      subject: "Hi {{ contact.first_name }}",
      text_body: "Hi {{ contact.first_name }} {{ unsubscribe_link }}",
      contact: contact(),
      assigns: %{"unsubscribe_link" => "https://example.com/u/1"}
    }

    output = Renderer.render(r)
    assert output.valid?
    assert output.subject == "Hi Jane"
    assert output.text_body =~ "Hi Jane"
    assert output.text_body =~ "https://example.com/u/1"
    assert is_nil(output.html_body)
  end

  test "renders mjml into html and a derived text part" do
    r = %Input{
      type: :mjml,
      subject: "s",
      mjml_body: "<mjml><mj-body><mj-text>Hi {{ contact.first_name }}</mj-text></mj-body></mjml>",
      contact: contact()
    }

    output = Renderer.render(r)
    assert output.valid?
    assert output.html_body =~ "Hi Jane"
    assert output.text_body =~ "Hi Jane"
    # MJML emits responsive CSS in <head><style>; it must not leak into the text part.
    refute output.text_body =~ "mso-table-lspace"
    refute output.text_body =~ "max-width"
  end

  test "preserves unsubscribe and download URLs in rendered HTML email text" do
    input = %Input{
      type: :html,
      subject: "Welcome",
      html_body: """
      <html><body>
        <p>Welcome aboard.<br>Here is your book.</p>
        <p><a href="https://example.com/book.pdf">Download your book</a></p>
        <p><a href="{{ unsubscribe_link }}"><strong>Unsubscribe</strong></a></p>
      </body></html>
      """,
      assigns: %{"unsubscribe_link" => "https://example.com/unsubscribe/1?token=a&list=b"}
    }

    output = Renderer.render(input)
    assert output.valid?
    assert output.html_body =~ ~s(href="https://example.com/book.pdf")
    assert output.html_body =~ ~s(<strong>Unsubscribe</strong>)
    assert output.text_body =~ "Welcome aboard.\nHere is your book.\n\nDownload your book"
    assert output.text_body =~ "Download your book (https://example.com/book.pdf)"
    assert output.text_body =~ "Unsubscribe (https://example.com/unsubscribe/1?token=a&list=b)"
  end

  test "preserves unsubscribe URLs in rendered MJML email text" do
    input = %Input{
      type: :mjml,
      subject: "Welcome",
      mjml_body: """
      <mjml><mj-body><mj-section><mj-column>
        <mj-text><p>Welcome aboard.<br />Enjoy your book.</p><p><a href="{{ unsubscribe_link }}">Unsubscribe</a></p></mj-text>
      </mj-column></mj-section></mj-body></mjml>
      """,
      assigns: %{"unsubscribe_link" => "https://example.com/unsubscribe/1"}
    }

    output = Renderer.render(input)
    assert output.valid?
    assert output.text_body =~ "Unsubscribe (https://example.com/unsubscribe/1)"
    assert output.text_body =~ "Welcome aboard.\nEnjoy your book.\n\nUnsubscribe"
    refute output.text_body =~ "mso-table-lspace"
  end

  describe "html_to_text/1" do
    test "preserves paragraph boundaries and explicit line breaks" do
      html = "<p>Hello Mark,<br>Welcome aboard.</p><p>Enjoy your book.<br />Thanks!</p>"

      assert Renderer.html_to_text(html) ==
               "Hello Mark,\nWelcome aboard.\n\nEnjoy your book.\nThanks!"
    end

    test "collapses HTML source whitespace without breaking inline words" do
      html = """
      <p>
        A <strong>great</strong> book with read<em>able</em> text.
        Another sentence.
      </p>
      <p>Next paragraph.</p>
      """

      assert Renderer.html_to_text(html) ==
               "A great book with readable text. Another sentence.\n\nNext paragraph."
    end

    test "separates nested layout blocks and table rows without excessive blank lines" do
      html = """
      <div><div><h1>Welcome</h1><p>First paragraph.</p></div></div>
      <table><tr><td>One</td><td>Two</td></tr><tr><td>Three</td><td>Four</td></tr></table>
      <div>Footer</div>
      """

      assert Renderer.html_to_text(html) ==
               "Welcome\n\nFirst paragraph.\n\nOne Two\nThree Four\n\nFooter"
    end

    test "keeps visible URLs once and handles empty or missing link labels and destinations" do
      html = """
      <a href="https://example.com/book">https://example.com/book</a>
      <a href="https://example.com/unsubscribe"></a>
      <a href="">Empty destination</a>
      <a>Missing destination</a>
      """

      assert Renderer.html_to_text(html) ==
               "https://example.com/book https://example.com/unsubscribe Empty destination Missing destination"
    end

    test "extracts body text without <style> CSS or the <title>" do
      html = """
      <html>
        <head>
          <title>My Subject</title>
          <style>#outlook a { padding: 0; } .mj-column { width: 100% !important; }</style>
        </head>
        <body><p>Hello there!</p></body>
      </html>
      """

      text = Renderer.html_to_text(html)

      assert text == "Hello there!"
      refute text =~ "padding"
      refute text =~ "mj-column"
      refute text =~ "My Subject"
    end
  end

  test "renders markdown into a text part and an html part" do
    r = %Input{
      type: :markdown,
      subject: "s",
      text_body: "Hello there, {{ contact.first_name }}!\n\nThis is *Markdown*.\n",
      contact: contact()
    }

    output = Renderer.render(r)
    assert output.valid?
    assert output.text_body =~ "Hello there, Jane!"
    assert output.html_body =~ ~r{Hello there, Jane!\s*</p>}
    assert output.text_body =~ "*Markdown*"
    assert output.html_body =~ "<em>Markdown</em>"
  end

  test "render_preview uses the placeholder unsubscribe link" do
    r = %Input{
      type: :text,
      subject: "s",
      text_body: "hi {{ unsubscribe_link }}",
      contact: contact()
    }

    output = Renderer.render_preview(r)
    assert output.valid?
    assert output.text_body =~ "#unsubscribe-preview-link"
  end

  test "a Liquid error marks the output invalid and collects the error" do
    r = %Input{
      type: :mjml,
      subject: "s",
      mjml_body: "<mjml><mj-body><mj-text>{{ broken </mj-text></mj-body></mjml>",
      contact: contact()
    }

    output = Renderer.render(r)
    refute output.valid?
    assert [_ | _] = output.errors
  end

  test "exposes contact.display_name built from the contact" do
    r = %Input{
      type: :text,
      subject: "s",
      text_body: "Hello {{ contact.display_name }}",
      contact: contact()
    }

    output = Renderer.render(r)
    assert output.text_body =~ "Hello Jane"
  end

  test "contact.display_name falls back to recipient_name when there is no contact" do
    r = %Input{
      type: :text,
      subject: "s",
      text_body: "Hello {{ contact.display_name }}",
      recipient_email: "jane@example.com",
      recipient_name: "Jane Doe"
    }

    output = Renderer.render(r)
    assert output.text_body =~ "Hello Jane Doe"
  end
end
