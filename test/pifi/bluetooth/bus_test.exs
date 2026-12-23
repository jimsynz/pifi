defmodule PiFi.Bluetooth.BusTest do
  use ExUnit.Case, async: true

  alias PiFi.Bluetooth.Bus
  alias PiFi.Bluetooth.Monitor

  # A laptop runs no system bus, and everything above this has its tests there.
  test "asking a bus that is not there gives an answer rather than raising" do
    refute Bus.connected?()
  end

  describe "a signal from the bus" do
    setup do
      path = "/org/bluez/hci0/dev_AA_BB_CC_DD_EE_FF"
      state = %Bus.State{connection: self(), watchers: MapSet.new([{path, self()}])}

      %{path: path, state: state}
    end

    test "reaches the watcher of its path in the shape the watcher reads", context do
      Bus.handle_info(signal(context.path), context.state)

      assert_receive {:signal, _sender, interface, member, path, arguments}
      assert path == context.path
      assert Monitor.connection_signal?(interface, member, arguments)
    end

    test "of another path reaches nobody", context do
      Bus.handle_info(signal("/org/bluez/hci0"), context.state)

      refute_received {:signal, _sender, _interface, _member, _path, _arguments}
    end
  end

  # The agent and the watcher set themselves up on one connection, and only a restart of
  # the group sets them up on the next.
  test "a lost connection stops it" do
    state = %Bus.State{connection: self()}

    assert {:stop, {:shutdown, {:connection_down, :closed}}, ^state} =
             Bus.handle_info({:DOWN, make_ref(), :process, self(), :closed}, state)
  end

  defp signal(path) do
    connected = %{"Connected" => {:dbus_variant, :boolean, true}}

    {:ok, message} =
      path
      |> :dbus_signal.build(
        "org.freedesktop.DBus.Properties",
        "PropertiesChanged",
        {[:string, {:dict, :string, :variant}, {:array, :string}],
         ["org.bluez.Device1", connected, []]}
      )
      |> :dbus_message.as_received(1)

    {:dbus, self(), :signal, 1, message}
  end
end
