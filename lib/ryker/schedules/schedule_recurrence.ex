defmodule Ryker.Schedules.ScheduleRecurrence do
  @moduledoc false
  alias Ryker.Repo
  alias Ryker.UTCDateTime

  @weekdays %{
    "monday" => 1,
    "tuesday" => 2,
    "wednesday" => 3,
    "thursday" => 4,
    "friday" => 5,
    "saturday" => 6,
    "sunday" => 7
  }

  # The fields each recurrence reads from a time trigger, beside the type,
  # recurrence and timezone every time trigger carries.
  @trigger_fields %{
    "once" => ~w(at),
    "interval" => ~w(every_seconds starts_at),
    "daily" => ~w(time),
    "weekdays" => ~w(time),
    "weekly" => ~w(time weekday),
    "monthly" => ~w(day time)
  }
  @trigger_frame ~w(recurrence timezone type)

  @doc "The recurrences a time trigger may name."
  @spec kinds() :: [String.t()]
  def kinds, do: ~w(once interval daily weekdays weekly monthly)

  @doc """
  The recurrence a time trigger describes, before its values are checked.

  A trigger names one recurrence and only the fields it reads. Anything more is
  refused rather than dropped: a weekly trigger that also carried a list of
  days used to become a schedule for its one weekday, which is how a request
  for every weekday was offered, and confirmed, as Mondays only.
  """
  @spec from_trigger(term()) :: {:ok, map()} | {:error, :invalid_schedule_trigger}
  def from_trigger(%{"type" => "time", "recurrence" => kind} = trigger)
      when is_map_key(@trigger_fields, kind) do
    fields = Map.fetch!(@trigger_fields, kind)

    stray =
      trigger
      |> Map.drop(@trigger_frame ++ fields)
      |> Enum.reject(fn {_field, value} -> absent?(value) end)

    if stray == [] and single_weekday?(kind, trigger),
      do: {:ok, trigger |> Map.take(fields) |> Map.put("kind", kind) |> fill(kind)},
      else: {:error, :invalid_schedule_trigger}
  end

  def from_trigger(_trigger), do: {:error, :invalid_schedule_trigger}

  defp absent?(value), do: value in [nil, %{}]

  defp single_weekday?("weekly", %{"weekday" => weekday}), do: is_map_key(@weekdays, weekday)
  defp single_weekday?("weekly", _trigger), do: false
  defp single_weekday?(_kind, _trigger), do: true

  defp fill(recurrence, "interval"), do: Map.put_new(recurrence, "starts_at", nil)
  defp fill(recurrence, _kind), do: recurrence

  @spec prepare_shape(map()) :: {:ok, map()} | {:error, term()}
  def prepare_shape(%{"at" => at, "kind" => "once"} = recurrence)
      when map_size(recurrence) == 2 do
    with {:ok, datetime} <- datetime(at) do
      {:ok, %{"at" => DateTime.to_iso8601(datetime), "kind" => "once"}}
    end
  end

  def prepare_shape(
        %{"every_seconds" => seconds, "kind" => "interval", "starts_at" => starts_at} =
          recurrence
      )
      when map_size(recurrence) == 3 and is_integer(seconds) and
             seconds in 300..31_536_000 do
    with {:ok, starts_at} <- optional_datetime(starts_at) do
      {:ok,
       %{
         "every_seconds" => seconds,
         "kind" => "interval",
         "starts_at" => starts_at && DateTime.to_iso8601(starts_at)
       }}
    end
  end

  def prepare_shape(%{"kind" => "daily", "time" => time} = recurrence)
      when map_size(recurrence) == 2 do
    with {:ok, time} <- time(time) do
      {:ok, %{"kind" => "daily", "time" => Time.to_iso8601(time)}}
    end
  end

  def prepare_shape(%{"kind" => "weekdays", "time" => time} = recurrence)
      when map_size(recurrence) == 2 do
    with {:ok, time} <- time(time) do
      {:ok, %{"kind" => "weekdays", "time" => Time.to_iso8601(time)}}
    end
  end

  def prepare_shape(%{"kind" => "weekly", "time" => time, "weekday" => weekday} = recurrence)
      when map_size(recurrence) == 3 and is_map_key(@weekdays, weekday) do
    with {:ok, time} <- time(time) do
      {:ok, %{"kind" => "weekly", "time" => Time.to_iso8601(time), "weekday" => weekday}}
    end
  end

  def prepare_shape(%{"day" => day, "kind" => "monthly", "time" => time} = recurrence)
      when map_size(recurrence) == 3 and is_integer(day) and day in 1..31 do
    with {:ok, time} <- time(time) do
      {:ok, %{"day" => day, "kind" => "monthly", "time" => Time.to_iso8601(time)}}
    end
  end

  def prepare_shape(_recurrence),
    do: {:error, {:invalid_schedule, :recurrence}}

  @spec normalize(map(), String.t(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def normalize(recurrence, timezone, %DateTime{} = now) do
    with {:ok, recurrence} <- prepare_shape(recurrence),
         :ok <- timezone(timezone) do
      case recurrence do
        %{"kind" => "interval", "starts_at" => nil, "every_seconds" => seconds} ->
          {:ok,
           %{
             recurrence
             | "starts_at" => now |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()
           }}

        recurrence ->
          {:ok, recurrence}
      end
    end
  end

  @spec next_after(map(), String.t(), DateTime.t()) ::
          {:ok, DateTime.t() | nil} | {:error, term()}
  def next_after(%{"kind" => "once", "at" => at}, _timezone, after_datetime) do
    with {:ok, at} <- datetime(at) do
      if DateTime.compare(at, after_datetime) == :gt, do: {:ok, at}, else: {:ok, nil}
    end
  end

  def next_after(
        %{"every_seconds" => seconds, "kind" => "interval", "starts_at" => starts_at},
        _timezone,
        after_datetime
      ) do
    with {:ok, starts_at} <- datetime(starts_at) do
      if DateTime.compare(starts_at, after_datetime) == :gt do
        {:ok, starts_at}
      else
        elapsed = DateTime.diff(after_datetime, starts_at, :second)
        {:ok, DateTime.add(starts_at, (div(elapsed, seconds) + 1) * seconds, :second)}
      end
    end
  end

  def next_after(%{"kind" => kind} = recurrence, timezone, after_datetime)
      when kind in ["daily", "weekdays", "weekly", "monthly"] do
    with :ok <- timezone(timezone),
         {:ok, local_after} <- local_datetime(after_datetime, timezone),
         {:ok, clock} <- time(recurrence["time"]) do
      today = NaiveDateTime.to_date(local_after)

      today
      |> Date.range(Date.add(today, 370))
      |> Stream.filter(&scheduled_day?(recurrence, &1))
      |> Enum.find_value(
        {:error, {:invalid_schedule, :recurrence}},
        &future_run(&1, clock, timezone, after_datetime)
      )
    end
  end

  def next_after(_recurrence, _timezone, _after_datetime),
    do: {:error, {:invalid_schedule, :recurrence}}

  defp scheduled_day?(%{"kind" => "daily"}, _date), do: true
  defp scheduled_day?(%{"kind" => "weekdays"}, date), do: Date.day_of_week(date) <= 5

  defp scheduled_day?(%{"kind" => "weekly", "weekday" => weekday}, date),
    do: Date.day_of_week(date) == @weekdays[weekday]

  defp scheduled_day?(%{"kind" => "monthly", "day" => day}, date), do: date.day == day
  defp scheduled_day?(_recurrence, _date), do: false

  # PostgreSQL resolves a missing or repeated clock time to a single instant.
  # The local clock can pass the requested time before that instant arrives.
  defp future_run(date, clock, timezone, after_datetime) do
    with {:ok, run} <- local_to_utc(NaiveDateTime.new!(date, clock), timezone) do
      if DateTime.after?(run, after_datetime), do: {:ok, run}
    end
  end

  defp timezone(value) when is_binary(value) and byte_size(value) in 1..128 do
    case Repo.query("SELECT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name = $1)", [value]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, {:invalid_schedule, :timezone}}
      {:error, reason} -> {:error, {:schedule_timezone_lookup_failed, reason}}
    end
  end

  defp timezone(_value), do: {:error, {:invalid_schedule, :timezone}}

  defp local_datetime(datetime, timezone) do
    case Repo.query("SELECT timezone($2, $1::timestamptz)", [datetime, timezone]) do
      {:ok, %{rows: [[%NaiveDateTime{} = local]]}} -> {:ok, local}
      {:error, reason} -> {:error, {:schedule_timezone_conversion_failed, reason}}
    end
  end

  defp local_to_utc(naive, timezone) do
    case Repo.query("SELECT $1::timestamp AT TIME ZONE $2", [naive, timezone]) do
      {:ok, %{rows: [[%DateTime{} = utc]]}} -> {:ok, utc}
      {:error, reason} -> {:error, {:schedule_timezone_conversion_failed, reason}}
    end
  end

  defp optional_datetime(nil), do: {:ok, nil}
  defp optional_datetime(value), do: datetime(value)

  defp datetime(value) when is_binary(value) do
    case UTCDateTime.parse(value) do
      {:ok, datetime} -> {:ok, datetime}
      _invalid -> {:error, {:invalid_schedule, :recurrence}}
    end
  end

  defp datetime(_value), do: {:error, {:invalid_schedule, :recurrence}}

  defp time(<<_hour::binary-size(2), ":", _minute::binary-size(2)>> = value),
    do: time(value <> ":00")

  defp time(value) when is_binary(value) do
    case Time.from_iso8601(value) do
      {:ok, time} -> {:ok, time}
      _invalid -> {:error, {:invalid_schedule, :recurrence}}
    end
  end

  defp time(_value), do: {:error, {:invalid_schedule, :recurrence}}
end
