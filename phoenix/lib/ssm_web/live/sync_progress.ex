defmodule SsmWeb.SyncProgress do
  @moduledoc """
  The diff page's "Sync all" progress: pure state fed by the
  `{Ssm.Diffs.SyncRunner, :progress, event}` messages of the run
  (`SyncRunner.run/3` option `:progress`) and the bar that shows it. The
  state lives only in the page that started the run; a reload mid-run shows
  none (the run goes on and still reports at its end in Activity).
  """

  use SsmWeb, :html

  @type t :: %{
          total: non_neg_integer(),
          done: non_neg_integer(),
          failed: [String.t()],
          current: String.t() | nil
        }

  @doc "A run about to sync `total` hosts."
  @spec new(non_neg_integer()) :: t()
  def new(total), do: %{total: total, done: 0, failed: [], current: nil}

  @doc "Apply one progress event of the runner."
  @spec step(t(), term()) :: t()
  def step(progress, {:claimed, count}), do: %{progress | total: count}
  def step(progress, {:started, host}), do: %{progress | current: host.name}

  def step(progress, {:done, host, ok?}) do
    failed = if ok?, do: progress.failed, else: progress.failed ++ [host.name]
    %{progress | done: progress.done + 1, failed: failed, current: nil}
  end

  def step(progress, _event), do: progress

  attr :progress, :map, required: true

  @doc "The bar: hosts done of the total, the host in progress, the failures so far."
  def bar(assigns) do
    ~H"""
    <div id="sync-progress" class="space-y-1" role="status" aria-live="polite">
      <progress
        class={[
          "progress w-full",
          (@progress.failed == [] && "progress-primary") || "progress-warning"
        ]}
        value={@progress.done}
        max={max(@progress.total, 1)}
      ></progress>
      <p class="text-sm">
        <span id="sync-progress-count" class="tabular-nums">
          Sync all: {@progress.done} of {@progress.total} hosts
        </span>
        <span :if={@progress.current} id="sync-progress-current">
          · syncing <strong>{@progress.current}</strong>
        </span>
        <span :if={@progress.failed != []} id="sync-progress-failed" class="text-error">
          · {length(@progress.failed)} failed: {SsmWeb.Names.short_list(@progress.failed)}
        </span>
      </p>
    </div>
    """
  end
end
