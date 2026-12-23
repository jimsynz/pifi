defmodule PiFi.Bluetooth.Bus do
  @moduledoc """
  The connection to the system bus, and the one place that talks to BlueZ.

  **BlueZ speaks D-Bus and nothing else.** There is no command to drive it with and no
  socket of its own: pairing, the list of devices and every property of an adapter come
  over the bus. `PiFi.Bluetooth` starts the daemons and this talks to them.

  ## It holds the connection open

  A connection is a process, and BlueZ publishes changes on it: a device that came
  within range, a pairing that finished, a headset that went away. BlueZ also ties a
  discovery and a pairing agent to the connection that asked for them, and ends both when
  it closes. So this holds one connection and the parts above it ask through it.

  ## A call runs in the process that makes it

  `call/4` and `objects/1` borrow the connection and wait for the reply themselves.
  `Pair` can wait most of a minute for a person to press a button, and a signal that a
  headset went away must not queue behind that.

  ## A lost connection stops this process

  The match rules, the exported agent and its registration all belong to the connection,
  so a new one starts with none of them. `PiFi.Bluetooth` is `:rest_for_one`, so stopping
  here restarts `PiFi.Bluetooth.Agent` and `PiFi.Bluetooth.Watcher` as well, and each one
  sets itself up again.
  """

  use GenServer

  require Logger

  @address "unix:path=/run/dbus/system_bus_socket"
  @instance :pifi_bluetooth
  @bluez "org.bluez"
  @object_manager "org.freedesktop.DBus.ObjectManager"
  @root "/"

  # From `dbus/include/dbus.hrl`, which Elixir can't include.
  @field_path 1
  @field_interface 2
  @field_member 3
  @field_sender 7

  # A person has to press a button on a speaker for some of these, so the wait is theirs
  # and not the network's.
  @method_timeout :timer.seconds(55)
  @objects_timeout :timer.seconds(10)

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            connection: pid() | nil,
            watchers: MapSet.t({path :: String.t(), pid()})
          }

    defstruct connection: nil, watchers: MapSet.new()
  end

  @typedoc """
  The arguments of a method: their D-Bus types, and one value for each.

  A variant says its own type, as `{:dbus_variant, :boolean, true}`.
  """
  @type arguments :: {types :: [term()], values :: [term()]}

  @doc false
  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)

  @doc """
  Whether the bus is reachable now.
  """
  @spec connected?() :: boolean()
  def connected?, do: match?({:ok, _connection}, connection())

  @doc """
  The connection itself, for `PiFi.Bluetooth.Agent` to serve an object on.
  """
  @spec connection() :: {:ok, pid()} | {:error, term()}
  def connection, do: ask(:connection)

  @doc """
  Everything that BlueZ knows about, by object path.

  `/org/bluez/hci0` is an adapter and `/org/bluez/hci0/dev_XX_XX_XX_XX_XX_XX` is a
  device it has seen. Each one carries the interfaces it offers and their properties.
  """
  @spec objects(String.t()) :: {:ok, map()} | {:error, term()}
  def objects(service \\ @bluez) do
    invoke(
      service,
      root_of(service),
      @object_manager,
      "GetManagedObjects",
      {[], []},
      @objects_timeout
    )
  end

  @doc """
  Call a method on one BlueZ object.

  `path` is an object path such as `/org/bluez/hci0`, `interface` names the interface
  that carries the method, and `arguments` is the types and the values in the order the
  method takes them.

  A method that returns nothing answers `{:ok, :undefined}`. An error of BlueZ is
  `{:error, {name, text}}`, or `{:error, name}` when it says nothing more, and both are
  strings. No reply in time is `{:error, :timeout}`, and BlueZ may still finish the job.
  """
  @spec call(String.t(), String.t(), String.t(), arguments()) :: {:ok, term()} | {:error, term()}
  def call(path, interface, method, arguments \\ {[], []}) do
    invoke(@bluez, path, interface, method, arguments, @method_timeout)
  end

  @doc """
  Ask BlueZ to tell a process when something about the object at `path` changes.

  **BlueZ says what happened and nothing else asks it to.** A headset that connects or
  goes away changes no file and raises no kernel event, so a part of this firmware that
  wanted to know had to poll — and `objects/0` is a round trip that reads every device
  BlueZ has ever seen.

  The watcher is sent `{:signal, sender, interface, member, path, arguments}` for every
  signal of that object, and picks out the ones it wants.
  """
  @spec watch(String.t(), pid(), String.t()) :: :ok | {:error, term()}
  def watch(path, watcher \\ self(), service \\ @bluez) do
    case ask({:watch, service, path, watcher}, :timer.seconds(10)) do
      {:ok, _connection} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # **Bluetooth is off on a device that nobody asked for it, and off is not a crash.**
  # A page that lists speakers runs whether the daemons do or not, and a `GenServer.call`
  # to a process that is not there exits the caller rather than answering it.
  defp ask(message, timeout \\ 5_000) do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :not_running}
      pid -> GenServer.call(pid, message, timeout)
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp invoke(service, path, interface, method, arguments, timeout) do
    with {:ok, connection} <- connection() do
      message =
        :dbus_method_call.build(method, path, arguments,
          interface: interface,
          destination: service
        )

      :dbus_rpc.call(connection, message, timeout)
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # **BlueALSA answers `GetManagedObjects` on its own path and not on `/`.** BlueZ takes
  # the root, and asking BlueALSA there answers nothing at all.
  defp root_of(@bluez), do: @root
  defp root_of(_service), do: "/org/bluealsa"

  @doc false
  @impl GenServer
  def init(_options) do
    # `:dbus.start_link/2` links its supervisor to this process, so a bus that isn't there
    # would otherwise take this down instead of answering an error.
    Process.flag(:trap_exit, true)

    {:ok, %State{}, {:continue, :connect}}
  end

  @doc false
  @impl GenServer
  # **A bus that is not there is not an error worth stopping for.** The daemons start
  # beside this one, so a connection that failed is a reason to say so and carry on:
  # `PiFi.Bluetooth` restarts the group when the bus goes, and nothing above this can do
  # anything with a crash here.
  def handle_continue(:connect, %State{} = state) do
    with {:ok, _supervisor} <- :dbus.start_link(@address, name: @instance),
         connection when is_pid(connection) <- :dbus.get_conn(@instance) do
      Process.monitor(connection)
      :ok = :dbus_connection.subscribe(connection)
      Logger.info("Bluetooth reached the system bus.")

      {:noreply, %State{state | connection: connection}}
    else
      other ->
        Logger.warning("Bluetooth did not reach the system bus: #{inspect(other)}")

        {:noreply, state}
    end
  end

  @doc false
  @impl GenServer
  def handle_call(_message, _from, %State{connection: nil} = state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call(:connection, _from, %State{} = state) do
    {:reply, {:ok, state.connection}, state}
  end

  def handle_call({:watch, service, path, watcher}, _from, %State{} = state) do
    rule = [type: :signal, sender: service, path: path]

    case :dbus_bus.add_match(:dbus.get_proxy(@instance), rule) do
      :ok ->
        watchers = MapSet.put(state.watchers, {path, watcher})

        {:reply, {:ok, state.connection}, %State{state | watchers: watchers}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @doc false
  @impl GenServer
  # **Every match rule of the connection arrives here**, and the bus adds signals of its
  # own such as `NameAcquired`, so the path decides who hears about each one.
  def handle_info({:dbus, _connection, :signal, _serial, message}, %State{} = state) do
    path = :dbus_message.find_field(@field_path, message)

    signal =
      {:signal, :dbus_message.find_field(@field_sender, message),
       :dbus_message.find_field(@field_interface, message),
       :dbus_message.find_field(@field_member, message), path, :dbus_message.get_body(message)}

    for {^path, watcher} <- state.watchers, do: send(watcher, signal)

    {:noreply, state}
  end

  def handle_info(
        {:DOWN, _monitor, :process, connection, reason},
        %State{connection: connection} = state
      ) do
    Logger.warning("Bluetooth lost the system bus: #{inspect(reason)}. Connecting again.")

    {:stop, {:shutdown, {:connection_down, reason}}, state}
  end

  def handle_info(_message, %State{} = state), do: {:noreply, state}

  @doc false
  @impl GenServer
  # The library registers its processes by name, so they have to be gone before the next
  # start of this one asks for the same names.
  def terminate(_reason, %State{connection: nil}), do: :ok

  def terminate(_reason, %State{}) do
    :dbus.stop(@instance)
  catch
    :exit, _reason -> :ok
  end
end
