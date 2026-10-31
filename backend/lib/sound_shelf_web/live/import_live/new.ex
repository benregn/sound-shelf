defmodule SoundShelfWeb.ImportLive.New do
  @moduledoc """
  The explicit approval of one local upload.

  The form asks for the approved metadata of one audiobook and for one
  audio file. Choosing a file never accepts anything: only an explicit
  submission stages the file and starts the import.

  The metadata is checked before anything is staged, so a refused form
  never leaves a file behind. The staged file is copied into the private
  storage and the audiobook is accepted through the domain's own action,
  so the temporary path of the upload never reaches the form parameters or
  the import job.

  The submission is answered before the file is staged, so the page can
  show that the upload is being accepted and can refuse a second
  submission while one is pending.

  A rejected upload keeps its metadata and asks for the file again. An
  uncertain outcome keeps the uploaded file and links to the library,
  because an unknown outcome is never replayed on its own.

  The source details are stored as text. Nothing in this view ever reads
  or fetches them.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload
  alias SoundShelf.Media.UploadFormats
  alias SoundShelf.Storage

  @upload :audio
  @metadata_fields ~w(title author series source_url)
  @required_fields ~w(title author)
  @optional_fields ~w(series source_url)
  @default_byte_limit 1_073_741_824
  @page_title "New import"

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, @page_title)
      |> assign(:metadata, %{})
      |> assign(:field_errors, [])
      |> assign(:messages, [])
      |> assign(:status, nil)
      |> assign(:reselect, false)
      |> assign(:accepting, false)
      |> assign(:form, to_form(%{}, as: "import", errors: []))
      |> allow_upload(@upload,
        accept: accepted_extensions(),
        max_entries: 1,
        max_file_size: byte_limit()
      )

    # The reference of the upload names its file input, so the label of the
    # file field points at the input.
    {:ok, assign(socket, :upload_ref, socket.assigns.uploads[@upload].ref)}
  end

  @impl Phoenix.LiveView
  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("submit", params, socket) do
    # The acceptance of an upload is pending, so a second submission is
    # refused instead of starting a second import.
    if socket.assigns.accepting do
      {:noreply, refuse(socket, socket.assigns.metadata, [], ["An upload is already being accepted."])}
    else
      case validate(socket, params) do
        {:ok, metadata} ->
          socket =
            socket
            |> assign(:metadata, metadata)
            |> assign(:field_errors, [])
            |> assign(:messages, [])
            |> assign(:status, :pending)
            |> assign(:reselect, false)
            |> assign(:accepting, true)
            |> put_form(metadata, [])

          # The upload is staged after the submission was answered, so the
          # page can show that the upload is being accepted.
          send(self(), :accept_upload)
          {:noreply, socket}

        {:error, metadata, errors, messages} ->
          {:noreply, refuse(socket, metadata, errors, messages)}
      end
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:accept_upload, socket) do
    case accept(socket) do
      {:ok, audiobook} ->
        {:noreply, push_navigate(socket, to: ~p"/audiobooks/#{audiobook.id}")}

      {:error, outcome} ->
        {:noreply,
         socket
         |> assign(:accepting, false)
         |> assign(:status, outcome.status)
         |> assign(:reselect, outcome.reselect)
         |> put_form(socket.assigns.metadata, outcome.field_errors)
         |> assign(:messages, outcome.messages)}
    end
  end

  # The metadata and the file are checked before anything is staged, so a
  # refused submission never leaves a file behind.
  defp validate(socket, params) do
    metadata_result = validate_metadata(params)
    file_result = validate_upload(socket)

    case {metadata_result, file_result} do
      {{:ok, metadata}, :ok} ->
        {:ok, metadata}

      {{:error, metadata, errors, messages}, :ok} ->
        {:error, metadata, errors, messages}

      {{:ok, metadata}, {:error, message}} ->
        {:error, metadata, [], [message]}

      {{:error, metadata, errors, messages}, {:error, message}} ->
        {:error, metadata, errors, messages ++ [message]}
    end
  end

  # The submitted metadata is kept, so a refused form can be corrected
  # without typing the approved details again.
  defp validate_metadata(params) do
    case Map.get(params, "import", %{}) do
      metadata when is_map(metadata) ->
        check_metadata(prepare_metadata(metadata))

      _other ->
        {:error, %{}, [], ["The upload form could not be read."]}
    end
  end

  defp check_metadata(metadata) do
    cond do
      Map.keys(metadata) -- @metadata_fields != [] ->
        {:error, metadata, [], ["The form contained a field that is not part of an upload."]}

      not text_fields?(metadata) ->
        {:error, metadata, [], ["The metadata of an upload must be text."]}

      true ->
        case missing_fields(metadata) do
          [] -> {:ok, metadata}
          missing -> {:error, metadata, missing_errors(missing), missing_messages(missing)}
        end
    end
  end

  # The values are trimmed and the empty optional details are dropped. The
  # keys are kept as they arrived, so an unknown field is still refused.
  defp prepare_metadata(metadata) do
    metadata
    |> Map.new(fn {key, value} -> {to_string(key), trimmed(value)} end)
    |> drop_empty_optional_fields()
  end

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(value), do: value

  defp drop_empty_optional_fields(metadata) do
    Enum.reduce(@optional_fields, metadata, fn field, reduced ->
      case Map.get(reduced, field) do
        "" -> Map.delete(reduced, field)
        _value -> reduced
      end
    end)
  end

  defp text_fields?(metadata) do
    Enum.all?(metadata, fn {_key, value} -> is_binary(value) end)
  end

  defp missing_fields(metadata) do
    Enum.filter(@required_fields, &blank?(Map.get(metadata, &1)))
  end

  defp missing_errors(missing) do
    Enum.map(missing, fn field -> {field, {missing_message(field), []}} end)
  end

  defp missing_messages(missing) do
    Enum.map(missing, &missing_message/1)
  end

  defp missing_message("title"), do: "A title is required."
  defp missing_message("author"), do: "An author is required."
  defp missing_message(_field), do: "This field is required."

  # The upload has to be complete before it can be accepted. A file that is
  # still being transferred is not accepted and never staged.
  defp validate_upload(socket) do
    case uploaded_entries(socket, @upload) do
      {_done, [_entry | _rest]} ->
        {:error, "The file is still being uploaded."}

      {[], []} ->
        {:error, "Choose one audio file to upload."}

      {_done, []} ->
        :ok
    end
  end

  # The file is staged in the trusted upload callback, where the temporary
  # path of the upload is known, and the audiobook is accepted through the
  # domain's own action. The temporary path never becomes a form value or
  # a job argument.
  defp accept(socket) do
    results =
      consume_uploaded_entries(socket, @upload, fn %{path: path}, entry ->
        {:ok, stage_and_accept(path, entry.client_name, socket.assigns.metadata)}
      end)

    case results do
      [{:ok, audiobook}] -> {:ok, audiobook}
      [{:error, outcome}] -> {:error, outcome}
      [] -> {:error, refused_outcome([], ["Choose one audio file to upload."])}
    end
  end

  defp stage_and_accept(path, client_name, metadata) do
    upload = %{path: path, filename: client_name}
    labels = %{title: metadata["title"], author: metadata["author"]}

    case Storage.stage_upload(upload, labels) do
      {:ok, reference} ->
        case accept_upload(metadata, reference) do
          {:ok, audiobook} -> {:ok, audiobook}
          {:error, error} -> {:error, acceptance_outcome(error, reference)}
        end

      {:error, reason} ->
        {:error, staging_outcome(reason)}
    end
  end

  # The audiobook is accepted through the domain's own action, with the
  # staged reference as its private argument.
  defp accept_upload(metadata, reference) do
    metadata
    |> accepted_metadata()
    |> Library.accept_upload(private_arguments: %{staged_source: reference})
  end

  # Only the approved metadata is ordinary input. The identity of the
  # upload stays private.
  defp accepted_metadata(metadata) do
    %{"title" => metadata["title"], "author" => metadata["author"]}
    |> maybe_put("series", metadata["series"])
    |> maybe_put("source_url", metadata["source_url"])
  end

  defp maybe_put(metadata, _field, nil), do: metadata
  defp maybe_put(metadata, field, value), do: Map.put(metadata, field, value)

  # A known rejection is refused input, so nothing was committed. The
  # action removes the staged source for a rejection it reached. A
  # rejection it never reached leaves the source behind, and the trusted
  # caller runs the domain's one cleanup path for it. An unknown outcome
  # keeps the files, and a committed identity keeps them too.
  defp acceptance_outcome(error, reference) do
    if uncertain?(error) do
      %{
        status: :uncertain,
        field_errors: [],
        messages: ["The outcome of the upload is unknown."],
        reselect: true
      }
    else
      cleanup_rejected(reference, error)

      %{
        status: :rejected,
        field_errors: acceptance_errors(error),
        messages: acceptance_messages(error),
        reselect: true
      }
    end
  end

  defp cleanup_rejected(reference, error) do
    if rejected_before_action?(error) do
      _result = AcceptStagedUpload.cleanup_rejected_source(reference)
    end

    :ok
  end

  # An argument that the action never received is refused before the
  # action runs, so the action's own cleanup never reached the staged
  # source.
  defp rejected_before_action?(%Ash.Error.Invalid{errors: errors}) do
    errors != [] and Enum.all?(errors, &match?(%Ash.Error.Changes.InvalidArgument{}, &1))
  end

  defp rejected_before_action?(_error), do: false

  defp uncertain?(%Ash.Error.Unknown{}), do: true
  defp uncertain?(%Ash.Error.Framework{}), do: true
  defp uncertain?(_error), do: false

  defp acceptance_errors(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.flat_map(fn
      %{field: field} when field in [:title, :author, :series, :source_url] ->
        [{field, {acceptance_message(field), []}}]

      _error ->
        []
    end)
    |> Enum.uniq()
  end

  defp acceptance_errors(_error), do: []

  defp acceptance_messages(%Ash.Error.Invalid{errors: errors}) do
    messages =
      errors
      |> Enum.flat_map(fn
        %{field: field} when field in [:title, :author, :series, :source_url] ->
          [acceptance_message(field)]

        _error ->
          []
      end)
      |> Enum.uniq()

    if messages == [], do: ["The upload was not accepted."], else: messages
  end

  defp acceptance_messages(_error), do: ["The upload was not accepted."]

  defp acceptance_message(:title), do: "The title was not accepted."
  defp acceptance_message(:author), do: "The author was not accepted."
  defp acceptance_message(:series), do: "The series was not accepted."
  defp acceptance_message(:source_url), do: "The source details were not accepted."

  # A file that could not be staged is refused with a fixed message. The
  # reason of the storage module never reaches the page.
  defp staging_outcome(reason) do
    refused_outcome([], [staging_message(reason)])
  end

  defp staging_message(:unsupported_format),
    do: "That file type is not supported. Choose an MP3 or M4A file."

  defp staging_message(:upload_too_large), do: "That file is larger than the upload limit."

  defp staging_message(:empty_upload), do: "That file is empty."

  defp staging_message(:invalid_media), do: "That file is not a valid MP3 or M4A recording."

  defp staging_message(:invalid_filename), do: "That file name cannot be used."

  defp staging_message(:invalid_upload), do: "That file could not be read."

  defp staging_message(:storage_not_configured), do: "Uploads are not available on this server."

  defp staging_message(:invalid_metadata_labels), do: "The title or the author cannot be used."

  defp staging_message(:staging_failed),
    do: "That file could not be stored as an MP3 or M4A recording."

  defp staging_message(reason) when reason in [:unsafe_storage_root, :unsafe_path, :unsafe_file],
    do: "That file could not be stored safely."

  defp staging_message(:reservation_exhausted), do: "That file could not be reserved."

  defp staging_message(_reason), do: "That file could not be stored."

  defp refused_outcome(field_errors, messages) do
    %{status: :rejected, field_errors: field_errors, messages: messages, reselect: false}
  end

  defp refuse(socket, metadata, field_errors, messages) do
    socket
    |> assign(:status, :rejected)
    |> assign(:messages, messages)
    # The file of the form was not consumed, so it does not have to be
    # chosen again.
    |> assign(:reselect, false)
    |> put_form(metadata, field_errors)
  end

  defp put_form(socket, metadata, field_errors) do
    assign(socket,
      metadata: metadata,
      form: to_form(metadata, as: "import", errors: field_errors),
      field_errors: field_errors
    )
  end

  # The accepted file types and the upload limit come from the backend's own
  # upload allowlist and its configured limit.
  defp accepted_extensions do
    Enum.map(UploadFormats.all(), & &1.extension)
  end

  defp byte_limit do
    config = Application.get_env(:sound_shelf, Storage, [])

    case Keyword.get(config, :max_upload_bytes, @default_byte_limit) do
      limit when is_integer(limit) and limit > 0 -> limit
      _other -> @default_byte_limit
    end
  end

  defp upload_guidance do
    formats =
      Enum.map_join(
        UploadFormats.all(),
        " or ",
        &(&1.extension |> String.trim_leading(".") |> String.upcase())
      )

    "Choose one #{formats} file, up to #{byte_limit_text(byte_limit())}."
  end

  defp byte_limit_text(bytes) when bytes >= 1_073_741_824,
    do: "#{div(bytes, 1_073_741_824)} GB"

  defp byte_limit_text(bytes) when bytes >= 1_048_576, do: "#{div(bytes, 1_048_576)} MB"

  defp byte_limit_text(bytes) when bytes >= 1024, do: "#{div(bytes, 1024)} kB"

  defp byte_limit_text(bytes), do: "#{bytes} bytes"

  defp upload_error_text(:too_large), do: "That file is larger than the upload limit."
  defp upload_error_text(:not_accepted), do: "That file type is not supported."
  defp upload_error_text(:too_many_files), do: "Choose only one file."
  defp upload_error_text(_error), do: "That file could not be uploaded."

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p><.link href={~p"/audiobooks"} class="link">Back to library</.link></p>

      <h1 class="text-xl font-semibold">New import</h1>
      <p class="text-sm text-base-content/70">
        Upload one audiobook file. Nothing is imported until you accept the upload.
      </p>

      <div :if={@messages != []} id="import-messages" role="alert" class="alert alert-error">
        <div class="min-w-0">
          <p class="font-medium">The upload was not accepted.</p>
          <ul class="list-disc pl-4">
            <li :for={message <- @messages}>{message}</li>
          </ul>
          <p :if={@reselect}>Select the file again and submit the upload.</p>
        </div>
      </div>

      <div
        :if={@status == :pending}
        id="import-status"
        role="status"
        class="text-sm text-base-content/70"
      >
        The upload is being accepted. Keep this page open.
      </div>

      <div :if={@status == :uncertain} id="import-status" role="alert" class="alert alert-warning">
        <div class="min-w-0">
          <p class="font-medium">The outcome of the upload is unknown.</p>
          <p>
            The uploaded file was kept and nothing is retried on its own. Check the library
            before uploading the file again.
          </p>
          <.link navigate={~p"/audiobooks"} class="link">Open the library</.link>
        </div>
      </div>

      <.form
        for={@form}
        id="import-form"
        phx-change="validate"
        phx-submit="submit"
        class="mt-4 space-y-2"
      >
        <.input field={@form[:title]} label="Title" required />
        <.input field={@form[:author]} label="Author" required />
        <.input field={@form[:series]} label="Series (optional)" />
        <.input field={@form[:source_url]} label="Source details URL (optional)" />

        <div class="fieldset mb-2">
          <label for={@upload_ref}>Audio file</label>
          <.live_file_input upload={@uploads.audio} class="file-input file-input-bordered w-full" />
          <p class="text-sm text-base-content/70">{upload_guidance()}</p>
          <p :for={error <- upload_errors(@uploads.audio)} class="text-sm text-error">
            {upload_error_text(error)}
          </p>
          <div :for={entry <- @uploads.audio.entries} class="min-w-0">
            <p class="text-sm break-words">{entry.client_name}</p>
            <p :for={error <- upload_errors(@uploads.audio, entry)} class="text-sm text-error">
              {upload_error_text(error)}
            </p>
          </div>
        </div>

        <.button type="submit" variant="primary" disabled={@accepting}>Accept upload</.button>
      </.form>
    </Layouts.app>
    """
  end
end
