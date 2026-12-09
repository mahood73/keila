defmodule KeilaWeb.FormFollowupsTest do
  use KeilaWeb.ConnCase
  import Phoenix.LiveViewTest
  alias Keila.Contacts

  setup %{conn: conn} do
    {conn, project} = with_login_and_project(conn)

    form =
      insert!(:contacts_form,
        project_id: project.id,
        settings: %{captcha_required: false, welcome_enabled: true, double_opt_in_required: true}
      )

    %{conn: conn, project: project, form: form}
  end

  test "adds two ordered follow-ups, edits their emails and saves whole-day delays", %{
    conn: conn,
    project: project,
    form: form
  } do
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))
    lv |> element("#add-followup") |> render_click()
    [first] = followup_ids(lv)

    assert has_element?(
             lv,
             "input[type=hidden][name='form[welcome_followups][0][id]'][value='#{first}']"
           )

    edit_email(lv, first, "Welcome 2", "Second preview", "Second body")

    lv
    |> element("#form")
    |> render_change(%{
      "form" => %{"welcome_followups" => %{"0" => %{"id" => first, "delay_days" => "3"}}}
    })

    lv |> element("#add-followup") |> render_click()
    [^first, second] = followup_ids(lv)
    edit_email(lv, second, "Welcome 3", "Third preview", "Third body")

    lv
    |> element("#form")
    |> render_change(%{
      "form" => %{
        "welcome_followups" => %{
          "0" => %{"id" => first, "delay_days" => "3"},
          "1" => %{"id" => second, "delay_days" => "5"}
        }
      }
    })

    # An unrelated form change must not lose either unsaved email or its delay.
    lv |> element("#form") |> render_change(%{"form" => %{"name" => "Welcome sequence"}})
    lv |> element("#form") |> render_submit()
    assert_redirect(lv, Routes.form_path(conn, :index, project.id))
    saved = Contacts.get_form(form.id)
    assert saved.welcome_followups_enabled

    assert [
             %{
               id: ^first,
               delay_seconds: 259_200,
               email: %{
                 subject: "Welcome 2",
                 preview_text: "Second preview",
                 text_body: "Second body"
               }
             },
             %{
               id: ^second,
               delay_seconds: 432_000,
               email: %{
                 subject: "Welcome 3",
                 preview_text: "Third preview",
                 text_body: "Third body"
               }
             }
           ] = saved.welcome_followups
  end

  test "reopens a saved template email and keeps its identity when editing content", %{
    conn: conn,
    project: project,
    form: form
  } do
    template =
      insert!(:template,
        project_id: project.id,
        type: :html,
        html_body: "<p>Template {{ unsubscribe_link }}</p>"
      )

    {:ok, form} =
      Contacts.update_form(form.id, %{
        welcome_followups_enabled: true,
        welcome_followups: [
          %{
            delay_seconds: 172_800,
            email: %{type: :html, template_id: template.id, subject: "Old"}
          }
        ]
      })

    [before] = form.welcome_followups
    revision = form.welcome_sequence_revision
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))
    assert has_element?(lv, "input[name='form[welcome_followups][0][delay_days]'][value='2']")
    lv |> element("button[phx-target='#welcome_followup_#{before.id}']") |> render_click()

    lv
    |> element("#welcome_followup_#{before.id}-form")
    |> render_submit(%{"email" => %{"subject" => "New", "preview_text" => "New preview"}})

    lv |> element("#form") |> render_submit()
    assert_redirect(lv, Routes.form_path(conn, :index, project.id))
    saved = Contacts.get_form(form.id)
    assert saved.welcome_sequence_revision == revision
    assert [%{id: id, delay_seconds: 172_800, email: email}] = saved.welcome_followups
    assert id == before.id
    assert email.id == before.email.id
    assert email.template_id == template.id
    assert email.subject == "New"
  end

  test "removing a step preserves the remaining email and can remove the last step", %{
    conn: conn,
    project: project,
    form: form
  } do
    steps =
      for subject <- ["Second", "Third"],
          do: %{
            delay_seconds: 86_400,
            email: %{type: :markdown, subject: subject, text_body: subject}
          }

    {:ok, form} =
      Contacts.update_form(form.id, %{welcome_followups_enabled: true, welcome_followups: steps})

    [first, second] = form.welcome_followups
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))

    lv
    |> element("button[phx-click=remove_followup][phx-value-id='#{first.id}']")
    |> render_click()

    assert followup_ids(lv) == [second.id]
    assert render(lv) =~ "Third"
    lv |> element("#form") |> render_submit()
    assert_redirect(lv, Routes.form_path(conn, :index, project.id))
    assert [%{id: id}] = Contacts.get_form(form.id).welcome_followups
    assert id == second.id
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))

    lv
    |> element("button[phx-click=remove_followup][phx-value-id='#{second.id}']")
    |> render_click()

    lv |> element("#form") |> render_submit()
    assert_redirect(lv, Routes.form_path(conn, :index, project.id))
    assert %{welcome_followups: [], welcome_followups_enabled: false} = Contacts.get_form(form.id)
  end

  test "invalid day delays are rejected without saving", %{
    conn: conn,
    project: project,
    form: form
  } do
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))
    lv |> element("#add-followup") |> render_click()
    [id] = followup_ids(lv)
    edit_email(lv, id, "Second", "Preview", "Body")

    for days <- ["", "0", "-1", "1.5", "366"] do
      lv
      |> element("#form")
      |> render_submit(%{
        "form" => %{"welcome_followups" => %{"0" => %{"id" => id, "delay_days" => days}}}
      })

      assert has_element?(lv, "#form")
      assert Contacts.get_form(form.id).welcome_followups == []
    end
  end

  test "follow-ups require double opt-in and existing forms stay disabled", %{
    conn: conn,
    project: project,
    form: form
  } do
    {:ok, form} =
      Contacts.update_form(form.id, %{
        settings: %{id: form.settings.id, double_opt_in_required: false}
      })

    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))
    refute Contacts.get_form(form.id).welcome_followups_enabled
    lv |> element("#add-followup") |> render_click()
    [id] = followup_ids(lv)
    edit_email(lv, id, "Second", "Preview", "Body")

    html =
      lv
      |> element("#form")
      |> render_submit(%{
        "form" => %{"welcome_followups" => %{"0" => %{"id" => id, "delay_days" => "1"}}}
      })

    assert html =~ "requires double opt-in"
    refute Contacts.get_form(form.id).welcome_followups_enabled
  end

  test "disabling follow-ups retains their content for a later edit", %{
    conn: conn,
    project: project,
    form: form
  } do
    {:ok, form} =
      Contacts.update_form(form.id, %{
        welcome_followups_enabled: true,
        welcome_followups: [
          %{
            delay_seconds: 86_400,
            email: %{type: :markdown, subject: "Later", text_body: "Saved content"}
          }
        ]
      })

    [step] = form.welcome_followups
    {:ok, lv, _} = live(conn, Routes.form_path(conn, :edit, project.id, form.id))

    lv
    |> element("#form")
    |> render_submit(%{"form" => %{"welcome_followups_enabled" => "false"}})

    assert_redirect(lv, Routes.form_path(conn, :index, project.id))
    saved = Contacts.get_form(form.id)
    refute saved.welcome_followups_enabled
    assert [%{id: id, email: %{text_body: "Saved content"}}] = saved.welcome_followups
    assert id == step.id
  end

  defp followup_ids(lv) do
    lv
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#welcome-followups > div[id^='followup-']")
    |> Floki.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "followup-", ""))
  end

  defp edit_email(lv, id, subject, preview, body) do
    lv |> element("button[phx-target='#welcome_followup_#{id}']") |> render_click()

    lv
    |> element("#welcome_followup_#{id}-form")
    |> render_submit(%{
      "email" => %{"subject" => subject, "preview_text" => preview, "text_body" => body}
    })
  end
end
