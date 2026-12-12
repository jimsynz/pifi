defmodule PiFi.Player do
  @moduledoc """
  Plays one track at a time.

  A caller gives one `PiFi.Playback.Item`, and the player asks the source of it to
  resolve it, builds a pipeline, and plays it. It runs one pipeline at a time, and it
  stops the old one first.

  `PiFi.Playback.play/2` is what a page calls. It puts the list that a person saw in
  `PiFi.Playback.Queue` and then calls this with the row that they pressed.

  It tells the rest of the firmware what it does on the `:player` topic. See
  `PiFi.Event.Player`. Nothing reads the state of this process directly, apart
  from `state/0` for a person at the console and `status/0` for everything that only
  has to say what the device is doing.

  ## A control answers before the device does the work

  **A play, a skip, and a move all answer at once, and the work follows in a
  continue.** A resolve reads the service of the source: a Plex track that the server
  converts costs two requests and the start of a transcode, and the old pipeline takes
  up to 5 seconds to stop. A person pressed next and waited 15 seconds for a page that
  said nothing at all, because the call that the page made had not answered and a
  LiveView can draw nothing while it waits.

  `buffering/1` publishes `PiFi.Event.Player.Buffering` with that answer, so every
  user interface says that the device is working before the work starts.

  **A fault of that work is an event, and not the answer of the call.** `fail/2`
  publishes `PiFi.Event.Player.Failed`, and the player bar of the web interface and
  the device screen both draw the reason. A check that costs one read stays in the
  answer: a source that is out of use, a row that no source holds, and a track that
  takes no skip are all of that kind, and a person who asks for one must be told so.

  A continue runs before any message that waits, so a caller that asks for `state/0`
  after a play still reads the track that it asked for. **`status/0` makes no such
  promise**: it reads a table rather than queueing, so a read between the answer and
  the end of the work describes the track that was playing before. That is the trade,
  and it is the right way round — the readers that take it are the ones a wait hurts,
  and an event corrects each of them a moment later.

  ## The controls

  A pause stops the pipeline and it keeps the track selected and the place in it, so a
  play starts the pipeline again at that place. Standby does the same, and so do a
  change of output and the start that follows a stream that failed. A song keeps no
  place in its row, so the place that the player holds is the only one it has. A live
  stream, and a track that the server converts, open again at the start of what the
  server sends.

  A skip keeps the pipeline. It moves the byte that `PiFi.Player.FileSource` reads,
  because a pipeline owns the decoder and the buffer of a stream, and a start of one
  reads the network again. `PiFi.Output.APlayPort` keeps the sound card across a
  pipeline now, so a start no longer opens the card unless the format of the audio
  changed. See `PiFi.Player.Skip`.

  Next and previous move the mark of `PiFi.Playback.Queue`, which decides the order
  that a person saw. A track that reaches its end moves the mark as well, and the row
  stays, so a person can go back to what they heard.

  A live stream ends when the network fails, and a person expects the music to
  come back. The player therefore starts the stream again after a short wait, and
  it stops after a few tries. A track that failed goes on from where it stopped.

  ## What this measures

  A person who says that the stereo feels slow needs a number, and the four events
  below give one. `PiFiWeb.Telemetry` draws each of them at `/dev/dashboard`.

  - `[:pifi, :player, :resolve, :start | :stop | :exception]` covers
    `c:PiFi.Source.resolve/1`, which reads the service behind the page.
  - `[:pifi, :player, :sound]` holds the time from the call to the first sound.
    **This is the wait that a person feels**, and it holds the resolve, the first
    bytes, and the moment that `aplay` opens the card.
  - `[:pifi, :player, :track]` holds how long a track sounded, and the reason
    says whether a person stopped it or it reached its end.
  - `PiFi.Player.FileSource` writes
    `[:pifi, :player, :skip, :start | :stop | :exception]`, because the element
    that reads the disk is the one that knows how long the reading took.

  A measurement needs no subscriber: `:telemetry` calls nothing when nothing is
  attached.
  """

  use GenServer

  require Logger

  alias PiFi.Artwork
  alias PiFi.Event
  alias PiFi.Event.Device, as: DeviceEvents
  alias PiFi.Event.Hint
  alias PiFi.Event.Player, as: Events
  alias PiFi.Output
  alias PiFi.Playback
  alias PiFi.Playback.RemoveSourceCache
  alias PiFi.Player.Crossfade
  alias PiFi.Player.Download
  alias PiFi.Player.Pipeline
  alias PiFi.Player.Prefetch
  alias PiFi.Player.Skip
  alias PiFi.Settings
  alias PiFi.Source

  @progress_interval :timer.seconds(1)
  @restart_delay :timer.seconds(2)
  @terminate_timeout :timer.seconds(5)

  # A person hears silence inside this, or the pipeline is wedged and the forced
  # terminate takes it. A stop of an HLS stream took 360 ms on 2026-08-24.
  @silence_timeout :timer.seconds(1)
  @max_restarts 5

  # A skip answers before the source reads the disk, so a pipeline that does not answer
  # this is a pipeline that is already wedged.
  @skip_timeout :timer.seconds(5)
  @output_device_key "output_device"
  @standby_key "standby"

  # The table that `status/0` reads. It is `:protected`, so this process is the only
  # one that writes it, and it goes when this process goes — which is correct, because
  # the state it described went with it.
  @mirror :pifi_player_state

  # How long before the end of a track the device reads the next one. A track of 8 MB
  # over slow Wi-Fi takes about this long, and a person who skips in the last half
  # minute of a track costs the card one file that no person hears.
  @prefetch_lead_ms :timer.seconds(30)

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            source: module() | nil,
            item: PiFi.Playback.Item.t() | nil,
            playable: map() | nil,
            pipeline: pid() | nil,
            monitor: reference() | nil,
            previous: pid() | nil,
            previous_monitor: reference() | nil,
            stream_title: String.t() | nil,
            artwork_path: String.t() | nil,
            started_at: integer() | nil,
            asked_at: integer() | nil,
            offset_ms: non_neg_integer(),
            position_bytes: non_neg_integer() | nil,
            restarts: non_neg_integer(),
            restart_timer: reference() | nil,
            paused?: boolean(),
            output_lost?: boolean(),
            standby?: boolean(),
            prefetched?: boolean(),
            crossfade_ms: non_neg_integer(),
            asked_fade?: boolean(),
            announced: [PiFi.Event.t()]
          }

    defstruct source: nil,
              item: nil,
              playable: nil,
              pipeline: nil,
              monitor: nil,
              previous: nil,
              previous_monitor: nil,
              stream_title: nil,
              artwork_path: nil,
              started_at: nil,
              asked_at: nil,
              offset_ms: 0,
              position_bytes: nil,
              restarts: 0,
              restart_timer: nil,
              paused?: false,
              output_lost?: false,
              standby?: false,
              prefetched?: false,
              crossfade_ms: 0,
              asked_fade?: false,
              announced: []
  end

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @doc """
  Play one item of the catalogue.

  `PiFi.Playback.play/2` puts the list in the queue and calls this with the row that
  a person pressed. See `PiFi.Playback.Queue`.

  **This leaves standby**, as `pause/1` and `next/0` do, because a person who asks for
  music asks the device to be awake. A device that played on with the state still in
  standby made sound behind a screen that was dark, and the automatic standby then read
  a device that plays and never went quiet.
  """
  @spec play(PiFi.Playback.Item.t()) :: :ok | {:error, term()}
  def play(item), do: GenServer.call(__MODULE__, {:play, item}, :timer.seconds(30))

  @doc "Stop the music."
  @spec stop() :: :ok
  def stop, do: GenServer.call(__MODULE__, :stop)

  @doc """
  Say what is playing, when something outside the pipeline is what knows.

  **A station names its track inside the stream and a cast names it beside one.**
  Internet radio sends an ICY title, which the pipeline reads and reports, and there is
  nothing to read here: librespot says what it is playing over its event program, and
  `PiFi.Spotify.Monitor` passes it on. The title lands in the same field either way, so
  every screen and page draws a cast the way it draws a station.

  A caller says this for whatever is playing, so it is the caller that has to know
  whether the title is still about the right thing.

  **A field that the map does not hold is one that does not change.** An AirPlay sender
  sends the words of a track and the picture of it in separate messages, so a caller
  that had to name both would wipe one of them each time the other moved. The keys are
  `:title` and `:artwork_path`.
  """
  @spec metadata(%{optional(:title) => String.t(), optional(:artwork_path) => String.t()}) :: :ok
  def metadata(fields) when is_map(fields), do: GenServer.cast(__MODULE__, {:metadata, fields})

  @doc """
  Stop the audio and keep the track, or start it again.

  A pause is not a stop. A stop leaves the device with nothing selected, and a pause
  leaves the track in front of the person.

  A play goes on from where the pause stopped, for a song as well as an episode, and a
  live station opens again at the current point of the stream. A play
  also leaves standby, because a person who asks for music asks the device to be
  awake.
  """
  @spec pause(boolean()) :: :ok | {:error, term()}
  def pause(paused?), do: GenServer.call(__MODULE__, {:pause, paused?}, :timer.seconds(30))

  @doc """
  The list of output devices changed.

  **A Bluetooth headset arrives and goes without a kernel event.** `PiFi.Device.Monitor`
  hears a card being plugged in because the kernel says so, and `bluealsa` is a plugin
  in userspace that the kernel knows nothing about. `PiFi.Bluetooth.Watcher` hears it
  from BlueZ instead and tells this.

  **A headset going quiet is closer to a stop than to a change of speaker.** Falling
  back to the first device is right for a card that was chosen and has never been
  present — a board with HDMI audio still finds the DAC — and wrong for one that goes
  away mid-track: a person who takes headphones off has not asked for the music to come
  out of the stereo. So this pauses instead, and plays again where it left off when the
  device comes back.
  """
  @spec outputs_changed() :: :ok
  def outputs_changed, do: GenServer.cast(__MODULE__, :outputs_changed)

  @doc """
  The output a paused track is waiting for, if there is one.

  **Something has to go looking, and this says whether it is worth it.**
  `PiFi.Bluetooth.Watcher` reconnects a headset that a person switched off, and a radio
  that reached for a device nobody is waiting on would be a device poking at a headset
  in a drawer.

  It answers `nil` unless a track was paused because its output went. **Standby counts
  as nobody waiting**: a person who put the device to sleep is not waiting for music,
  whatever is paused behind it.
  """
  @spec waiting_for_output() :: String.t() | nil
  def waiting_for_output, do: GenServer.call(__MODULE__, :waiting_for_output, 5_000)

  @doc """
  Play the row after the one that plays now.

  The queue decides the order. See `PiFi.Playback.Queue`.
  """
  @spec next() :: :ok | {:error, term()}
  def next, do: GenServer.call(__MODULE__, {:move, :next}, :timer.seconds(30))

  @doc """
  Play the row before the one that plays now.

  A track that reached its end stays in the queue, so a person can go back to it.
  """
  @spec previous() :: :ok | {:error, term()}
  def previous, do: GenServer.call(__MODULE__, {:move, :previous}, :timer.seconds(30))

  @doc """
  Move inside the track that plays.

  `ms` is signed, so a backward skip is a negative number. The pipeline keeps playing,
  and the source reports the time that it really moved, which arrives as a
  `PiFi.Event.Player.Progress` event.

  A track that a person cannot move inside gives `{:error, :cannot_skip}`: a live
  stream has no place, a source may offer no skip at all, and
  `PiFi.Player.Skip` reads MP3 frames alone. A track that makes no sound yet gives
  `{:error, :not_playing}`, and a pause therefore takes no skip.
  """
  @spec skip(integer()) :: :ok | {:error, term()}
  def skip(ms), do: GenServer.call(__MODULE__, {:skip, ms})

  @doc """
  Enter standby, or leave it.

  In standby the device plays nothing and keeps the network. On leaving standby it
  plays the track that it played before.
  """
  @spec standby(boolean()) :: :ok | {:error, term()}
  def standby(entered?), do: GenServer.call(__MODULE__, {:standby, entered?}, :timer.seconds(30))

  @doc """
  What the player is doing, for a person at the console.

  A caller that must not wait passes a timeout and catches the exit.
  `PiFi.Playback.Player.state/0` does that, and every page reads it through there.
  """
  @spec state(timeout()) :: map()
  def state(timeout \\ 5000), do: GenServer.call(__MODULE__, :state, timeout)

  @doc """
  What the player was doing when it last finished something, read without asking it.

  **`state/0` waits for the player and this does not.** The work of a play runs in a
  continue — a resolve that reads a service, an old pipeline that takes up to 5 seconds
  to stop — and a call sits behind all of it. A board at 192.168.3.142 logged four
  seconds of `The player did not say what it is doing` on 2026-10-08, and every reader
  of the player drew `idle/0` for that time: the screens showed a device out of
  standby, and `PiFi.AirPlay.Monitor.playing?/0` answered that nothing was playing
  while the player was starting a stream.

  So the player writes its state to a table as each callback returns, and this reads
  it. **It is the state as the player last committed it, and not the state it is on
  its way to.** A reader that must see the result of a command it just gave wants
  `state/0`, which queues behind the work; everything that only has to say what the
  device is doing wants this, because every change arrives as an event a moment later
  anyway. See `PiFi.Event.Player`.

  `:miss` means there is no player, or there is one that has not finished its first
  callback. `PiFi.Playback.Player.idle/0` is the answer for that.
  """
  @spec status() :: {:ok, map()} | :miss
  def status do
    case :ets.whereis(@mirror) do
      :undefined -> :miss
      table -> read(table)
    end
  end

  @doc """
  Whether the track that plays can be skipped within now.

  It reads the table, as `status/0` does, so a knob that starts while a track plays
  learns where things stand without a call. `PiFi.Event.Hint.Scrub` says when it changes.
  """
  @spec scrubbable?() :: boolean()
  def scrubbable? do
    case :ets.whereis(@mirror) do
      :undefined -> false
      table -> match?([{:scrub, true}], :ets.lookup(table, :scrub))
    end
  end

  defp read(table) do
    case :ets.lookup(table, :state) do
      [{:state, %State{} = state}] -> {:ok, report(state)}
      [] -> :miss
    end
  end

  @doc """
  The output devices, and the one that the player uses.

  The settings page shows this, so that page needs no knowledge of which output
  module the player uses.

  `selected` is the card that a person chose, and it is nil for a device that no
  person has changed. `in_use` is the card that the sound comes out of, and it is
  nil only when the machine has no card at all. The two are different when a
  person chose nothing, and when the card that they chose has left the machine. A
  page must mark `in_use`, because that is the one that plays.
  """
  @spec output() :: %{
          devices: [map()],
          selected: String.t() | nil,
          in_use: String.t() | nil
        }
  def output, do: GenServer.call(__MODULE__, :output)

  @doc """
  Choose an output device.

  The choice stays after a restart. The player starts the stream again, so a
  person hears the change at once, and a track goes on from where it was.
  """
  @spec select_output(String.t()) :: :ok | {:error, term()}
  def select_output(id),
    do: GenServer.call(__MODULE__, {:select_output, id}, :timer.seconds(30))

  @doc """
  Put a source in use, or take it out of use.

  A source out of use leaves each user interface, its background jobs do nothing,
  and a restart does not select it again. The player therefore stops when the
  source that plays goes out of use: a person who takes a source away expects the
  sound of it to go as well.
  """
  @spec enable_source(module(), boolean()) :: :ok
  def enable_source(source, enabled?),
    do: GenServer.call(__MODULE__, {:enable_source, source, enabled?}, :timer.seconds(30))

  @doc """
  The settings key of the chosen output device.
  """
  @spec output_device_key() :: String.t()
  def output_device_key, do: @output_device_key

  @impl GenServer
  def init(_options) do
    # **A shutdown must reach `terminate/2`**, and a process that does not trap exits
    # never gets there: the supervisor sends an exit signal and the process goes. That
    # cost a person the place in their episode on every reboot, and it left a Plex
    # controller drawing a track that had stopped.
    Process.flag(:trap_exit, true)

    # **The table is made here and written nowhere yet**, because `%State{}` says
    # `standby?: false` and the stored answer arrives in the continue below. A device
    # that woke its screen over a board that was in standby is what that costs, so
    # `status/0` answers `:miss` until there is a state worth reading and `idle/0`
    # reads the setting in the meantime.
    :ets.new(@mirror, [:named_table, :protected, :set, read_concurrency: true])

    {:ok, %State{}, {:continue, :restore}}
  end

  @impl GenServer
  def handle_call(message, from, state), do: message |> answered(from, state) |> published()

  @impl GenServer
  def handle_cast(message, state), do: message |> noted(state) |> published()

  @impl GenServer
  def handle_info(message, state), do: message |> heard(state) |> published()

  @impl GenServer
  def handle_continue(message, state), do: message |> continued(state) |> published()

  # **One place writes the mirror, and every callback goes through it.** A clause that
  # returned its state straight to `GenServer` would leave the table holding the state
  # before it, and nothing in the compiler would say so. See `status/0`.
  defp published({:reply, answer, %State{} = state}), do: {:reply, answer, committed(state)}

  defp published({:reply, answer, %State{} = state, continue}),
    do: {:reply, answer, committed(state), continue}

  defp published({:noreply, %State{} = state}), do: {:noreply, committed(state)}

  defp published({:noreply, %State{} = state, continue}),
    do: {:noreply, committed(state), continue}

  # **The events go out after the table is written, and never before.** A reader that
  # hears an event reads `status/0` for the rest of the picture, and
  # `PiFiWeb.Shell` composes the title of every page that way. An event published in
  # the middle of a callback reached a LiveView that read the table before the callback
  # returned, so a page that heard `Started` drew a device that was not playing, and CI
  # caught the title without "Playing" in it. `announce/2` is the only way a callback
  # says something on `:player`, so the order can't be got wrong at one site.
  defp committed(%State{announced: announced} = state) do
    state = %State{state | announced: []}
    mirror(state)

    announced
    |> Enum.reverse()
    |> Enum.each(&Event.publish(:player, &1))

    state
  end

  defp announce(%State{announced: announced} = state, event),
    do: %State{state | announced: [event | announced]}

  # **The struct goes in the table and not the description of it.** `position_ms` is
  # counted from `started_at` against the clock, so a description written here would
  # age until the next callback — up to a second between progress events, which is
  # enough to put a seek of `PiFi.Plex.Companion` a second out. The reader builds it
  # instead, and reads the clock as it does.
  defp mirror(%State{} = state) do
    :ets.insert(@mirror, {:state, state})

    hint_scrub(state.started_at != nil and skippable?(state))
  end

  # **Whether a skip can land changes in many callbacks**, as a track starts, pauses,
  # stops or gives way to a stream, and this is the one place that every one of them
  # passes. So it publishes `PiFi.Event.Hint.Scrub` here, and only when the answer
  # changes: the table keeps the last one, and a progress event each second must not
  # wake a knob. A paused track takes no skip, so it counts as one that can't move.
  defp hint_scrub(available?) do
    case :ets.lookup(@mirror, :scrub) do
      [{:scrub, ^available?}] ->
        :ok

      _changed ->
        :ets.insert(@mirror, {:scrub, available?})
        Event.publish(:hint, %Hint.Scrub{available?: available?})
    end
  end

  # The one description of what the player is doing. `status/0` builds it from the
  # table and `answered(:state, …)` replies with it, so the two cannot disagree.
  defp report(%State{} = state) do
    %{
      source: state.source,
      item: state.item,
      stream_title: state.stream_title,
      artwork_path: state.artwork_path,
      playing?: state.started_at != nil,
      paused?: state.paused?,
      standby?: state.standby?,
      position_ms: position_ms(state),
      live?: live?(state),
      crossfading?: state.previous != nil
    }
  end

  @doc """
  Write the place and say that the music stopped, on the way out.

  **A reboot is a stop that no person pressed**, and every other stop of this player
  writes the place before it. One that did not cost a person the middle of an episode
  each time the device took a new firmware.

  The event matters as much as the write. `PiFi.Plex.Companion` draws what this says,
  and so do the screens and Home Assistant, and none of them could tell a device that
  stopped from one whose network went. See `PiFi.Plex.Companion.Farewell` for the part
  of that which needs an order of its own.

  **It ends no pipeline.** `PiFi.Output.APlayPort` holds the sound card and it has a
  `terminate/2` of its own, so the program that owns the card is already answered for,
  and a `Membrane.Pipeline.terminate/2` here would spend five seconds of the shutdown
  waiting for a graph that the BEAM is about to take anyway.
  """
  @impl GenServer
  def terminate(_reason, %State{} = state) do
    store_position(state)
    Event.publish(:player, %Events.Stopped{reason: :shutting_down})

    :ok
  end

  # The settings hold the last station and the standby state, so both survive a
  # restart. The device selects that station and plays nothing: a stereo that
  # starts to play by itself after a power cut is a surprise.
  # A person waits for no pipeline. `handle_call(:stop, …)` answers as soon as the
  # sound stops, and this takes the pipeline down before the process reads another
  # message. A `play` that follows therefore still finds the sound card free, which
  # is the reason that `stop_pipeline/1` waits at all.
  defp continued({:terminate, pipeline, monitor}, %State{} = state) do
    # The answer of `stop_pipeline/1` is what carries on, because it is the one that
    # knows that the pipeline under a crossfade went as well.
    stopped = stop_pipeline(%State{state | pipeline: pipeline, monitor: monitor})

    {:noreply, %State{cancel_restart(stopped) | pipeline: nil, monitor: nil, started_at: nil}}
  end

  defp continued(:restore, %State{} = state) do
    {:noreply, restore_station(%State{state | standby?: stored_standby?()})}
  end

  # **A continue runs before any message that waits**, so a caller that asks for the
  # state after a play still reads the track that it asked for. The answer is what
  # arrives early, and not the work.
  defp continued({:play, source, item}, %State{} = state) do
    {:noreply, played(source, item, state)}
  end

  defp continued(:resume, %State{} = state) do
    case start(state.source, state.item, state, :held_place) do
      {:ok, state} -> {:noreply, state}
      {:error, _reason, state} -> {:noreply, state}
    end
  end

  defp continued({:skip, ms}, %State{} = state) do
    if Pipeline.decoder_holds_stream?(state.playable) do
      {:noreply, restarted(state, ms)}
    else
      {:noreply, ask_skip(state, ms)}
    end
  end

  # **This answers before it plays, and the work is in the continue below.** A resolve
  # reads the service of the source, and a Plex track that the server converts costs
  # two requests and the start of a transcode. The old pipeline takes up to 5 seconds
  # to stop as well. A person pressed next and waited 15 seconds for a page that said
  # nothing at all, because the call that the page made had not answered yet and the
  # page could draw no state until it did.
  #
  # The buffering event goes out with the answer, so every user interface says that the
  # device is working before the work starts. A failure of the work arrives as
  # `PiFi.Event.Player.Failed`, and `fail/2` publishes it. The two checks here stay
  # in the answer, because both are one read and a person who asks for a source that is
  # out of use must be told so.
  defp answered({:play, item}, _from, %State{} = state) do
    case Source.from_slug(item.source) do
      {:ok, source} ->
        if Source.enabled?(source) do
          # **The place of the track that is going belongs to the press and not to the
          # work.** It is written here because the state below names the new track, and
          # `store_position/1` writes the place of whatever `item` it is given.
          store_position(state)
          release_file(state)

          # `waking/1` goes here and not at the head of the clause, so a play that
          # cannot happen leaves the device as quiet as it found it.
          {:reply, :ok, accepted(buffering(waking(state)), source, item),
           {:continue, {:play, source, item}}}
        else
          {:reply, {:error, :source_not_in_use}, state}
        end

      {:error, _reason} ->
        {:reply, {:error, :no_such_source}, state}
    end
  end

  defp answered(:stop, _from, %State{} = state) do
    {:reply, :ok, handing_over(cleared(state)),
     {:continue, {:terminate, state.pipeline, state.monitor}}}
  end

  # A pause keeps a track for a person, so a device with nothing selected has nothing
  # to pause.
  defp answered({:pause, true}, _from, %State{item: nil} = state) do
    {:reply, :ok, state}
  end

  defp answered({:pause, true}, _from, %State{pipeline: nil} = state) do
    {:reply, :ok, %State{state | paused?: true}}
  end

  # `offset_ms` keeps the place, because the terminate below clears `started_at` and
  # `position_ms/1` then counts from the offset alone. A page that opens while the
  # device is paused therefore reads the place that a person stopped at.
  defp answered({:pause, true}, _from, %State{} = state) do
    position = position_ms(state)
    store_position(state, position)
    silence(state)

    {:reply, :ok,
     %State{state | paused?: true, stream_title: nil, offset_ms: position}
     |> handing_over()
     |> announce(%Events.Paused{position_ms: position}),
     {:continue, {:terminate, state.pipeline, state.monitor}}}
  end

  defp answered({:pause, false}, _from, %State{item: nil} = state) do
    {:reply, {:error, :nothing_selected}, %State{state | paused?: false}}
  end

  defp answered({:pause, false}, _from, %State{pipeline: pipeline} = state)
       when pipeline != nil do
    {:reply, :ok, %State{state | paused?: false}}
  end

  defp answered({:pause, false}, _from, %State{} = state) do
    {:reply, :ok, buffering(waking(state)), {:continue, :resume}}
  end

  # A move is a play of another row of the queue, so this gives the work to the clause
  # that plays one. That clause writes the place of this track, it stops the pipeline,
  # it keeps the new track in the settings, and it leaves standby. This called
  # `waking/1` of its own before that clause did, and two calls woke a device that then
  # found the source out of use and played nothing.
  defp answered({:move, direction}, from, %State{} = state) do
    case moved(direction) do
      {:ok, item} -> answered({:play, item}, from, state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp answered({:skip, _ms}, _from, %State{started_at: nil} = state) do
    {:reply, {:error, :not_playing}, state}
  end

  # A skip answers before it moves, in the way that a play does. The pipeline reads the
  # frames of the file to find the place, and a card that is also writing a download
  # takes its time over that.
  defp answered({:skip, ms}, _from, %State{} = state) do
    if skippable?(state) do
      {:reply, :ok, state, {:continue, {:skip, ms}}}
    else
      {:reply, {:error, :cannot_skip}, state}
    end
  end

  # `offset_ms` keeps the place, for the reason the pause clause gives.
  defp answered({:standby, true}, _from, %State{} = state) do
    position = position_ms(state)
    store_position(state, position)
    silence(state)
    Settings.put(@standby_key, "true")

    {:reply, :ok,
     %State{state | standby?: true, stream_title: nil, offset_ms: position}
     |> handing_over()
     |> announce(%Events.Standby{entered?: true}),
     {:continue, {:terminate, state.pipeline, state.monitor}}}
  end

  defp answered({:standby, false}, _from, %State{source: nil} = state) do
    {:reply, :ok, waking(state)}
  end

  # A person who paused a track and then pressed standby did not ask for music, so
  # leaving standby leaves that track paused. A play starts it.
  defp answered({:standby, false}, _from, %State{paused?: true} = state) do
    {:reply, :ok, waking(state)}
  end

  defp answered({:standby, false}, _from, %State{} = state) do
    {:reply, :ok, buffering(waking(state)), {:continue, :resume}}
  end

  defp answered(:state, _from, %State{} = state) do
    {:reply, report(state), state}
  end

  defp answered(:waiting_for_output, _from, %State{output_lost?: true, standby?: false} = state) do
    {:reply, chosen_device(), state}
  end

  defp answered(:waiting_for_output, _from, %State{} = state), do: {:reply, nil, state}

  defp answered(:output, _from, %State{} = state), do: {:reply, output_report(), state}

  # A person who takes a source away expects the sound of it to go as well, and they
  # expect the device not to select it again after a restart. They also expect the room
  # of it on the card back, and a job does that work. See
  # `PiFi.Playback.RemoveSourceCache`.
  defp answered({:enable_source, source, enabled?}, _from, %State{} = state) do
    Source.enable(source, enabled?)

    unless enabled?, do: RemoveSourceCache.ask(source)

    if enabled? or state.source != source do
      {:reply, :ok, state}
    else
      {:reply, :ok, handing_over(cleared(state)),
       {:continue, {:terminate, state.pipeline, state.monitor}}}
    end
  end

  # **A person who chooses a card changes the card in use, and no uevent says so.**
  # `PiFi.Device.Monitor` publishes `PiFi.Event.Device.OutputChanged` for a card
  # that arrives or goes, which is the other half of that event, and a reader that
  # keeps the card of this device therefore held the one that the person left. See
  # `PiFi.Output.Volume`.
  defp answered({:select_output, id}, _from, %State{} = state) do
    case Settings.put(@output_device_key, id) do
      {:ok, _setting} ->
        state = restart_for_output(state)
        Event.publish(:device, struct(DeviceEvents.OutputChanged, output_report()))

        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp noted({:metadata, fields}, %State{} = state) do
    state = %State{
      state
      | stream_title: Map.get(fields, :title, state.stream_title),
        artwork_path: Map.get(fields, :artwork_path, state.artwork_path)
    }

    {:noreply,
     announce(state, %Events.MetadataChanged{
       title: state.stream_title,
       artwork_path: state.artwork_path
     })}
  end

  defp noted(:outputs_changed, %State{} = state) do
    report = output_report()

    Event.publish(:device, struct(DeviceEvents.OutputChanged, report))

    case followed(state, report) do
      {state, :none} -> {:noreply, state}
      {state, terminate} -> {:noreply, state, {:continue, terminate}}
    end
  end

  # A person who chose nothing is a person the fallback is for, and there is no device
  # of theirs to lose.
  defp followed(%State{} = state, %{selected: nil}), do: {state, :none}

  # **The device a person chose is here again**, so the audio goes back to it and picks
  # up where it stopped. `restart_for_output/1` keeps the place.
  defp followed(%State{output_lost?: true} = state, %{selected: selected, devices: devices}) do
    if Enum.any?(devices, &(&1.id == selected)) do
      # **`restart_for_output/1` is not the way back here.** It swaps the sink of a
      # running pipeline, and a pause left none, so it answers with the state unchanged
      # and nothing plays. This is a resume, which is what the pause was.
      {buffering(waking(%State{state | paused?: false, output_lost?: false, restarts: 0})),
       :resume}
    else
      {state, :none}
    end
  end

  # Nothing is playing, so there is nothing to interrupt.
  defp followed(%State{pipeline: nil} = state, _report), do: {state, :none}

  # **The device a person chose has gone while it was playing.** Pausing is the honest
  # answer: moving the audio to whatever is left puts it out loud on a stereo that
  # nobody asked for it on.
  defp followed(%State{} = state, %{selected: selected, devices: devices}) do
    if Enum.any?(devices, &(&1.id == selected)) do
      {state, :none}
    else
      lost(state)
    end
  end

  # The same steps the pause clause takes, and for the same reason: `offset_ms` keeps
  # the place, because the terminate clears `started_at`.
  defp lost(%State{} = state) do
    position = position_ms(state)
    store_position(state, position)
    silence(state)

    # **The failure budget belongs to the stream and not to the headset.** A sink whose
    # device vanished crashes, and the restarts that follow spend every attempt before
    # anything can be done about it — a board came back to `The stream failed 5 times.
    # Giving up.` and would not play again. This is a deliberate stop, so the count goes
    # back and the restart that is already on its way is taken out of the mailbox.
    paused =
      %State{
        cancel_restart(state)
        | paused?: true,
          output_lost?: true,
          restarts: 0,
          stream_title: nil,
          offset_ms: position
      }
      |> handing_over()
      |> announce(%Events.Paused{position_ms: position})

    {paused, {:terminate, state.pipeline, state.monitor}}
  end

  defp heard(:progress, %State{pipeline: nil} = state), do: {:noreply, state}

  defp heard(:progress, %State{started_at: nil} = state), do: {:noreply, state}

  defp heard(:progress, %State{} = state) do
    schedule_progress()

    {:noreply,
     state
     |> announce(%Events.Progress{
       position_ms: position_ms(state),
       duration_ms: state.item && state.item.duration_ms
     })
     |> prefetch()
     |> crossfade()}
  end

  defp heard({:pipeline_playing, pipeline}, %State{pipeline: pipeline} = state) do
    artwork_path = artwork_path(state.item)

    # **The history is written before the event goes out.** A part that hears that the
    # sound began may read the history, and a page that drew it from an event that came
    # first would draw the row that was there before this track.
    remember(state.item)

    schedule_progress()

    # The count of tries resets here and not where the pipeline starts. Building a
    # pipeline proves nothing: a stream that never arrives builds one each time,
    # and the player would then try for ever. Sound is the proof.
    sounded(state)

    {:noreply,
     announce(
       %State{
         state
         | started_at: System.monotonic_time(:millisecond),
           restarts: 0,
           artwork_path: artwork_path
       },
       %Events.Started{
         source: state.source,
         track: state.item,
         artwork_path: artwork_path,
         live?: live?(state),
         position_ms: position_ms(state)
       }
     )}
  end

  # `PiFi.Player.FileSource` reports the byte that it has read. The player keeps
  # the last one, and `store_position/1` writes it beside the time. The two numbers
  # therefore come from one stop, and no part of this firmware turns a time into a
  # byte with a bitrate. See `PiFi.Source.place/0`.
  defp heard({:pipeline_position_bytes, pipeline, bytes}, %State{pipeline: pipeline} = state) do
    {:noreply, %State{state | position_bytes: bytes}}
  end

  # The element measured the time that it moved, so the count of the player follows it
  # and no part of this firmware turns a byte into a time. The progress event goes out
  # here and not one second later, because a person who presses a skip watches the
  # count.
  defp heard({:pipeline_skipped, pipeline, place}, %State{pipeline: pipeline} = state) do
    state = %State{
      state
      | offset_ms: state.offset_ms + place.ms,
        position_bytes: place.byte
    }

    {:noreply,
     announce(state, %Events.Progress{
       position_ms: position_ms(state),
       duration_ms: state.item && state.item.duration_ms
     })}
  end

  defp heard({:pipeline_metadata, pipeline, title}, %State{pipeline: pipeline} = state) do
    # The title stays here as well, because a page that opens in the middle of a
    # track needs it. The next block comes about one second later, and a person
    # should not wait for it.
    {:noreply,
     announce(%State{state | stream_title: title}, %Events.MetadataChanged{title: title})}
  end

  defp heard({:pipeline_finished, pipeline}, %State{pipeline: pipeline} = state) do
    if live?(state) do
      Logger.info("The stream ended. Starting it again.")
      {:noreply, restart(state)}
    else
      Logger.info("The track ended.")
      {:noreply, finish(state)}
    end
  end

  # The track that the fade took down has ended. The fade carries on against silence,
  # so the incoming track still arrives at full gain, and `{:pipeline_faded, _}` below
  # is what stops this pipeline.
  defp heard({:pipeline_finished, previous}, %State{previous: previous} = state) do
    {:noreply, state}
  end

  # **Only the sink knows whether the output can sum two streams of this shape**, so the
  # player asks and waits for this. A `:fade_out` that no sink answers leaves the track
  # playing to its end in the way that it always did.
  defp heard({:pipeline_fading, pipeline, :ok}, %State{pipeline: pipeline} = state) do
    {:noreply, handed_over(state)}
  end

  defp heard({:pipeline_fading, _pipeline, _answer}, %State{} = state) do
    {:noreply, state}
  end

  # The fade is over, however it ended, so the track underneath it goes.
  defp heard({:pipeline_faded, _pipeline}, %State{} = state) do
    {:noreply, stop_previous(state)}
  end

  defp heard(
         {:DOWN, monitor, :process, previous, reason},
         %State{previous: previous, previous_monitor: monitor} = state
       ) do
    Logger.warning("The pipeline under the fade stopped: #{inspect(reason)}")
    {:noreply, %State{state | previous: nil, previous_monitor: nil}}
  end

  defp heard(
         {:DOWN, monitor, :process, pipeline, reason},
         %State{pipeline: pipeline, monitor: monitor} = state
       ) do
    Logger.warning("The pipeline stopped: #{inspect(reason)}")
    {:noreply, restart(%State{state | pipeline: nil, monitor: nil})}
  end

  # **A restart belongs to the stream that failed, and to nothing else.** A pipeline
  # that runs now is one that a person asked for after the fault, and a start here
  # would leave it playing with nothing holding it. A player that a person paused must
  # stay quiet as well. `cancel_restart/1` takes the message out of the mailbox, and
  # these two clauses hold the cases that reach the process another way.
  defp heard(:restart, %State{pipeline: pipeline} = state) when pipeline != nil,
    do: {:noreply, state}

  defp heard(:restart, %State{paused?: true} = state), do: {:noreply, state}

  defp heard(:restart, %State{source: source, item: item} = state)
       when source != nil and item != nil do
    case start(source, item, state, :held_place) do
      {:ok, state} -> {:noreply, state}
      {:error, _reason, state} -> {:noreply, state}
    end
  end

  defp heard(message, state) do
    Logger.debug("Player ignoring #{inspect(message)}")
    {:noreply, state}
  end

  # **Every start ends the pipeline that the state names.** `Membrane.Pipeline.start/2`
  # links nothing to this process, so a state that loses the reference leaves a
  # pipeline that owns `aplay` and keeps the room loud. The next pipeline then finds
  # the sound card busy and dies with `:epipe`, the notices of the one that plays reach
  # a player that does not know it, and a person who presses stop stops nothing. This
  # is the one place that answers for it, so no caller can forget.
  defp start(source, item, %State{} = state, place \\ :source_place) do
    state = state |> cancel_restart() |> stop_pipeline()

    # **The buffering event is not here.** A person who presses a control hears the
    # answer of it before this runs, and `buffering/1` says so then. `restart/1` says
    # it for a start that no person asked for.
    with {:ok, resolved} <- resolved(source, item),
         playable = placed(resolved, state, place),
         {:ok, sink} <- sink(state) do
      case start_pipeline(playable, sink, state) do
        {:ok, pipeline} ->
          monitor = Process.monitor(pipeline)

          # `Started` waits for the source to say that sound began. See
          # `handle_info({:pipeline_playing, _}, _)`. A stream that never arrives
          # therefore never claims to play, and a screen shows the buffering state
          # until there is something to hear.
          {:ok,
           %State{
             state
             | source: source,
               item: item,
               playable: playable,
               pipeline: pipeline,
               monitor: monitor,
               stream_title: nil,
               artwork_path: nil,
               started_at: nil,
               asked_at: System.monotonic_time(),
               offset_ms: playable.position_ms,
               position_bytes: playable[:position_bytes],
               paused?: false,
               prefetched?: false,
               crossfade_ms: Crossfade.length_ms(),
               asked_fade?: false
           }}

        {:error, reason} ->
          fail(reason, state)
      end
    else
      {:error, reason} -> fail(reason, state)
    end
  end

  # **A source reads a service behind a page, so a resolve takes as long as that
  # service does.** The span says which source, so a person who waits for the sound
  # can see whether the wait is the network of the source or the pipeline.
  defp resolved(source, item) do
    :telemetry.span([:pifi, :player, :resolve], %{source: source}, fn ->
      {source.resolve(item), %{source: source}}
    end)
  end

  # **A resume goes on from the place that the player holds, and not from the one the
  # source reports.** A song keeps no place in its row, so Plex and Jellyfin resolve it
  # at 0 and a play after a pause started it again from the top. An episode keeps one,
  # but the item in this state was read when the track began, so its place is the one
  # from before this listen. The place held here is the one a pause just wrote, so the
  # row and the player agree. A change of output and the start after a failure rebuild
  # the pipeline of the same track, so they come here too, after `held/1`.
  #
  # The place goes only onto the file that it was measured in, and only where
  # `PiFi.Player.FileSource` can start part way through. A live stream has no place to
  # go back to. **A Plex track that the server converts starts again from the top**:
  # `Membrane.HLS.Source` reads the playlist from its first segment, so a held time
  # would make the count lie about audio that begins at 0.
  defp placed(playable, %State{playable: %{key: key}, position_bytes: bytes} = state, :held_place)
       when is_integer(bytes) do
    if playable[:key] == key and starts_part_way?(playable) do
      held_place(playable, state)
    else
      playable
    end
  end

  defp placed(playable, %State{}, _place), do: playable

  # `position_bytes` is the byte that the reader reached, which runs ahead of the sound,
  # and `PiFi.Player.FileSource` steps back from it to a frame boundary as it opens.
  defp held_place(playable, %State{} = state) do
    playable
    |> Map.put(:position_bytes, state.position_bytes || 0)
    |> Map.put(:position_ms, position_ms(state))
  end

  # `start/2` and not `start_link/2`. A link would tie the life of this process to
  # the pipeline, and a lost connection would then kill the player instead of
  # letting it start the stream again. The monitor below gives the notice that
  # this process needs, and it survives the pipeline.
  # A test names its own pipeline with `config :pifi, :pipeline, ...`, in the
  # same way that it names its own source and its own output. The pipeline of this
  # firmware runs `aplay`, and `aplay` opens a sound card, so a test of what the
  # player does at the end of a track cannot use it: the host of a build server
  # has no card. Nothing sets this in production.
  defp start_pipeline(playable, sink, _state) do
    module = Application.get_env(:pifi, :pipeline, Pipeline)

    case Membrane.Pipeline.start(module, %{
           # The whole playable goes through. A copy of each field here would need
           # a change in two places for each new field, and the first one that
           # nobody changed reached the board.
           playable: playable,
           buffer_bytes: 64 * 1024,
           sink: sink,
           parent: self()
         }) do
      {:ok, _supervisor, pipeline} -> {:ok, pipeline}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sink(%State{}) do
    output = Output.module()

    case device_in_use(output.devices()) do
      %{id: id} -> {:ok, output.sink_spec(id)}
      nil -> {:error, :no_output_device}
    end
  end

  # A person chooses a device, and that choice stays in the settings. A DAC can
  # leave the device, so a choice that names an absent card gives way to the first
  # card that is present. Silence is worse than the wrong socket.
  #
  # `sink/1` and the report of `output/0` both read this, because a settings page
  # must mark the card that the sound comes out of, and the rule is here and not
  # there.
  defp device_in_use(devices), do: device_in_use(devices, chosen_device())

  # The choice comes in, because `Enum.find/3` runs the test for each card and a read
  # of the settings is a query. A board with five cards made six of the same query.
  defp device_in_use(devices, chosen) do
    Enum.find(devices, List.first(devices), &(&1.id == chosen))
  end

  # What the cards of this device are, which one a person chose, and which one makes
  # the sound. `PiFi.Event.Device.OutputChanged` carries the same three fields, so a
  # reader keeps them and asks this process for none of them.
  defp output_report do
    devices = Output.module().devices()
    chosen = chosen_device()

    in_use =
      case device_in_use(devices, chosen) do
        %{id: id} -> id
        nil -> nil
      end

    %{devices: devices, selected: chosen, in_use: in_use}
  end

  # A page shows the local copy of a logo, and never the address of the station.
  # The content security policy of the device names `'self'` alone. A logo that the
  # cache does not hold arrives in a later event, from `PiFi.Artwork.Worker`.
  defp artwork_path(%{artwork: url}) do
    case Artwork.name(url) do
      nil ->
        # The player asks for the logo of the track that it starts, so this job tells
        # the `:player` topic when the picture arrives. See `PiFi.Artwork.Worker`.
        Artwork.Worker.enqueue(url, true)
        nil

      name ->
        "/artwork/#{name}"
    end
  end

  defp artwork_path(_track), do: nil

  defp live?(%State{playable: %{live?: live?}}), do: live?
  defp live?(%State{}), do: false

  # A person asked for music, so the device is awake. A stereo that a person presses
  # play on leaves standby, and this device does the same.
  defp waking(%State{standby?: false} = state), do: state

  defp waking(%State{} = state) do
    Settings.put(@standby_key, "false")
    announce(%State{state | standby?: false}, %Events.Standby{entered?: false})
  end

  # A skip needs four things: a source that offers one, a track with an end, a file to
  # read, and a format that a reader of frames holds. `:download` is the transport
  # that gives the file, and `PiFi.Player.FileSource` is the element that moves. All
  # four give one answer to a person: this track takes no skip.
  defp skippable?(%State{source: source, playable: playable}) do
    starts_part_way?(playable) and :skip in source.capabilities()
  end

  defp starts_part_way?(%{live?: false, transport: :download, format: format}) do
    match?({:ok, _frames}, Skip.frames(format))
  end

  defp starts_part_way?(_playable), do: false

  # **A skip of a codec whose decoder holds the state of the stream builds the
  # pipeline again.** The reader cannot move under such a decoder: it reads one
  # stream from its own beginning, and a skip hands it half of a frame and then a
  # whole one. See `PiFi.Player.Pipeline.decoder_holds_stream?/1`.
  #
  # The cost is small now. `PiFi.Output.APlayPort` keeps the sound card across a
  # pipeline, so a start no longer holds the silence of about one second unless the
  # format of the audio changed, and the file is on the card already.
  #
  # **This resolves nothing again.** The playable of the state already names the file
  # and the place, so the source reads no service and the download reads no network.
  # `PiFi.Player.FileSource` does the skip before a byte leaves it, and it reports
  # the time that it moved in the notification that a skip always sends.
  defp restarted(%State{} = state, ms) do
    playable = state.playable |> held_place(state) |> Map.put(:skip_ms, ms)

    with {:ok, sink} <- sink(state),
         state = stop_pipeline(state),
         {:ok, pipeline} <- start_pipeline(playable, sink, state) do
      announce(
        %State{
          state
          | playable: playable,
            pipeline: pipeline,
            monitor: Process.monitor(pipeline),
            started_at: nil,
            asked_at: System.monotonic_time(),
            offset_ms: playable.position_ms
        },
        %Events.Buffering{percent: 0}
      )
    else
      {:error, reason} ->
        Logger.warning("A skip could not start the pipeline again: #{inspect(reason)}")

        announce(state, %Events.Failed{reason: reason})
    end
  end

  defp ask_skip(%State{pipeline: pipeline} = state, ms) do
    Membrane.Pipeline.call(pipeline, {:skip, ms}, @skip_timeout)
    state
  catch
    :exit, _reason ->
      Logger.warning("The pipeline did not answer a skip.")

      announce(state, %Events.Failed{reason: :not_playing})
  end

  defp chosen_device do
    case Settings.fetch(@output_device_key) do
      {:ok, %{value: value}} -> value
      {:error, _reason} -> nil
    end
  end

  defp played(source, item, %State{} = state) do
    case start(source, item, state) do
      {:ok, state} ->
        state

      # `fail/2` has published the reason, so a user interface reads it from the topic.
      {:error, _reason, state} ->
        state
    end
  end

  # Says that the device is working, before it starts the work. See
  # `handle_call({:play, _}, _, _)`.
  defp buffering(%State{} = state), do: announce(state, %Events.Buffering{percent: 0})

  # The queue decides the order, so the row after this one is the row that plays next.
  # An empty queue, and either end of it, both mean the same thing to a person: there
  # is nothing that way. The code interface of Ash wraps the reason, and no caller
  # reads inside it.
  defp moved(direction) do
    case Playback.move_queue(direction) do
      {:ok, row} -> item(row.item_id)
      {:error, _reason} -> {:error, :no_more}
    end
  end

  # **A track that ran out is not a person pressing next**, and a repeat of one is the
  # difference: it plays this track again, and a press of next moves on. See
  # `PiFi.Playback.Queue.Mode`.
  defp ran_out do
    case Playback.advance_queue() do
      {:ok, row} -> item(row.item_id)
      {:error, _reason} -> {:error, :no_more}
    end
  end

  defp item(id), do: Playback.get_item(id, load: [:artwork])

  # A restored track is a paused track. A person then reads the name of the station
  # and a play control: the device selects the station and plays nothing. A stereo
  # that starts to play by itself after a power cut is a surprise.
  #
  # **The queue is what remembers.** It is in SQLite, so a reboot and a firmware upgrade
  # both leave it where it was, and the marked row of it is the track that this device
  # was playing. The list therefore comes back with the track, and a press of next moves
  # through it. A source that a person took out of use is skipped, and turning it on
  # again brings its queue back.
  defp restore_station(%State{} = state) do
    with {:ok, %{item_id: item_id}} <- Playback.queue_playing(),
         {:ok, item} <- item(item_id),
         {:ok, source} <- Source.from_slug(item.source),
         true <- Source.enabled?(source) do
      %State{state | source: source, item: item, paused?: true}
    else
      _other -> state
    end
  end

  @doc """
  Whether the device was in standby when it last wrote that state.

  **This reads the settings and not the process**, so it answers while the player is
  busy and it answers before the player has started. `PiFi.Playback.Player.idle/0`
  is the caller, and it says why.

  The player writes this each time that it enters standby and each time that it
  leaves, so the two never disagree for longer than one write.
  """
  @spec stored_standby?() :: boolean()
  def stored_standby?, do: stored_value(@standby_key) == {:ok, "true"}

  defp stored_value(key) do
    case Settings.fetch(key) do
      {:ok, %{value: value}} -> {:ok, value}
      {:error, _reason} -> :error
    end
  end

  defp restart_for_output(%State{source: nil} = state), do: state

  defp restart_for_output(%State{pipeline: nil} = state), do: state

  defp restart_for_output(%State{} = state) do
    store_position(state)

    case start(state.source, state.item, held(state), :held_place) do
      {:ok, state} -> state
      {:error, _reason, state} -> state
    end
  end

  # `aplay` owns the sound card, so closing its port is what makes the room quiet.
  # The pipeline may take its time after that. A call that no pipeline answers is a
  # pipeline that is already wedged, and the forced terminate of `stop_pipeline/1`
  # covers that case.
  # A stop leaves the device with nothing selected. The pipeline goes down in a
  # `handle_continue`, so each caller of this adds that step itself.
  defp cleared(%State{} = state) do
    store_position(state)
    release_file(state)
    silence(state)
    track_stopped(state, :requested)

    announce(
      %State{
        state
        | source: nil,
          item: nil,
          playable: nil,
          stream_title: nil,
          artwork_path: nil,
          offset_ms: 0,
          position_bytes: nil,
          paused?: false,
          # A person who stopped has no output to come back to. Without this a headset
          # reconnecting would play again something they had already stopped.
          output_lost?: false
      },
      %Events.Stopped{reason: :requested}
    )
  end

  # **The player names the track as soon as it takes it, and not when the work ends.**
  # The work runs in a continue that reads a service and stops an old pipeline, and
  # `PiFi.Plex.Companion` reads `item` to answer `buffering` rather than `stopped` for
  # exactly that window — a controller that reads `stopped` takes it for the end of the
  # music and stops the player, which cost a person every track of a playlist after the
  # first on 2026-09-15. `PiFi.AirPlay.Monitor.playing?/0` asks the same question of a
  # telephone's `TEARDOWN`.
  #
  # Everything the track that is going left behind goes with it, because a state that
  # named the new track beside the old title, artwork or place would describe neither.
  # The continue writes each of these again from the playable it resolved.
  defp accepted(%State{} = state, source, item) do
    %State{
      state
      | source: source,
        item: item,
        playable: nil,
        stream_title: nil,
        artwork_path: nil,
        started_at: nil,
        offset_ms: 0,
        position_bytes: nil,
        paused?: false,
        prefetched?: false
    }
  end

  # **A clause that hands its pipeline to the terminate continue stops naming it here.**
  # That terminate waits up to 5 seconds, and the event that says what happened has
  # already gone out, so a reader of `status/0` in between would see a device with no
  # track that is still playing, or one that is paused and playing at once. The
  # continue clears the same three fields, because `heard/2` reaches it as well.
  defp handing_over(%State{} = state) do
    %State{state | pipeline: nil, monitor: nil, started_at: nil}
  end

  defp silence(%State{pipeline: nil}), do: :ok

  defp silence(%State{pipeline: pipeline}) do
    Membrane.Pipeline.call(pipeline, :silence, @silence_timeout)
    :ok
  catch
    :exit, _reason ->
      Logger.warning("The pipeline did not answer a silence.")
      :ok
  end

  defp stop_pipeline(%State{} = state), do: state |> stop_previous() |> stop_foreground()

  # **The track under a crossfade is a pipeline that the state names as well**, and a
  # start that left it running would give a person two tracks at once. Its sink cancels
  # the fade as it stops, so the track that is left plays on alone.
  defp stop_previous(%State{previous: nil} = state), do: state

  defp stop_previous(%State{previous: previous, previous_monitor: monitor} = state) do
    if monitor, do: Process.demonitor(monitor, [:flush])

    case Membrane.Pipeline.terminate(previous, timeout: @terminate_timeout, force?: true) do
      :ok -> :ok
      {:error, :timeout} -> Logger.warning("The pipeline under the fade did not stop.")
    end

    %State{state | previous: nil, previous_monitor: nil}
  end

  defp stop_foreground(%State{pipeline: nil} = state), do: state

  # **This waits for the old pipeline, and the wait is what makes a change of track
  # work.** `PiFi.Output.APlayPort` keeps one port, and two sinks that write to it at
  # once interleave their samples into noise. The order here is what stops that: the old
  # pipeline is gone before `advance/1` builds the next one.
  #
  # The wait began as the answer to another fault, and that one is gone. Each pipeline
  # opened `aplay` of its own then, so a pipeline that started while the old one still
  # ran found the card busy, its `aplay` stopped at once, the sink broke with `:epipe`,
  # and the new pipeline died. The player started a third one 2 seconds later, so a
  # person heard the station after a wait and saw the buffering state twice.
  #
  # The monitor goes first. Without that step this stop reaches `handle_info/2`
  # as the fault of a pipeline that no person stopped, and the player then starts
  # the old station again.
  defp stop_foreground(%State{pipeline: pipeline, monitor: monitor} = state) do
    if monitor, do: Process.demonitor(monitor, [:flush])

    # `force?: true` ends a pipeline that does not answer. A stereo must play the
    # next station, and it must not wait for ever.
    case Membrane.Pipeline.terminate(pipeline, timeout: @terminate_timeout, force?: true) do
      :ok -> :ok
      {:error, :timeout} -> Logger.warning("The pipeline did not stop. Killing it.")
    end

    %State{state | pipeline: nil, monitor: nil, started_at: nil}
  end

  # **A sink that cannot open because its device went is not a stream that failed.**
  # A headset switched off takes the audio transport with it at once, the sink crashes,
  # and the restarts that follow crash the same way — a board spent all five in ten
  # seconds and cleared the track. So the output is looked at before anything is tried
  # again, and a device that has gone pauses rather than counting against the stream.
  #
  # The place is written and then held before either answer. A pipeline that died
  # reaches this with `started_at` still set, and a clock that ran on through the wait
  # put the next start, and the count of a paused track, ahead of where the sound
  # stopped.
  defp restart(%State{} = state) do
    store_position(state)
    state = state |> unheard() |> held()

    if output_gone?(state), do: paused_for_output(state), else: try_again(state)
  end

  # **The time stops where the sound stopped.** `position_ms/1` counts from `started_at`
  # against the clock, so a state that clears `started_at` without this falls back to
  # where the pipeline began, and one that keeps it counts on through a wait.
  defp held(%State{} = state) do
    %State{state | offset_ms: position_ms(state), started_at: nil}
  end

  # **A pipeline that failed before it made a sound read bytes that nobody heard.**
  # `PiFi.Player.FileSource` reports the byte it read, and it reads ahead of the sound,
  # so each start that failed in a row moved the held byte on while the time stood
  # still. The byte goes back to the one the pipeline opened at.
  defp unheard(%State{started_at: nil, playable: %{position_bytes: bytes}} = state) do
    %State{state | position_bytes: bytes}
  end

  defp unheard(%State{} = state), do: state

  defp output_gone?(%State{}) do
    case chosen_device() do
      nil -> false
      chosen -> not Enum.any?(Output.module().devices(), &(&1.id == chosen))
    end
  end

  defp paused_for_output(%State{} = state) do
    announce(
      %State{
        cancel_restart(state)
        | paused?: true,
          output_lost?: true,
          restarts: 0,
          stream_title: nil
      },
      %Events.Paused{position_ms: position_ms(state)}
    )
  end

  defp try_again(%State{restarts: restarts} = state) when restarts >= @max_restarts do
    Logger.error("The stream failed #{restarts} times. Giving up.")

    announce(
      %State{stop_pipeline(state) | restarts: 0, source: nil, item: nil},
      %Events.Failed{reason: :too_many_restarts}
    )
  end

  defp try_again(%State{} = state) do
    state = stop_pipeline(state)

    announce(
      %State{
        state
        | restarts: state.restarts + 1,
          restart_timer: Process.send_after(self(), :restart, @restart_delay)
      },
      %Events.Buffering{percent: 0}
    )
  end

  # **A pending restart belongs to the stream that failed.** Anything that a person
  # then asks for supersedes it, so a start and a stop each cancel it.
  #
  # Without this the timer of a lost stream reaches a player that already plays
  # something else, and `handle_info(:restart, …)` then starts a second pipeline beside
  # the one that runs. The second `aplay` finds the card busy, its sink breaks with
  # `:epipe`, and a person who changed station inside the two seconds of the delay
  # hears nothing.
  defp cancel_restart(%State{restart_timer: nil} = state), do: state

  # **A timer that has already fired cannot be cancelled, and its message waits in the
  # mailbox.** `Process.cancel_timer/1` answers `false` for that, and the message then
  # reaches `handle_info(:restart, …)` after the person asked for something else. This
  # takes it out of the mailbox, which is the one way to stop it.
  defp cancel_restart(%State{restart_timer: timer} = state) do
    if Process.cancel_timer(timer) == false do
      receive do
        :restart -> :ok
      after
        0 -> :ok
      end
    end

    %State{state | restart_timer: nil}
  end

  # **The history is what a person heard, and a write of it must not stop the music.**
  # An item that a sync removed while it played is gone, and the row of the history with
  # it, so this raises nothing. See the `:mark_started` action of
  # `PiFi.Playback.Item`.
  defp remember(nil), do: :ok

  defp remember(item) do
    case Playback.mark_started(item) do
      {:ok, _item} -> :ok
      {:error, reason} -> Logger.warning("The history kept nothing: #{inspect(reason)}")
    end

    :ok
  end

  defp fail(reason, %State{} = state) do
    Logger.error("The player could not start: #{inspect(reason)}")
    {:error, reason, announce(%State{state | pipeline: nil}, %Events.Failed{reason: reason})}
  end

  # A resume asks the server for the bytes from a point, so the audio that arrives
  # begins there. The count therefore adds where the stream began, and a progress
  # bar shows the place in the whole track.
  defp position_ms(%State{started_at: nil, offset_ms: offset}), do: offset

  defp position_ms(%State{started_at: at, offset_ms: offset}) do
    offset + System.monotonic_time(:millisecond) - at
  end

  # **The wait that a person feels is the press, and not the start of the pipeline.**
  # A resolve reads a service, a download reads the first bytes, and `aplay` opens the
  # card, so the one number that says how fast this device answers is the time from
  # the call to the first sound.
  defp sounded(%State{asked_at: nil}), do: :ok

  defp sounded(%State{asked_at: at} = state) do
    :telemetry.execute(
      [:pifi, :player, :sound],
      %{duration: System.monotonic_time() - at},
      %{source: state.source, live?: live?(state)}
    )
  end

  # **How long the sound lasted, and why it ended.** A track that a person stops early
  # and a track that reaches its end are the same event with another reason, so one
  # measurement answers both.
  defp track_stopped(%State{started_at: nil}, _reason), do: :ok

  defp track_stopped(%State{started_at: at} = state, reason) do
    :telemetry.execute(
      [:pifi, :player, :track],
      %{duration: System.monotonic_time(:millisecond) - at},
      %{reason: reason, source: state.source}
    )
  end

  # A track ended by itself. A podcast marks the episode played, and a station never
  # reaches this, because a live stream that ends is a network that failed.
  #
  # The mark releases the file of the track as well, so an eviction may take it. See
  # the `:mark_played` action of `PiFi.Playback.Item`.
  #
  # The row stays in the queue and the mark moves past it, so a person can go back to
  # what they heard.
  # **The music stopped only when nothing follows it.** This published the end of the
  # track and then started the next one, so every change of track said that the device
  # had stopped. A person reading a page saw that for as long as the next track took to
  # start, and a Plex controller read it as the end of the music and told the player to
  # stop.
  defp finish(%State{item: item} = state) do
    track_stopped(state, :finished)
    state = stop_pipeline(state)
    Playback.mark_played(item)

    ended =
      %State{
        state
        | playable: nil,
          stream_title: nil,
          artwork_path: nil,
          offset_ms: 0,
          position_bytes: nil
      }

    case advanced(ended) do
      {:ok, state} -> state
      {:error, _reason, failed} -> announce(failed, %Events.Stopped{reason: :finished})
      :none -> announce(ended, %Events.Stopped{reason: :finished})
    end
  end

  # The end of one track is the start of the next one. A queue with no more
  # leaves the device with the track that ended still selected, so a person reads what
  # they heard last and a play control starts it again.
  #
  # A next track that fails to start comes back with its state, because `fail/2`
  # announced `Failed` on it and a dropped state would drop the event too.
  defp advanced(%State{} = state) do
    with {:ok, item} <- ran_out(),
         {:ok, source} <- Source.from_slug(item.source),
         true <- Source.enabled?(source) do
      start(source, item, state)
    else
      _other -> :none
    end
  end

  # `keeps_place?` of the item decides whether the place is written at all, so a
  # station keeps none and an episode keeps one. See
  # `PiFi.Playback.Item.Changes.KeepPlaceOnly`.
  #
  # A track that never began has no place to keep, and writing 0 would lose the
  # place that a person already had.
  # A track that keeps no place leaves nothing for a person to go back to, so a stop is
  # the end of it and its file must stop holding the card against every eviction. The
  # `:mark_played` action does this for a track that reaches its end by itself, and a
  # person who stops half way through a song reaches that path never. Such a file
  # therefore held `keep?` for ever, and each one made the card smaller.
  #
  # A track that keeps its place is the opposite. A person goes on from where they
  # stopped, on a later day, and the file must still be there. See `keeps_place?` of
  # `PiFi.Playback.Item`.
  defp release_file(%State{item: %{keeps_place?: false, id: id}}), do: Download.release(id)

  defp release_file(%State{}), do: :ok

  defp store_position(state), do: store_position(state, position_ms(state))

  # **A clause that silences the pipeline reads the place once, before the silence.**
  # `silence/1` waits for the pipeline, and a second read of the clock after it gave the
  # row one place and the player another: 9 ms apart on a slow build server.
  defp store_position(%State{started_at: nil}, _position), do: :ok
  defp store_position(%State{item: nil}, _position), do: :ok

  defp store_position(%State{item: item} = state, position) do
    Playback.store_position(item, %{position_ms: position, position_bytes: state.position_bytes})

    :ok
  end

  # The audio of the next track arrives before a person asks for it, so the gap
  # between two tracks needs no request and no first 64 KB. See
  # `PiFi.Player.Prefetch` for what this does not remove.
  #
  # **A track whose own file is not whole reads nothing ahead.** Two downloads then
  # share one network, and the one that a person is hearing is the one that must not
  # wait. A cache entry of this track is the answer: `PiFi.Player.Download` writes
  # it when the file is whole, and never before.
  defp prefetch(%State{prefetched?: true} = state), do: state

  defp prefetch(%State{item: %{duration_ms: duration}} = state)
       when is_integer(duration) do
    if duration - position_ms(state) <= @prefetch_lead_ms and whole?(state.item) do
      ask_for_next()

      %State{state | prefetched?: true}
    else
      state
    end
  end

  defp prefetch(%State{} = state), do: state

  # **A crossfade starts before the track ends, and both tracks then play.** The state
  # moves to the next one at that moment, because that is the moment a person starts
  # hearing it, and the track that is ending keeps playing as `previous` until the port
  # says the fade is done.
  #
  # The player asks the sink and does not decide by itself. Only the sink knows the
  # shape of the audio and whether the output can sum two streams of it, and a sink of
  # an output that cannot answers nothing, which leaves the track playing to its end.
  defp crossfade(%State{crossfade_ms: 0} = state), do: state
  defp crossfade(%State{asked_fade?: true} = state), do: state
  defp crossfade(%State{previous: previous} = state) when previous != nil, do: state

  defp crossfade(%State{item: %{duration_ms: duration}} = state) when is_integer(duration) do
    if duration - position_ms(state) <= state.crossfade_ms and not live?(state) and next_up?() do
      ask_to_fade(state)
    else
      state
    end
  end

  defp crossfade(%State{} = state), do: state

  defp next_up?, do: match?({:ok, _row}, Playback.queue_next_up())

  defp ask_to_fade(%State{pipeline: pipeline} = state) do
    Membrane.Pipeline.call(pipeline, {:fade_out, state.crossfade_ms}, @silence_timeout)

    %State{state | asked_fade?: true}
  catch
    # A pipeline that will not answer is one that is already stopping, and the track
    # after it starts in the way that it always did.
    :exit, _reason -> %State{state | asked_fade?: true}
  end

  # **The bookkeeping of the track that is ending happens here and not in `finish/1`**,
  # because that track never reaches `finish/1`: it is `previous` from now on, and the
  # clause that answers for it does nothing at all.
  defp handed_over(%State{} = state) do
    ending = state.item
    outgoing = state.pipeline
    monitor = state.monitor

    with {:ok, item} <- ran_out(),
         {:ok, source} <- Source.from_slug(item.source),
         true <- Source.enabled?(source) do
      store_position(state)
      track_stopped(state, :finished)
      Playback.mark_played(ending)

      handed = %State{
        state
        | pipeline: nil,
          monitor: nil,
          playable: nil,
          stream_title: nil,
          artwork_path: nil,
          offset_ms: 0,
          position_bytes: nil
      }

      # `start/3` ends the pipeline that the state names, so the outgoing one is put
      # back afterwards and not before.
      case start(source, item, handed) do
        {:ok, started} -> fading_in(started, outgoing, monitor)
        {:error, _reason, failed} -> failed
      end
    else
      _other -> state
    end
  end

  defp fading_in(%State{pipeline: pipeline} = state, outgoing, monitor) do
    Membrane.Pipeline.call(pipeline, :fade_in, @silence_timeout)

    %State{state | previous: outgoing, previous_monitor: monitor}
  catch
    :exit, _reason -> %State{state | previous: outgoing, previous_monitor: monitor}
  end

  defp ask_for_next do
    with {:ok, row} <- Playback.queue_next_up(),
         {:ok, item} <- item(row.item_id) do
      Prefetch.ask(item)
    end
  end

  defp whole?(%{id: id}) do
    match?({:ok, _entry}, PiFi.Cache.fetch(Download.namespace(), id))
  end

  defp schedule_progress, do: Process.send_after(self(), :progress, @progress_interval)
end
