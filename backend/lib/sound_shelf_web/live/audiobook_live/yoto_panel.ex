defmodule SoundShelfWeb.AudiobookLive.YotoPanel do
  @moduledoc """
  Presentation rules of the Yoto delivery panel on the audiobook page.

  The delivery presentation is one exclusive value, so the accepted and
  uncertain blocks can never render together. The messages are fixed and
  bounded: provider text, paths and diagnostics never reach the page.
  """

  @type presentation :: :accepted | :uncertain | :failed | :delivered | :none | :other

  @doc """
  The one exclusive presentation of a delivery row and its observed job
  activity.

  Every pending row and every creating row whose job the queue still owns is
  accepted. A creating row whose job is observably gone, and every unknown
  row, is uncertain. An absent row has no delivery presentation.
  """
  @spec presentation(map() | nil, boolean() | nil) :: presentation()
  def presentation(nil, _job_active), do: :none
  def presentation(%{status: :pending}, _job_active), do: :accepted
  def presentation(%{status: :creating}, true), do: :accepted
  def presentation(%{status: :creating}, false), do: :uncertain
  def presentation(%{status: :unknown}, _job_active), do: :uncertain
  def presentation(%{status: :failed}, _job_active), do: :failed
  def presentation(%{status: :delivered}, _job_active), do: :delivered
  def presentation(_delivery, _job_active), do: :other

  @doc "Whether the send control exists for the presentation."
  @spec show_send_button?(presentation()) :: boolean()
  def show_send_button?(presentation), do: presentation in [:none, :accepted]

  @doc """
  Whether the retry control exists.

  The control exists only when the domain read permits an ordinary retry of
  the failed delivery; it is disabled while one click is in flight, and the
  accepted retry removes it through the persisted state.
  """
  @spec show_retry_button?(presentation(), atom() | nil) :: boolean()
  def show_retry_button?(presentation, retry), do: presentation == :failed and retry == :available

  @doc """
  The bounded reason of a failed delivery, keyed by its safe failure code.

  An absent or unrecognized code falls back to the fixed generic reason.
  """
  @spec failure_message(map()) :: String.t()
  def failure_message(%{failure_code: :master_unavailable}),
    do: "The master file is missing or unreadable."

  def failure_message(%{failure_code: :too_large}),
    do: "Yoto accepts audio no larger than 100,000,000 bytes."

  # Historical rows only: the duration cutoff was SoundShelf's own former
  # gate, removed in #240. Current media validation never produces it.
  def failure_message(%{failure_code: :too_long}),
    do: "This attempt was blocked by SoundShelf's former audio duration limit."

  def failure_message(%{failure_code: code}) when code in [:invalid_media, :unknown_duration],
    do: "The master audio could not be validated."

  def failure_message(%{failure_code: :reconnect_required}),
    do: "Yoto must be reconnected before the audiobook can be sent."

  def failure_message(%{failure_code: :connection_unavailable}),
    do: "The Yoto connection is unavailable."

  def failure_message(%{failure_code: :upload_failed}),
    do: "The upload to Yoto failed."

  def failure_message(%{failure_code: :transcode_failed}),
    do: "Yoto could not prepare the audio."

  def failure_message(%{failure_code: :transcode_timeout}),
    do: "Yoto took too long to prepare the audio."

  def failure_message(%{failure_code: :invalid_playlist}),
    do: "The playlist details could not be used."

  def failure_message(%{failure_code: :no_chapter_marks}),
    do: "Mark a chapter before using marked chapters."

  def failure_message(%{failure_code: :chapter_conflict}),
    do: "Chapter marks and the master file disagree, or a chapter save is in progress."

  def failure_message(%{failure_code: :marked_chapters_do_not_fit}),
    do: "The marked chapters cannot fit the Yoto playlist constraints."

  def failure_message(%{failure_code: :chapter_audio_failed}),
    do: "A playable chapter part could not be prepared."

  def failure_message(_delivery),
    do: "The audiobook could not be sent to Yoto."

  @doc """
  Whether the failure presentation links to Yoto settings.

  The link is shown when the recorded failure is a connection or
  reconnection one, or when the current connection state is what blocks the
  retry.
  """
  @spec failure_settings_link?(map(), atom() | nil) :: boolean()
  def failure_settings_link?(delivery, retry) do
    connection_failure?(delivery) or retry in [:not_connected, :reconnect_required, :unavailable]
  end

  @doc """
  The fixed text of a refused delivery retry.

  The raw error never reaches the page. A competing acceptance needs no
  message of its own: the fresh read already shows the delivery the other
  caller owns.
  """
  @spec retry_refusal_message(term()) :: String.t() | nil
  def retry_refusal_message(error) do
    case refusal_code(error) do
      code when code in [:not_connected, :reconnect_required] ->
        connection_message(code)

      code
      when code in [
             :not_ready,
             :master_unavailable,
             :invalid_media,
             :unknown_duration,
             :too_large
           ] ->
        "This audiobook cannot be sent to Yoto."

      code
      when code in [
             :no_chapter_marks,
             :chapter_conflict,
             :marked_chapters_do_not_fit,
             :chapter_audio_failed
           ] ->
        failure_message(%{failure_code: code})

      code when code in [:duplicate, :active_job] ->
        nil

      _unknown ->
        "The retry was not accepted."
    end
  end

  @doc "The bounded refusal code carried by a domain error, when it has one."
  @spec refusal_code(term()) :: atom() | nil
  def refusal_code(%{errors: errors} = error) when is_list(errors) do
    case direct_acceptance_code(error) do
      nil -> Enum.find_value(errors, &refusal_code/1)
      code -> code
    end
  end

  def refusal_code(error), do: direct_acceptance_code(error)

  @doc "The availability that a refused Send leaves on the page."
  @spec refusal_availability(term(), atom()) :: atom()
  def refusal_availability(code, current) when code in [:duplicate, :active_job], do: current

  def refusal_availability(code, _current) when code in [:not_connected, :reconnect_required],
    do: code

  def refusal_availability(code, _current)
      when code in [
             :not_ready,
             :master_unavailable,
             :invalid_media,
             :unknown_duration,
             :too_large
           ],
      do: code

  def refusal_availability(_code, current), do: current

  @doc "The fixed text of a connection-related Send refusal."
  @spec connection_message(term()) :: String.t()
  def connection_message(:not_connected), do: "Connect Yoto before sending."
  def connection_message(:reconnect_required), do: "Reconnect Yoto before sending."
  def connection_message(_reason), do: "Yoto sending is unavailable."

  @doc "The fixed text of a refused Send."
  @spec send_refusal_message(term()) :: String.t()
  def send_refusal_message(code) when code in [:duplicate, :active_job],
    do: "This audiobook already has a Yoto delivery."

  def send_refusal_message(:not_connected), do: "Connect Yoto before sending."

  def send_refusal_message(:reconnect_required), do: "Reconnect Yoto before sending."

  def send_refusal_message(code)
      when code in [
             :not_ready,
             :master_unavailable,
             :invalid_media,
             :unknown_duration,
             :too_large
           ],
      do: "This audiobook cannot be sent to Yoto."

  def send_refusal_message(code)
      when code in [
             :no_chapter_marks,
             :chapter_conflict,
             :marked_chapters_do_not_fit,
             :chapter_audio_failed
           ],
      do: failure_message(%{failure_code: code})

  def send_refusal_message(_code), do: "The audiobook could not be sent. Please try again."

  @doc "Whether the send button is disabled for the page's current input."
  @spec send_button_disabled?(boolean(), atom(), map() | nil, boolean()) :: boolean()
  def send_button_disabled?(sending, availability, delivery, delivery_unavailable) do
    sending or delivery_unavailable or availability != :eligible or delivery != nil
  end

  @doc "The bounded reason Send is unavailable, when one should be shown."
  @spec availability_reason(atom()) :: String.t() | nil
  def availability_reason(:delivery_unavailable),
    do: "The Yoto delivery status could not be read."

  def availability_reason(:not_ready),
    do: "Send to Yoto is available when the audiobook is ready."

  def availability_reason(:not_connected), do: "Connect Yoto before sending."

  def availability_reason(:reconnect_required), do: "Reconnect Yoto before sending."

  def availability_reason(:too_large), do: "Yoto accepts audio no larger than 100,000,000 bytes."

  def availability_reason(:unavailable), do: "Yoto sending is unavailable."

  def availability_reason(:eligibility_unavailable), do: "Yoto sending is unavailable."

  def availability_reason(reason)
      when reason in [:master_unavailable, :invalid_media, :unknown_duration, :not_found],
      do: "This audiobook cannot be sent to Yoto."

  def availability_reason(_reason), do: nil

  @doc "Whether the Send-unavailable presentation links to Yoto settings."
  @spec settings_link?(atom()) :: boolean()
  def settings_link?(reason),
    do: reason in [:not_connected, :reconnect_required, :unavailable]

  # ---- Append presentation ----

  @doc """
  The fixed status line of one append row.

  Pending and appending are in flight; appended, refused and failed are
  settled; unconfirmed explains that operator investigation is needed and
  offers no control. Provider text never reaches the page: the target is
  rendered from the frozen persisted title, and the reason is keyed by
  the safe failure code.
  """
  @spec append_status_text(map(), map()) :: String.t()
  def append_status_text(append, facts \\ %{job_active: true, target_held: false})

  def append_status_text(%{status: :pending}, %{target_held: true}),
    do: "Waiting for another addition to the same playlist to finish."

  def append_status_text(%{status: :pending}, _facts),
    do: "This audiobook is being added to the playlist. You can leave this page."

  def append_status_text(%{status: :appending}, %{job_active: true}),
    do: "This audiobook is being added to the playlist. You can leave this page."

  def append_status_text(%{status: :appending}, %{job_active: false}),
    do: unconfirmed_text()

  def append_status_text(%{status: :appended}, _facts),
    do: "Added to the playlist."

  def append_status_text(%{status: :unconfirmed}, _facts),
    do: unconfirmed_text()

  def append_status_text(%{status: status, failure_code: code}, _facts)
      when status in [:refused, :failed],
      do: append_failure_message(code)

  def append_status_text(_append, _facts), do: "The addition could not be completed."

  defp unconfirmed_text,
    do:
      "The outcome of this addition is uncertain. Check the Yoto app; an operator investigation is needed before it can be retried."

  @doc "The bounded reason of a refused or failed append, keyed by its safe code."
  @spec append_failure_message(atom() | nil) :: String.t()
  def append_failure_message(:master_unavailable),
    do: "The master file is missing or unreadable."

  def append_failure_message(:too_large),
    do: "Yoto accepts audio no larger than 100,000,000 bytes."

  def append_failure_message(:too_long),
    do: "This attempt was blocked by SoundShelf's former audio duration limit."

  def append_failure_message(:reconnect_required),
    do: "Yoto must be reconnected before the audiobook can be added."

  def append_failure_message(code) when code in [:not_connected, :connection_unavailable],
    do: "The Yoto connection is unavailable."

  def append_failure_message(:upload_failed),
    do: "The upload to Yoto failed."

  def append_failure_message(:transcode_failed),
    do: "Yoto could not prepare the audio."

  def append_failure_message(:transcode_timeout),
    do: "Yoto took too long to prepare the audio."

  def append_failure_message(:target_missing),
    do: "The playlist no longer exists in the connected Yoto account."

  def append_failure_message(code) when code in [:target_foreign, :target_owner_changed],
    do: "The playlist is not owned by the connected Yoto account."

  def append_failure_message(:target_deleted),
    do: "The playlist was deleted in the Yoto account."

  def append_failure_message(code) when code in [:target_shape, :target_unsupported],
    do: "This playlist cannot be added to."

  def append_failure_message(:target_unmeasurable),
    do: "The playlist contents could not be measured."

  def append_failure_message(:target_full),
    do: "The playlist cannot fit this audiobook within Yoto's limits."

  def append_failure_message(:no_chapter_marks),
    do: "Mark a chapter before using marked chapters."

  def append_failure_message(:chapter_conflict),
    do: "Chapter marks and the master file disagree, or a chapter save is in progress."

  def append_failure_message(:marked_chapters_do_not_fit),
    do: "The marked chapters cannot fit the Yoto playlist constraints."

  def append_failure_message(:chapter_audio_failed),
    do: "A playable chapter part could not be prepared."

  def append_failure_message(code)
      when code in [:not_ready, :invalid_media, :unknown_duration, :not_found],
      do: "This audiobook cannot be added to a playlist."

  def append_failure_message(_code),
    do: "The addition could not be completed."

  @doc """
  The fixed refusal text of an append acceptance that was not taken.

  A duplicate is a race or a double click and needs no alarm; the fresh
  read already shows the append the other caller owns.
  """
  @spec append_refusal_message(term()) :: String.t()
  def append_refusal_message(error), do: append_refusal_text(refusal_code(error))

  defp append_refusal_text(:duplicate),
    do: "This audiobook is already being added to that playlist."

  defp append_refusal_text(code) when code in [:not_connected, :reconnect_required],
    do: connection_message(code)

  defp append_refusal_text(:target_missing),
    do: "The playlist no longer exists in the connected Yoto account."

  defp append_refusal_text(code) when code in [:target_foreign, :target_owner_changed],
    do: "The playlist is not owned by the connected Yoto account."

  defp append_refusal_text(:target_deleted),
    do: "The playlist was deleted in the Yoto account."

  defp append_refusal_text(code) when code in [:target_shape, :target_unsupported],
    do: "This playlist cannot be added to."

  defp append_refusal_text(:target_unmeasurable),
    do: "The playlist contents could not be measured."

  defp append_refusal_text(:target_full),
    do: "The playlist cannot fit this audiobook within Yoto's limits."

  defp append_refusal_text(:no_chapter_marks),
    do: "Mark a chapter before using marked chapters."

  defp append_refusal_text(:chapter_conflict),
    do: "Chapter marks and the master file disagree, or a chapter save is in progress."

  defp append_refusal_text(:marked_chapters_do_not_fit),
    do: "The marked chapters cannot fit the Yoto playlist constraints."

  defp append_refusal_text(:chapter_audio_failed),
    do: "A playable chapter part could not be prepared."

  defp append_refusal_text(code)
       when code in [
              :not_ready,
              :master_unavailable,
              :invalid_media,
              :unknown_duration,
              :too_large,
              :not_found
            ],
       do: "This audiobook cannot be added to a playlist."

  defp append_refusal_text(_unknown), do: "The addition was not accepted."

  @doc "Whether the picker error presentation links to Yoto settings."
  @spec append_targets_link?(atom()) :: boolean()
  def append_targets_link?(reason), do: reason in [:not_connected, :reconnect_required]

  defp direct_acceptance_code(%{vars: vars}) when is_list(vars), do: Keyword.get(vars, :code)
  defp direct_acceptance_code(%{vars: vars}) when is_map(vars), do: Map.get(vars, :code)
  defp direct_acceptance_code(_error), do: nil

  defp connection_failure?(%{failure_code: code}),
    do: code in [:reconnect_required, :connection_unavailable]

  defp connection_failure?(_delivery), do: false
end
