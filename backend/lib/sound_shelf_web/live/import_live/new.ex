defmodule SoundShelfWeb.ImportLive.New do
  @moduledoc """
  The explicit approval of one audiobook import.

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
  because an unknown outcome is never replayed on its own and is never
  refused either.

  The source details are stored as text. Nothing in this view ever reads
  or fetches them.

  The form approves an HLS import as well. The approved metadata and the
  playlist URL are checked by the domain, the identity of the import is
  reserved on the server, and the audiobook is accepted through the
  domain's own action. Nothing in the form chooses the identity, the
  directory or the storage of the import.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.Audiobook.Changes.AcceptHlsImport
  alias SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload
  alias SoundShelf.Media.UploadFormats
  alias SoundShelf.Storage

  @upload :audio
  @metadata_fields ~w(title author series source_url cover_image_url playlist_url)
  @default_byte_limit 1_073_741_824
  @page_title "New import"

  # The upload options are one narrow entry of the session. The session is
  # signed server data, so a client cannot choose the storage root or the
  # upload limit, and the options never reach the page, the form or a job.
  @session_key "upload_storage"

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    options = upload_options(session)
    limit = upload_limit(options)

    socket = put_in(socket.private[:upload_storage], options)

    socket =
      socket
      |> assign(:page_title, @page_title)
      |> assign(:mode, "upload")
      |> assign(:messages, [])
      |> assign(:status, nil)
      |> assign(:reselect, false)
      |> assign(:accepting, false)
      |> assign(:upload_limit, limit)
      |> put_form(%{"playlist_url" => ""}, "upload")
      |> allow_upload(@upload,
        accept: accepted_extensions(),
        max_entries: 1,
        max_file_size: limit
      )

    # The reference of the upload names its file input, so the label of the
    # file field points at the input.
    {:ok, assign(socket, :upload_ref, socket.assigns.uploads[@upload].ref)}
  end

  @impl Phoenix.LiveView
  def handle_event("validate", %{"import" => params}, socket) when is_map(params) do
    # A pending acceptance keeps the snapshot it started with, so an edit
    # that arrives while it runs cannot change what is accepted.
    if socket.assigns.accepting do
      {:noreply, socket}
    else
      mode = if params["mode"] == "hls", do: "hls", else: "upload"
      prior = socket.assigns.metadata

      submitted =
        params
        |> Map.take(@metadata_fields)
        |> Enum.filter(fn {_key, value} -> is_binary(value) end)
        |> Map.new()

      metadata = Map.merge(prior, submitted)

      {:noreply, socket |> assign(:mode, mode) |> put_form(metadata, mode)}
    end
  end

  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("submit", params, socket) do
    # The acceptance is pending, so a second submission is ignored instead
    # of starting a second import. The pending acceptance keeps its own
    # status, so a repeated activation never looks like a refusal.
    if socket.assigns.accepting do
      {:noreply, socket}
    else
      mode = get_in(params, ["import", "mode"]) || socket.assigns.mode
      mode = if mode == "hls", do: "hls", else: "upload"
      socket |> assign(:mode, mode) |> submit_mode(params, mode)
    end
  end

  defp submit_mode(socket, params, mode) do
    case validate(socket, params, mode) do
      {:ok, metadata, accepted} ->
        accept_mode(socket, metadata, accepted, mode)

      {:error, metadata, form, messages} ->
        {:noreply, refuse(socket, metadata, form, messages)}
    end
  end

  # An HLS import is accepted the same way an upload is: the submission is
  # answered first, and the acceptance runs after it. The metadata of the
  # snapshot is the approved input, and the file of the inactive upload
  # mode is never read, consumed or staged.
  defp accept_mode(socket, metadata, accepted, "hls") do
    socket =
      socket
      |> assign(:metadata, metadata)
      |> assign(:accepted, accepted)
      |> assign(:mode, "hls")
      |> assign(:messages, [])
      |> assign(:status, :pending)
      |> assign(:reselect, false)
      |> assign(:accepting, true)
      |> put_form(metadata, "hls")

    send(self(), :accept_hls)
    {:noreply, socket}
  end

  defp accept_mode(socket, metadata, accepted, "upload") do
    socket =
      socket
      |> assign(:metadata, metadata)
      |> assign(:accepted, accepted)
      |> assign(:mode, "upload")
      |> assign(:messages, [])
      |> assign(:status, :pending)
      |> assign(:reselect, false)
      |> assign(:accepting, true)
      |> put_form(metadata, "upload")

    send(self(), :accept_upload)
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info(:accept_upload, socket) do
    case accept(socket) do
      {:ok, audiobook} ->
        {:noreply, push_navigate(socket, to: ~p"/audiobooks/#{audiobook.id}")}

      {:error, outcome} ->
        {:noreply, refused_acceptance(socket, outcome)}
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:accept_hls, socket) do
    case accept_hls(socket) do
      {:ok, audiobook} ->
        {:noreply, push_navigate(socket, to: ~p"/audiobooks/#{audiobook.id}")}

      {:error, outcome} ->
        {:noreply, refused_acceptance(socket, outcome)}
    end
  end

  # A refused acceptance keeps the metadata of the snapshot, so the form
  # can be corrected without typing the approved details again.
  defp refused_acceptance(socket, outcome) do
    mode = socket.assigns.mode
    params = Map.put(socket.assigns.metadata, "mode", mode)

    form =
      mode
      |> import_form(params)
      |> AshPhoenix.Form.validate(params)
      |> with_acceptance_errors(outcome.field_errors)

    socket
    |> assign(:accepting, false)
    |> assign(:status, outcome.status)
    |> assign(:reselect, outcome.reselect)
    |> assign(:form, to_form(form))
    |> assign(:messages, outcome.messages)
  end

  # The field errors of a refused acceptance land on the fields they name,
  # so the fields and the summary of the page always agree.
  defp with_acceptance_errors(form, field_errors) do
    Enum.reduce(field_errors, form, fn {field, message_vars}, form ->
      changeset =
        Ash.Changeset.add_error(form.source,
          field: field,
          message: elem(message_vars, 0)
        )

      %{form | source: changeset, errors: Map.put(form.errors, field, [message_vars])}
    end)
  end

  # The metadata and the file are checked before anything is staged, so a
  # refused submission never leaves a file behind.
  defp validate(socket, params, mode) do
    metadata_result = validate_metadata(params, mode, socket.assigns.metadata)
    file_result = if mode == "upload", do: validate_upload(socket), else: :ok

    case {metadata_result, file_result} do
      {{:ok, metadata, accepted}, :ok} ->
        {:ok, metadata, accepted}

      {{:ok, metadata, _accepted}, {:error, message}} ->
        {:error, metadata, nil, [message]}

      {{:error, metadata, form, messages}, :ok} ->
        {:error, metadata, form, messages}

      {{:error, metadata, form, messages}, {:error, message}} ->
        {:error, metadata, form, messages ++ [message]}
    end
  end

  # The submitted metadata is kept, so a refused form can be corrected
  # without typing the approved details again. The mode's own action casts
  # and validates it; the private source of the acceptance stays absent
  # until the explicit approval.
  defp validate_metadata(params, mode, retained) do
    case Map.get(params, "import", %{}) do
      submitted when is_map(submitted) ->
        merged = Map.merge(retained, Map.delete(submitted, "mode"))
        active = active_metadata(merged, mode)
        form = import_form(mode)

        cond do
          unknown_fields?(active, form) ->
            {:error, display_metadata(merged), nil, ["The form contained a field that is not part of an upload."]}

          not text_fields?(active) ->
            {:error, display_metadata(merged), nil, ["The metadata of an upload must be text."]}

          true ->
            validate_form(form, merged, active, mode)
        end

      _other ->
        {:error, %{}, nil, ["The upload form could not be read."]}
    end
  end

  # The domain's own action casts and validates the public metadata. Its
  # one expected error before the approval is the private source argument
  # it never received yet; any other error refuses the submission.
  defp validate_form(form, merged, active, mode) do
    {_action, expected} = import_action(mode)
    display = display_metadata(merged)
    validated = AshPhoenix.Form.validate(form, Map.put(display, "mode", mode))

    if expected_source_only?(validated, expected) do
      {:ok, display_metadata(active), accepted_metadata(validated)}
    else
      {:error, display, validated, presented_messages(validated)}
    end
  end

  # Only the required error of the private source argument is expected
  # before the approval: the staged source or the reservation is supplied
  # afterwards, so its absence is never a defect of the metadata.
  defp expected_source_only?(form, expected) do
    form.source.errors
    |> List.wrap()
    |> Enum.all?(fn
      %Ash.Error.Changes.Required{resource: Audiobook, type: :argument, field: field} ->
        field == expected

      _error ->
        false
    end)
  end

  # The cast metadata of the action is the approved input: private
  # arguments never come from the form, so the domain's own action gets
  # exactly the attributes it accepts, with their cast values.
  defp accepted_metadata(form) do
    form.source.attributes
    |> Map.take(public_attributes(form))
    |> Enum.reject(fn {_field, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp presented_messages(form) do
    form |> AshPhoenix.Form.errors() |> Enum.map(fn {_field, message} -> message end)
  end

  # The public inputs of the mode's action are the only fields the form
  # accepts, so a submitted key that is not one of them is refused. Private
  # arguments are never public input.
  defp unknown_fields?(metadata, form) do
    allowed = allowed_fields(form)

    metadata
    |> Map.keys()
    |> Enum.any?(&(to_string(&1) not in allowed))
  end

  defp allowed_fields(form) do
    arguments =
      form
      |> AshPhoenix.Form.arguments()
      |> Enum.map(& &1.name)

    Enum.map(public_attributes(form) ++ arguments ++ [:mode], &to_string/1)
  end

  defp public_attributes(form) do
    form
    |> AshPhoenix.Form.attributes()
    |> Enum.map(& &1.name)
  end

  # The submitted keys decide whether the form is known, and only known text
  # fields are shown again. A value that is not text is never shown, so a
  # malformed form cannot reach the page. Only the playlist is tied to one
  # source: the other fields, the source details included, are shared.
  defp active_metadata(metadata, "upload"), do: Map.delete(metadata, "playlist_url")
  defp active_metadata(metadata, "hls"), do: metadata

  defp text_fields?(metadata) do
    Enum.all?(metadata, fn {_key, value} -> is_binary(value) end)
  end

  # Only the known fields are shown again, and a malformed value is shown as
  # an empty field instead of being turned into text.
  defp display_metadata(metadata) do
    metadata = Map.new(metadata, fn {key, value} -> {to_string(key), value} end)

    Enum.reduce(@metadata_fields, %{}, fn field, displayed ->
      case Map.get(metadata, field) do
        value when is_binary(value) -> Map.put(displayed, field, String.trim(value))
        _malformed -> Map.put(displayed, field, "")
      end
    end)
  end

  # The import form belongs to the mode's own action. Its private source
  # argument stays absent until the explicit approval, so its one expected
  # error is hidden from the page.
  defp import_form(mode) do
    import_form(mode, %{})
  end

  defp import_form(mode, params) do
    {action, _expected} = import_action(mode)

    Audiobook
    |> AshPhoenix.Form.for_create(action,
      domain: Library,
      as: "import",
      params: params,
      transform_errors: &transform_metadata_error(&1, &2, mode)
    )
  end

  defp import_action("hls"), do: {:accept_hls, :reservation}
  defp import_action(_mode), do: {:accept_upload, :staged_source}

  # The private source argument of the mode's action is required only at
  # the acceptance itself. Before the approval its absence is expected, so
  # the error never reaches the page; every other error keeps its own
  # message.
  defp transform_metadata_error(_source, error, mode) do
    {_action, expected} = import_action(mode)

    case error do
      %Ash.Error.Changes.Required{resource: Audiobook, type: :argument, field: ^expected} ->
        []

      error ->
        error
    end
  end

  defp cover_url_describedby(%Phoenix.HTML.FormField{errors: []}), do: "cover-url-guidance"
  defp cover_url_describedby(_field), do: "cover-url-guidance cover-url-error"

  # The errors of a field are rendered with the id of the field and the
  # index of the error, so the field points at the messages that belong to
  # it.
  defp field_describedby(%Phoenix.HTML.FormField{id: id, errors: errors}) do
    case Enum.with_index(errors) do
      [] ->
        nil

      indexed ->
        Enum.map_join(indexed, " ", fn {_error, index} -> "#{id}-error-#{index}" end)
    end
  end

  defp field_describedby(_field), do: nil

  # The invalid state is a word, so the browser reads it as the state it
  # is and not as an empty attribute.
  defp field_invalid(%Phoenix.HTML.FormField{errors: errors}) when errors != [], do: "true"
  defp field_invalid(_field), do: "false"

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
    options = socket.private[:upload_storage] || %{}

    results =
      consume_uploaded_entries(socket, @upload, fn %{path: path}, entry ->
        {:ok, stage_and_accept(path, entry.client_name, socket.assigns.accepted, options)}
      end)

    case results do
      [{:ok, audiobook}] -> {:ok, audiobook}
      [{:error, outcome}] -> {:error, outcome}
      [] -> {:error, refused_outcome([], ["Choose one audio file to upload."])}
    end
  end

  # An HLS import reserves its identity before the record is accepted, so
  # the record owns a server-owned identity and a server-owned directory.
  # The reservation and the acceptance use the same root, and the
  # acceptance cleans the reservation up when it is refused.
  defp accept_hls(socket) do
    options = socket.private[:upload_storage] || %{}
    accepted = socket.assigns.accepted

    case reserve(accepted, options) do
      {:ok, reservation} ->
        case accept_hls_import(accepted, reservation, options) do
          {:ok, audiobook} -> {:ok, audiobook}
          {:error, error} -> {:error, hls_outcome(error, reservation, options)}
        end

      {:error, reason} ->
        {:error, reservation_outcome(reason)}
    end
  end

  # The reservation is made from the approved title and author, on the
  # root of the session when it names one, and on the configured root
  # otherwise.
  defp reserve(accepted, options) do
    labels = %{author: accepted[:author], title: accepted[:title]}

    Storage.reserve_audiobook(labels, reserve_options(options))
  end

  defp reserve_options(options) do
    case Map.get(options, :root) do
      root when is_binary(root) -> [root: root]
      _other -> []
    end
  end

  # The audiobook is accepted through the domain's own action, with the
  # reservation and the storage root as its private arguments.
  defp accept_hls_import(accepted, reservation, options) do
    arguments =
      %{reservation: reservation}
      |> maybe_put(:storage_root, Map.get(options, :root))

    Library.accept_hls(accepted, private_arguments: arguments)
  end

  # A known rejection is refused input, so nothing was committed. The
  # action removes the reservation for a rejection it reached. A rejection
  # it never reached leaves the reservation behind, and the trusted caller
  # runs the domain's one cleanup path for it. An unknown outcome keeps the
  # reservation, so it is never replayed blindly.
  defp hls_outcome(error, reservation, options) do
    if uncertain?(error) do
      %{
        status: :uncertain,
        field_errors: [],
        messages: [],
        reselect: false
      }
    else
      cleanup_rejected_reservation(reservation, error, options)

      %{
        status: :rejected,
        field_errors: acceptance_errors(error),
        messages: acceptance_messages(error, "hls"),
        reselect: false
      }
    end
  end

  # An argument that the action never received is refused before the
  # action runs, so the action's own cleanup never reached the
  # reservation.
  defp cleanup_rejected_reservation(reservation, error, options) do
    if rejected_before_action?(error) do
      _result =
        AcceptHlsImport.cleanup_rejected_reservation(reservation,
          root: Map.get(options, :root)
        )
    end

    :ok
  end

  # A storage that cannot hold the reservation is refused before the
  # acceptance starts, so nothing was committed and no file was consumed.
  defp reservation_outcome(reason) do
    %{
      status: :rejected,
      field_errors: [],
      messages: [reservation_message(reason)],
      reselect: false
    }
  end

  defp reservation_message(:storage_not_configured),
    do: "Storage is not available on this server."

  defp reservation_message(:unsafe_storage_root),
    do: "Storage is not available on this server."

  defp reservation_message(:invalid_metadata_labels),
    do: "The title or the author cannot be used."

  defp reservation_message(:reservation_exhausted),
    do: "The import could not be reserved."

  defp reservation_message(_reason), do: "The import could not be stored."

  defp stage_and_accept(path, client_name, accepted, options) do
    upload = %{path: path, filename: client_name}
    labels = %{title: accepted[:title], author: accepted[:author]}

    case Storage.stage_upload(upload, labels, storage_options(options)) do
      {:ok, reference} ->
        case accept_upload(accepted, reference, options) do
          {:ok, audiobook} -> {:ok, audiobook}
          {:error, error} -> {:error, acceptance_outcome(error, reference, options)}
        end

      {:error, reason} ->
        {:error, staging_outcome(reason)}
    end
  end

  # The audiobook is accepted through the domain's own action, with the
  # staged reference as its private argument.
  defp accept_upload(accepted, reference, options) do
    arguments =
      %{staged_source: reference}
      |> maybe_put(:storage_root, Map.get(options, :root))

    Library.accept_upload(accepted, private_arguments: arguments)
  end

  defp maybe_put(metadata, _field, nil), do: metadata
  defp maybe_put(metadata, field, value), do: Map.put(metadata, field, value)

  # A known rejection is refused input, so nothing was committed. The
  # action removes the staged source for a rejection it reached. A
  # rejection it never reached leaves the source behind, and the trusted
  # caller runs the domain's one cleanup path for it. An unknown outcome
  # keeps the files, and a committed identity keeps them too.
  defp acceptance_outcome(error, reference, options) do
    if uncertain?(error) do
      # The outcome is unknown, so the upload is neither refused nor
      # replayed. The page only says that the file was kept and where the
      # library is.
      %{
        status: :uncertain,
        field_errors: [],
        messages: [],
        reselect: false
      }
    else
      cleanup_rejected(reference, error, options)

      %{
        status: :rejected,
        field_errors: acceptance_errors(error),
        messages: acceptance_messages(error, "upload"),
        reselect: true
      }
    end
  end

  defp cleanup_rejected(reference, error, options) do
    if rejected_before_action?(error) do
      _result =
        AcceptStagedUpload.cleanup_rejected_source(reference, root: Map.get(options, :root))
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

  # The errors of the accepted fields are derived once, so the fields of
  # the form and the summary of the page always agree.
  defp acceptance_field_errors(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.flat_map(fn
      %{field: field}
      when field in [:title, :author, :series, :source_url, :cover_image_url, :playlist_url] ->
        [{field, acceptance_message(field)}]

      _error ->
        []
    end)
    |> Enum.uniq()
  end

  defp acceptance_field_errors(_error), do: []

  defp acceptance_errors(error) do
    error
    |> acceptance_field_errors()
    |> Enum.map(fn {field, message} -> {field, {message, []}} end)
  end

  defp acceptance_messages(error, mode) do
    case acceptance_field_errors(error) do
      [] -> [rejected_message(mode)]
      field_errors -> Enum.map(field_errors, fn {_field, message} -> message end)
    end
  end

  defp acceptance_message(:title), do: "The title was not accepted."
  defp acceptance_message(:author), do: "The author was not accepted."
  defp acceptance_message(:series), do: "The series was not accepted."
  defp acceptance_message(:source_url), do: "The source details were not accepted."
  defp acceptance_message(:cover_image_url), do: "The cover URL was not accepted."
  defp acceptance_message(:playlist_url), do: "The playlist URL was not accepted."

  # A file that could not be staged is refused with a fixed message. The
  # reason of the storage module never reaches the page. The file was
  # already consumed, so it has to be chosen again.
  defp staging_outcome(reason) do
    %{status: :rejected, field_errors: [], messages: [staging_message(reason)], reselect: true}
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

  defp refuse(socket, metadata, form, messages) do
    socket
    |> assign(:status, :rejected)
    |> assign(:messages, messages)
    # The file of the form was not consumed, so it does not have to be
    # chosen again.
    |> assign(:reselect, false)
    |> put_refused_form(metadata, form)
  end

  defp put_refused_form(socket, metadata, nil) do
    put_form(socket, metadata, socket.assigns.mode)
  end

  defp put_refused_form(socket, metadata, %AshPhoenix.Form{} = form) do
    assign(socket, metadata: metadata, form: to_form(form))
  end

  # The mode is part of the form's submitted parameters, not the retained
  # metadata: the rendered select needs it to mark the active option, and
  # without a selected option a DOM patch can silently reset the visible
  # source back to the first one.
  defp put_form(socket, metadata, mode) do
    params = Map.put(metadata, "mode", mode)

    assign(socket,
      metadata: metadata,
      form: to_form(import_form(mode, params))
    )
  end

  # The upload options are one narrow entry of the signed session. Without
  # the entry the view uses the configured storage and the configured
  # limit.
  defp upload_options(session) when is_map(session) do
    case Map.get(session, @session_key) do
      options when is_map(options) ->
        %{root: root_option(options), max_upload_bytes: limit_option(options)}

      _other ->
        %{}
    end
  end

  defp upload_options(_session), do: %{}

  defp root_option(options) do
    case Map.get(options, "root") do
      root when is_binary(root) and root != "" ->
        if Path.type(root) == :absolute, do: Path.expand(root), else: nil

      _other ->
        nil
    end
  end

  defp limit_option(options) do
    case Map.get(options, "max_upload_bytes") do
      limit when is_integer(limit) and limit > 0 -> limit
      _other -> nil
    end
  end

  # The upload limit comes from the options of the session when they name
  # one, and from the configuration of the backend otherwise.
  defp upload_limit(options) do
    case Map.get(options, :max_upload_bytes) || configured_limit() do
      limit when is_integer(limit) and limit > 0 -> limit
      _other -> @default_byte_limit
    end
  end

  defp configured_limit do
    :sound_shelf
    |> Application.get_env(Storage, [])
    |> Keyword.get(:max_upload_bytes)
  end

  # The staging uses the root of the session when it names one, and the
  # configured root otherwise.
  defp storage_options(options) do
    [
      {:root, Map.get(options, :root)},
      {:max_upload_bytes, upload_limit(options)}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The accepted file types and the upload limit come from the backend's own
  # upload allowlist and its configured limit.
  defp accepted_extensions do
    Enum.map(UploadFormats.all(), & &1.extension)
  end

  defp upload_guidance(limit) do
    formats =
      Enum.map_join(
        UploadFormats.all(),
        " or ",
        &(&1.extension |> String.trim_leading(".") |> String.upcase())
      )

    "Choose one #{formats} file, up to #{byte_limit_text(limit)}."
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

  # The page names the source it works on, so an HLS import never speaks
  # about an upload.
  defp rejected_message("hls"), do: "The import was not accepted."
  defp rejected_message(_mode), do: "The upload was not accepted."

  defp pending_text("hls"), do: "The import is being accepted. Keep this page open."
  defp pending_text(_mode), do: "The upload is being accepted. Keep this page open."

  defp uncertain_title("hls"), do: "The outcome of the import is unknown."
  defp uncertain_title(_mode), do: "The outcome of the upload is unknown."

  defp uncertain_text("hls"),
    do:
      "The reserved identity was kept and nothing is retried on its own. Check the library before submitting the import again."

  defp uncertain_text(_mode),
    do:
      "The uploaded file was kept and nothing is retried on its own. Check the library before uploading the file again."

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p><.link href={~p"/audiobooks"} class="link">Back to library</.link></p>

      <h1 class="text-xl font-semibold">New import</h1>
      <p class="text-sm text-base-content/70">
        Upload one audiobook file or approve one HLS playlist. Nothing is imported until you
        accept it.
      </p>

      <div :if={@messages != []} id="import-messages" role="alert" class="alert alert-error">
        <div class="min-w-0">
          <p class="font-medium">{rejected_message(@mode)}</p>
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
        {pending_text(@mode)}
      </div>

      <div :if={@status == :uncertain} id="import-status" role="alert" class="alert alert-warning">
        <div class="min-w-0">
          <p class="font-medium">{uncertain_title(@mode)}</p>
          <p>{uncertain_text(@mode)}</p>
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
        <.input
          field={@form[:mode]}
          type="select"
          label="Source"
          options={[{"Local upload", "upload"}, {"HLS playlist", "hls"}]}
        />
        <.input
          field={@form[:title]}
          label="Title"
          required
          aria-describedby={field_describedby(@form[:title])}
          aria-invalid={field_invalid(@form[:title])}
        />
        <.input
          field={@form[:author]}
          label="Author"
          required
          aria-describedby={field_describedby(@form[:author])}
          aria-invalid={field_invalid(@form[:author])}
        />
        <.input field={@form[:series]} label="Series (optional)" />
        <.input field={@form[:source_url]} label="Source details URL (optional)" />
        <.input
          field={@form[:cover_image_url]}
          label="Cover image URL (optional)"
          type="url"
          maxlength="2048"
          error_id="cover-url-error"
          aria-describedby={cover_url_describedby(@form[:cover_image_url])}
          aria-invalid={field_invalid(@form[:cover_image_url])}
        />
        <p id="cover-url-guidance" class="text-sm text-base-content/70">
          Use an HTTPS image URL, up to 2048 characters. The image is fetched only after you accept the import.
        </p>

        <div class="fieldset mb-2">
          <.input
            field={@form[:playlist_url]}
            label="Playlist URL"
            type="url"
            required={@mode == "hls"}
            disabled={@mode != "hls"}
            aria-describedby={field_describedby(@form[:playlist_url])}
            aria-invalid={field_invalid(@form[:playlist_url])}
          />
          <p class="text-sm text-base-content/70">
            The playlist URL is saved with the import. The playlist itself is fetched only
            after you accept the import.
          </p>
        </div>

        <div class="fieldset mb-2">
          <label for={@upload_ref}>Audio file</label>
          <.live_file_input
            upload={@uploads.audio}
            class="file-input file-input-bordered w-full"
            disabled={@mode != "upload"}
            aria-describedby="audio-file-guidance"
          />
          <p id="audio-file-guidance" class="text-sm text-base-content/70">
            {upload_guidance(@upload_limit)}
          </p>
          <p
            :if={@mode == "hls" and @uploads.audio.entries != []}
            class="text-sm text-base-content/70"
          >
            Selected files are ignored for HLS. Switch back to upload mode to use them.
          </p>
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

        <.button type="submit" variant="primary" disabled={@accepting}>
          {if @mode == "hls", do: "Accept import", else: "Accept upload"}
        </.button>
      </.form>
    </Layouts.app>
    """
  end
end
