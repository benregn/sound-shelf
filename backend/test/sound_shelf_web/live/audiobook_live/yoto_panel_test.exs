defmodule SoundShelfWeb.AudiobookLive.YotoPanelTest do
  @moduledoc """
  The exclusive presentation rules and bounded copy of the Yoto panel.
  """

  use ExUnit.Case, async: true

  alias SoundShelfWeb.AudiobookLive.YotoPanel

  test "the delivery presentation is exactly one value" do
    cases = [
      {nil, nil, :none},
      {%{status: :pending}, nil, :accepted},
      {%{status: :creating}, true, :accepted},
      {%{status: :creating}, false, :uncertain},
      {%{status: :unknown}, nil, :uncertain},
      {%{status: :failed}, nil, :failed},
      {%{status: :delivered}, nil, :delivered}
    ]

    for {delivery, job_active, expected} <- cases do
      assert YotoPanel.presentation(delivery, job_active) == expected
    end
  end

  test "send and retry controls are exclusive to their presentations" do
    assert YotoPanel.show_send_button?(:none)
    assert YotoPanel.show_send_button?(:accepted)
    refute YotoPanel.show_send_button?(:uncertain)
    refute YotoPanel.show_send_button?(:failed)
    refute YotoPanel.show_send_button?(:delivered)

    assert YotoPanel.show_retry_button?(:failed, :available)
    refute YotoPanel.show_retry_button?(:failed, :active_job)
    refute YotoPanel.show_retry_button?(:accepted, :available)
    refute YotoPanel.show_retry_button?(:uncertain, :available)
  end

  test "failure copy is fixed and unknown codes fall back" do
    assert YotoPanel.failure_message(%{failure_code: :too_large}) ==
             "Yoto accepts audio no larger than 100,000,000 bytes."

    assert YotoPanel.failure_message(%{failure_code: :transcode_timeout}) ==
             "Yoto took too long to prepare the audio."

    assert YotoPanel.failure_message(%{failure_code: :provider_text}) ==
             "The audiobook could not be sent to Yoto."

    assert YotoPanel.failure_message(%{failure_code: nil}) ==
             "The audiobook could not be sent to Yoto."
  end

  test "refusal copy is fixed and competing acceptances stay silent" do
    job_not_started = %{errors: [%{vars: %{code: :job_not_started}}]}
    duplicate = %{errors: [%{vars: %{code: :duplicate}}]}

    assert YotoPanel.retry_refusal_message(job_not_started) == "The retry was not accepted."
    assert YotoPanel.retry_refusal_message(duplicate) == nil
    assert YotoPanel.retry_refusal_message(%{errors: []}) == "The retry was not accepted."

    assert YotoPanel.send_refusal_message(:duplicate) ==
             "This audiobook already has a Yoto delivery."

    assert YotoPanel.refusal_availability(:not_connected, :eligible) == :not_connected
    assert YotoPanel.refusal_availability(:duplicate, :eligible) == :eligible
    assert YotoPanel.refusal_code(job_not_started) == :job_not_started
  end

  test "the settings link follows connection failures and connection retry refusals" do
    assert YotoPanel.failure_settings_link?(%{failure_code: :connection_unavailable}, nil)
    assert YotoPanel.failure_settings_link?(%{failure_code: :upload_failed}, :reconnect_required)
    refute YotoPanel.failure_settings_link?(%{failure_code: :upload_failed}, :too_large)
  end
end
