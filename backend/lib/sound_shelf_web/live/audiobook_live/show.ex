defmodule SoundShelfWeb.AudiobookLive.Show do
  @moduledoc """
  One audiobook's saved metadata and state.

  Reads a single record through `Library.get_audiobook` and presents only the
  approved metadata: title, author, the optional series and source-details
  URL, the saved state and a safe diagnostic note. Recorded error text and
  file references are never rendered.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelfWeb.AudiobookComponents

  defmodule NotFoundError do
    @moduledoc """
    Raised when the requested audiobook does not exist or its id cannot be
    parsed, so the endpoint answers with the shared 404 response.
    """

    defexception message: "audiobook not found", plug_status: 404
  end

  @impl Phoenix.LiveView
  def mount(%{"id" => id}, _session, socket) do
    case Library.get_audiobook(id) do
      {:ok, audiobook} ->
        {:ok, assign(socket, :audiobook, audiobook)}

      {:error, error} ->
        # Only a missing record or an unparseable id is normalized to 404.
        # Other read failures keep their own status instead of looking like
        # a missing record.
        if lookup_failure?(error), do: raise(NotFoundError), else: raise(error)
    end
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p><a href={~p"/audiobooks"} class="link">Library</a></p>

      <h1 class="text-xl font-semibold break-words">{@audiobook.title}</h1>
      <p class="text-sm text-base-content/70">
        This page shows the state saved on the server. Reopen or reload it to see newer changes.
      </p>

      <dl class="min-w-0 space-y-2">
        <div>
          <dt class="text-sm font-medium text-base-content/70">Author</dt>
          <dd class="break-words">{@audiobook.author}</dd>
        </div>
        <div :if={present?(@audiobook.series)}>
          <dt class="text-sm font-medium text-base-content/70">Series</dt>
          <dd class="break-words">{@audiobook.series}</dd>
        </div>
        <div :if={present?(@audiobook.source_url)}>
          <dt class="text-sm font-medium text-base-content/70">Source details</dt>
          <dd class="break-words">{@audiobook.source_url}</dd>
        </div>
      </dl>

      <AudiobookComponents.saved_state state={@audiobook.state} />

      <div :if={present?(@audiobook.last_error)} class="min-w-0 text-sm">
        <p class="font-medium">Last recorded diagnostic</p>
        <p class="break-words text-base-content/70">{safe_diagnostic(@audiobook.last_error)}</p>
      </div>
      <p
        :if={blank?(@audiobook.last_error) and @audiobook.state == :failed}
        class="text-sm text-base-content/70"
      >
        No diagnostic was recorded for this failure.
      </p>
    </Layouts.app>
    """
  end

  # AshPhoenix maps Ash errors to plug statuses, so a wrapped `NotFound`
  # already classifies itself as 404; only the malformed-id special case
  # still needs matching by hand.
  defp lookup_failure?(error) do
    Plug.Exception.status(error) == 404 or malformed_id?(error)
  end

  # An unparsable id arrives wrapped as `InvalidArgument` on the `:id` field,
  # which AshPhoenix maps to 400; naming no record still answers 404 here.
  defp malformed_id?(%Ash.Error.Invalid{errors: [_ | _] = errors}) do
    Enum.all?(errors, &match?(%Ash.Error.Query.InvalidArgument{field: :id}, &1))
  end

  defp malformed_id?(_error), do: false

  defp present?(value), do: not blank?(value)

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""

  # `last_error` holds unvetted text, so only fixed safe copy reaches the
  # page; an unrecognized value can never inject markup or leak its contents.
  defp safe_diagnostic("ffmpeg failed"), do: "Audio preparation failed."

  defp safe_diagnostic(_other) do
    "An audio error was recorded. Safe diagnostic details are not available in this view."
  end
end
