defmodule Convergence.Sync.Email do
  @moduledoc false

  import Swoosh.Email

  alias Convergence.Mailer

  def sign_in(email, app_name, code) do
    deliver(
      email,
      "Your Convergence sign-in code",
      "Your sign-in code for #{app_name} is #{code}.\n\n" <>
        "Enter this code in the app within 10 minutes. If you did not request it, you can ignore this email."
    )
  end

  def invitation(email, app_id, inviter_email) do
    deliver(
      email,
      "You have a Convergence sharing invitation",
      "#{inviter_email} invited you to share data in #{app_id}.\n\n" <>
        "Open the app and sign in as #{email} to accept. This invitation expires in seven days."
    )
  end

  defp deliver(email, subject, body) do
    new()
    |> from({"Convergence", Application.fetch_env!(:convergence, :sync_from)})
    |> to(email)
    |> subject(subject)
    |> text_body(body)
    |> Mailer.deliver()
  end
end
