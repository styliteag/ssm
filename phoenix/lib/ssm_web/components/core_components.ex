defmodule SsmWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  augmented with daisyUI, a Tailwind CSS plugin that provides UI components
  and themes. Here are useful references:

    * [daisyUI](https://daisyui.com/docs/intro/) - a good place to get
      started and see the available components.

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://phoenix-live-view.hexdocs.pm/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: SsmWeb.Gettext

  alias Phoenix.LiveView.JS

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash
        id="welcome-back"
        kind={:info}
        phx-mounted={show("#welcome-back") |> JS.remove_attribute("hidden")}
        hidden
      >
        Welcome Back!
      </.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :warning, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      role="alert"
      class="toast toast-top toast-end z-50"
      {@rest}
    >
      <div class={[
        "alert w-96 max-w-[calc(100vw-2rem)] text-wrap [overflow-wrap:anywhere]",
        @kind == :info && "alert-info",
        @kind == :warning && "alert-warning",
        @kind == :error && "alert-error"
      ]}>
        <.icon :if={@kind == :info} name="hero-information-circle" class="size-5 shrink-0" />
        <.icon
          :if={@kind == :warning}
          name="hero-exclamation-triangle"
          class="size-5 shrink-0"
        />
        <.icon :if={@kind == :error} name="hero-exclamation-circle" class="size-5 shrink-0" />
        <div>
          <p :if={@title} class="font-semibold">{@title}</p>
          <p>{msg}</p>
        </div>
        <div class="flex-1" />
        <button type="button" class="group self-start cursor-pointer" aria-label={gettext("close")}>
          <.icon name="hero-x-mark" class="size-5 opacity-40 group-hover:opacity-70" />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global, include: ~w(href navigate patch method download name value disabled)
  attr :class, :any
  attr :variant, :string, values: ~w(primary)
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    variants = %{"primary" => "btn-primary", nil => "btn-primary btn-soft"}

    assigns =
      assign_new(assigns, :class, fn ->
        ["btn", Map.fetch!(variants, assigns[:variant])]
      end)

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@class} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as radio, are best
  written directly in your templates.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  ```

  ## Select type

  When using `type="select"`, you must pass the `options` and optionally
  a `value` to mark which option should be preselected.

  ```heex
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```

  For more information on what kind of data can be passed to `options` see
  [`options_for_select`](https://phoenix-html.hexdocs.pm/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"

  attr :searchable, :boolean,
    default: false,
    doc:
      "select only: a search field above it (hook SelectSearch) and options sorted by label, " <>
        "also inside option groups; needs an id"

  attr :sort, :boolean, default: true, doc: "searchable selects: sort the options by label"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"

  attr :rest, :global,
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class="label">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={@class || "checkbox checkbox-sm"}
            {@rest}
          />{@label}
        </span>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # one choice: a combobox (hook Combobox); the native select, visually hidden,
  # still holds the value and carries phx-change and the other attributes
  def input(%{type: "select", searchable: true, multiple: false} = assigns) do
    assigns =
      assign(
        assigns,
        :options,
        if(assigns.sort, do: sort_options(assigns.options), else: assigns.options)
      )

    ~H"""
    <div id={"#{@id}-picker"} class="fieldset relative mb-2" phx-hook="Combobox">
      <label :if={@label} for={"#{@id}-combobox"} class="label mb-1">{@label}</label>
      <input
        id={"#{@id}-combobox"}
        type="text"
        role="combobox"
        data-combobox-input
        phx-update="ignore"
        autocomplete="off"
        aria-invalid={@errors != [] && "true"}
        aria-autocomplete="list"
        aria-expanded="false"
        aria-controls={"#{@id}-list"}
        placeholder={@prompt || "Type to search…"}
        class={["input w-full", @errors != [] && "input-error"]}
      />
      <ul
        id={"#{@id}-list"}
        role="listbox"
        data-combobox-list
        phx-update="ignore"
        class="menu absolute top-full z-30 mt-1 hidden max-h-64 w-full flex-nowrap overflow-auto rounded-box border border-base-300 bg-base-100 p-1 shadow-lg"
      >
      </ul>
      <select
        id={@id}
        name={@name}
        class="sr-only"
        tabindex="-1"
        aria-hidden="true"
        {@rest}
      >
        <option :if={@prompt} value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "select", searchable: true} = assigns) do
    assigns =
      assign(
        assigns,
        :options,
        if(assigns.sort, do: sort_options(assigns.options), else: assigns.options)
      )

    ~H"""
    <div id={"#{@id}-picker"} class="fieldset mb-2" phx-hook="SelectSearch">
      <label :if={@label} for={@id} class="label mb-1">{@label}</label>
      <input
        id={"#{@id}-search"}
        type="search"
        data-select-search
        phx-update="ignore"
        placeholder="Type to search…"
        aria-label={"Search #{@label || "options"}"}
        aria-controls={@id}
        autocomplete="off"
        class="input input-sm mb-1 w-full"
      />
      <select
        id={@id}
        name={@name}
        class={[@class || "w-full select", @errors != [] && (@error_class || "select-error")]}
        multiple={@multiple}
        {@rest}
      >
        <option :if={@prompt} value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <select
          id={@id}
          name={@name}
          aria-invalid={@errors != [] && "true"}
          class={[@class || "w-full select", @errors != [] && (@error_class || "select-error")]}
          multiple={@multiple}
          {@rest}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Phoenix.HTML.Form.options_for_select(@options, @value)}
        </select>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <textarea
          id={@id}
          name={@name}
          aria-invalid={@errors != [] && "true"}
          class={[
            @class || "w-full textarea",
            @errors != [] && (@error_class || "textarea-error")
          ]}
          {@rest}
        >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <input
          type={@type}
          name={@name}
          id={@id}
          value={Phoenix.HTML.Form.normalize_value(@type, @value)}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && @id && "#{@id}-errors"}
          class={[
            @class || "w-full input",
            @errors != [] && (@error_class || "input-error")
          ]}
          {@rest}
        />
      </label>
      <div :if={@errors != []} id={@id && "#{@id}-errors"}>
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  # aria-sort on a sortable column: the active one says its direction
  defp aria_sort({key, :asc}, key), do: "ascending"
  defp aria_sort({key, :desc}, key), do: "descending"
  defp aria_sort(_sort, _key), do: "none"

  defp sort_icon({key, :asc}, key), do: "hero-chevron-up"
  defp sort_icon({key, :desc}, key), do: "hero-chevron-down"
  defp sort_icon(_sort, _key), do: "hero-chevron-up-down"

  @doc """
  List/cards view switcher. Pushes a `view-mode` event with the chosen view.

      <.view_toggle id="hosts-view" view={@view} />
  """
  attr :id, :string, required: true
  attr :view, :string, required: true, doc: ~s(current view: "list" or "cards")

  def view_toggle(assigns) do
    ~H"""
    <div id={@id} class="join">
      <button
        id={"#{@id}-list"}
        type="button"
        class={["btn btn-sm join-item", @view == "list" && "btn-primary"]}
        phx-click="view-mode"
        phx-value-view="list"
        aria-pressed={to_string(@view == "list")}
      >
        <.icon name="hero-bars-3" class="size-4" /> List
      </button>
      <button
        id={"#{@id}-cards"}
        type="button"
        class={["btn btn-sm join-item", @view == "cards" && "btn-primary"]}
        phx-click="view-mode"
        phx-value-view="cards"
        aria-pressed={to_string(@view == "cards")}
      >
        <.icon name="hero-squares-2x2" class="size-4" /> Cards
      </button>
    </div>
    """
  end

  # Options by label, case-insensitive; option groups keep their order and
  # sort their own options.
  defp sort_options(options) do
    if Enum.all?(options, &group?/1) do
      Enum.map(options, fn {group, opts} -> {group, sort_options(opts)} end)
    else
      Enum.sort_by(options, &(&1 |> option_label() |> String.downcase()))
    end
  end

  defp group?({_label, opts}), do: is_list(opts)
  defp group?(_option), do: false

  defp option_label({label, _value}), do: to_string(label)
  defp option_label(label), do: to_string(label)

  # Helper used by inputs to generate form errors
  defp error(assigns) do
    ~H"""
    <p role="alert" class="mt-1.5 flex gap-2 items-start text-sm text-error">
      <.icon name="hero-exclamation-circle" class="size-5" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class="page-heading">
      <div class="min-w-0">
        <h1 class="text-2xl font-semibold tracking-tight sm:text-3xl">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="mt-1 max-w-prose text-sm text-base-content/70">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div :if={@actions != []} class="page-actions">
        {render_slot(@actions)}
      </div>
    </header>
    """
  end

  @doc """
  An empty list: why it is empty and the one next action (the `:action`
  slot: "New ..." when there is nothing yet, "Clear filters" when filters
  hide everything).
  """
  attr :id, :string, default: nil
  attr :icon, :string, default: "hero-inbox"
  slot :inner_block, required: true
  slot :action

  def empty_state(assigns) do
    ~H"""
    <div id={@id} class="empty-state">
      <.icon name={@icon} class="mb-3 size-8 text-primary" />
      <p class="opacity-70">{render_slot(@inner_block)}</p>
      <div :if={@action != []} class="mt-3 flex flex-wrap justify-center gap-2">
        {render_slot(@action)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a modal dialog. Render it conditionally (`:if={@form}`); it is
  always open while mounted. `on_cancel` fires on Esc and
  the ✕ button.

  ## Examples

      <.modal :if={@form} id="host-modal" on_cancel={JS.push("cancel")}>
        <:title>Edit host</:title>
        ...
      </.modal>
  """
  attr :id, :string, required: true
  attr :on_cancel, JS, default: %JS{}
  attr :box_class, :string, default: nil, doc: "extra classes for the modal box (e.g. max-w-3xl)"
  slot :title
  slot :inner_block, required: true

  def modal(assigns) do
    ~H"""
    <div id={@id} class="modal modal-open" phx-window-keydown={@on_cancel} phx-key="escape">
      <%!-- no close on a backdrop click: a stray click would drop the form --%>
      <div class="modal-backdrop bg-black/50" aria-hidden="true"></div>
      <.focus_wrap
        id={"#{@id}-box"}
        class={["modal-box", @box_class]}
        role="dialog"
        aria-modal="true"
        aria-labelledby={@title != [] && "#{@id}-title"}
        phx-mounted={JS.focus_first(to: "##{@id}-box")}
      >
        <h3 :if={@title != []} id={"#{@id}-title"} class="mb-4 pr-8 text-lg font-semibold">
          {render_slot(@title)}
        </h3>
        {render_slot(@inner_block)}
        <%!-- after the content in the DOM: focus_first lands on the first field --%>
        <button
          type="button"
          class="btn btn-circle btn-ghost btn-sm absolute top-2 right-2"
          phx-click={@on_cancel}
          aria-label={gettext("close")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </.focus_wrap>
    </div>
    """
  end

  @doc """
  Renders a table with generic styling.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="id">{user.id}</:col>
        <:col :let={user} label="username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"

  attr :sort, :any,
    default: nil,
    doc: "current sort as {key, :asc | :desc}; enables sort buttons on cols with a sort key"

  attr :sort_event, :string,
    default: "sort",
    doc: "event pushed when a sortable header is clicked"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
    attr :sort, :string, doc: "sort key for this column; omit for unsortable columns"
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table id={"#{@id}-table"} class="table table-zebra responsive-table" phx-hook="StickyHead">
      <thead>
        <tr>
          <th :for={col <- @col} aria-sort={col[:sort] && aria_sort(@sort, col[:sort])}>
            <button
              :if={col[:sort]}
              type="button"
              class="inline-flex cursor-pointer select-none items-center gap-1"
              phx-click={@sort_event}
              phx-value-key={col[:sort]}
            >
              {col[:label]}
              <.icon name={sort_icon(@sort, col[:sort])} class="size-3 opacity-60" />
            </button>
            <span :if={!col[:sort]}>{col[:label]}</span>
          </th>
          <th :if={@action != []}>
            <span class={if @id == "hosts", do: "sr-only lg:not-sr-only", else: "sr-only"}>{gettext(
              "Actions"
            )}</span>
          </th>
        </tr>
      </thead>
      <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
        <tr :for={row <- @rows} id={@row_id && @row_id.(row)}>
          <td
            :for={col <- @col}
            data-label={col[:label]}
            phx-click={@row_click && @row_click.(row)}
            class={@row_click && "hover:cursor-pointer"}
          >
            {render_slot(col, @row_item.(row))}
          </td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">
              <%= for action <- @action do %>
                {render_slot(action, @row_item.(row))}
              <% end %>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <ul class="list">
      <li :for={item <- @item} class="list-row">
        <div class="list-col-grow">
          <div class="font-bold">{item.title}</div>
          <div>{render_slot(item)}</div>
        </div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(SsmWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(SsmWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end

  @doc """
  Renders a UTC timestamp in the viewer's time zone (`SsmWeb.TimeZone`, the
  `:time_zone` assign of every LiveView) as `DD.MM.YYYY HH:MM`. The `title`
  carries the UTC value in ISO 8601.

  Accepts a `DateTime`, `NaiveDateTime` (assumed UTC), or unix seconds
  (the activity_log timestamp column).
  """
  attr :at, :any, required: true, doc: "DateTime | NaiveDateTime | unix seconds"
  attr :zone, :string, required: true, doc: "the viewer's zone, `@time_zone`"
  attr :fmt, :string, default: "datetime", values: ~w(datetime datetime-sec time-sec date)
  attr :class, :string, default: nil

  def local_time(assigns) do
    assigns = assign(assigns, :datetime, to_utc_datetime(assigns.at))

    ~H"""
    <time
      :if={@datetime}
      datetime={DateTime.to_iso8601(@datetime)}
      title={DateTime.to_iso8601(@datetime)}
      class={@class}
    >{SsmWeb.TimeZone.format(@datetime, @zone, @fmt)}</time>
    """
  end

  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
  defp to_utc_datetime(unix) when is_integer(unix), do: DateTime.from_unix!(unix)
  defp to_utc_datetime(_), do: nil
end
