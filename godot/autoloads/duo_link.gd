extends Node

## Two-Deck play. The Robot Controller accepts a single Driver Station, so one
## Deck (the host) holds the Robocol link and relays for a second Deck (the
## guest) over ENet on the robot's WiFi. The guest mirrors the host's whole
## view (link, phase, OpModes, telemetry, configs, battery, webcam), drives its
## own gamepad slot and can STOP. INIT, START and config changes stay with the
## host.
##
## Roles settle on their own: a Deck that reaches the RC hosts and broadcasts a
## UDP beacon; a Deck the RC turns away as busy listens for that beacon and
## joins as guest. If the host goes away, the guest retries the RC and takes
## over as host. DECK_DS_DUO=off|host|guest forces a mode and
## DECK_DS_DUO_HOST=<ip> skips the beacon.

signal role_changed(role: int)
signal guest_changed(present: bool)
signal guest_slot_changed(slot: int)
## Guest side: one host event to replay locally; `kind` is one of the EV_ names.
signal mirrored(kind: StringName, args: Array)
signal guest_entered
signal guest_left(retry_rc: bool)
## Searching side: time to poke the RC again, and the first search ran dry.
signal rc_retry_due
signal search_timed_out

enum Role { SOLO, HOST, GUEST }

const PORT := 20885
const BEACON_PORT := 20886
const BEACON_MAGIC := "DECKDUO1"
const BEACON_INTERVAL := 1.0
const SEARCH_GIVE_UP := 8.0
const RC_RETRY_INTERVAL := 3.0
const PAD_HZ := 50.0
const GUEST_PAD_TIMEOUT_MS := 250
const VIDEO_MIN_INTERVAL_MS := 66
const PEER_TIMEOUT_LIMIT := 32
const PEER_TIMEOUT_MIN_MS := 1000
const PEER_TIMEOUT_MAX_MS := 3000
const SETTINGS_SECTION := "duo"

const MODE_AUTO := "auto"
const MODE_OFF := "off"
const MODE_HOST := "host"
const MODE_GUEST := "guest"

const EV_SNAPSHOT := &"snapshot"
const EV_LINK := &"link"
const EV_PHASE := &"phase"
const EV_OPMODES := &"opmodes"
const EV_SELECTED := &"selected"
const EV_TELEMETRY := &"telemetry"
const EV_ERROR := &"error"
const EV_ACTIVE_CONFIG := &"active_config"
const EV_CONFIGURATIONS := &"configurations"
const EV_CONFIGURATION := &"configuration"
const EV_DEVICE_LIST := &"device_list"
const EV_BATTERY := &"battery"
const EV_WEBCAM_FRAME := &"webcam_frame"
const EV_WEBCAM_ENDED := &"webcam_ended"

var role: int = Role.SOLO

var _mp := SceneMultiplayer.new()
var _enabled := true
var _guest_id := 0
var _guest_slot := 0
var _guest_wanted := 0
var _guest_pad := {}
var _guest_pad_ms := 0
var _last_video_ms := 0

var _searching := false
var _search_elapsed := 0.0
var _gave_up := false
var _rc_retry_accum := 0.0
var _beacon_rx: PacketPeerUDP
var _beacon_tx: PacketPeerUDP
var _beacon_accum := 0.0
var _joining := false
var _leaving_on_purpose := false
var _applying_slot := false
var _pad_accum := 0.0
var _run_base_ms := 0


func _ready() -> void:
	_enabled = bool(AppSettings.get_value(SETTINGS_SECTION, "enabled", true))
	get_tree().set_multiplayer(_mp, get_path())
	_mp.peer_connected.connect(_on_peer_connected)
	_mp.peer_disconnected.connect(_on_peer_disconnected)
	_mp.connected_to_server.connect(_on_connected_to_server)
	_mp.connection_failed.connect(_on_connection_failed)
	_mp.server_disconnected.connect(_on_server_disconnected)

	RobotClient.link_changed.connect(_on_link_changed)
	RobotClient.phase_changed.connect(_on_host_phase)
	RobotClient.opmode_list_changed.connect(_on_host_opmodes)
	RobotClient.selected_opmode_changed.connect(_on_host_selected)
	RobotClient.telemetry_received.connect(_on_host_telemetry)
	RobotClient.opmode_error_changed.connect(_on_host_error)
	RobotClient.active_config_changed.connect(_on_host_active_config)
	RobotClient.configurations_changed.connect(_on_host_configurations)
	RobotClient.user_device_list_received.connect(_on_host_device_list)
	RobotClient.battery_voltage_changed.connect(_on_host_battery)
	RobotClient.video_jpeg.connect(_on_host_video_jpeg)
	RobotClient.video_stream_ended.connect(_on_host_video_ended)
	GamepadBridge.slot_changed.connect(_on_local_slot_changed)

	if mode() == MODE_GUEST:
		begin_search("")


## --- Mode ---


## The env override wins over the Settings toggle, so a launch option can pin a
## Deck's role for a session without touching its saved preference.
func mode() -> String:
	var env := OS.get_environment("DECK_DS_DUO").to_lower()
	if env in [MODE_OFF, MODE_HOST, MODE_GUEST, MODE_AUTO]:
		return env
	return MODE_AUTO if _enabled else MODE_OFF


func is_enabled() -> bool:
	return _enabled


func set_enabled(enabled: bool) -> void:
	if enabled == _enabled:
		return
	_enabled = enabled
	AppSettings.store(SETTINGS_SECTION, {"enabled": enabled})
	if mode() != MODE_OFF:
		if role == Role.SOLO and RobotClient.link == RobotClient.Link.CONNECTED:
			_become_host()
		return
	match role:
		Role.HOST:
			_stop_hosting()
		Role.GUEST:
			_leave_guest(true)
	stop_search()


func _may_host() -> bool:
	return mode() in [MODE_AUTO, MODE_HOST]


func _may_join() -> bool:
	return mode() in [MODE_AUTO, MODE_GUEST]


func is_guest() -> bool:
	return role == Role.GUEST


func has_guest() -> bool:
	return role == Role.HOST and _guest_id != 0


func _set_role(new_role: int) -> void:
	if new_role == role:
		return
	role = new_role
	role_changed.emit(role)


## --- Host side ---


func _on_link_changed(link: int) -> void:
	if role == Role.GUEST:
		return
	if link == RobotClient.Link.CONNECTED:
		stop_search()
		if _may_host():
			_become_host()
	if role == Role.HOST:
		_send_state(&"_rx_link", [link])


func _become_host() -> void:
	if role == Role.HOST:
		return
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_server(PORT, 1)
	if err != OK:
		push_warning("DuoLink: cannot host on port %d (%s)" % [PORT, error_string(err)])
		return
	_mp.multiplayer_peer = peer
	_beacon_tx = PacketPeerUDP.new()
	_beacon_tx.set_broadcast_enabled(true)
	_beacon_tx.set_dest_address("255.255.255.255", BEACON_PORT)
	_beacon_accum = BEACON_INTERVAL
	_set_role(Role.HOST)
	print("DuoLink: hosting on port %d" % PORT)


func _stop_hosting() -> void:
	_drop_guest()
	_close_peer()
	_beacon_tx = null
	_set_role(Role.SOLO)


## Closing (rather than just dropping) the peer tells the other Deck at once
## instead of leaving it to time out.
func _close_peer() -> void:
	var peer := _mp.multiplayer_peer
	_mp.multiplayer_peer = null
	if peer is ENetMultiplayerPeer:
		(peer as ENetMultiplayerPeer).close()


func _on_peer_connected(id: int) -> void:
	if role != Role.HOST:
		return
	if _guest_id != 0:
		_disconnect_peer(id)
		return
	_guest_id = id
	_tune_peer(id)
	_guest_wanted = 0
	_guest_pad = {}
	print("DuoLink: guest joined (peer %d)" % id)
	guest_changed.emit(true)


func _on_peer_disconnected(id: int) -> void:
	if role == Role.HOST and id == _guest_id:
		print("DuoLink: guest left")
		_drop_guest()


func _drop_guest() -> void:
	if _guest_id == 0:
		return
	_guest_id = 0
	_guest_wanted = 0
	_guest_pad = {}
	_set_guest_slot(0)
	guest_changed.emit(false)


func _disconnect_peer(id: int) -> void:
	var enet := _mp.multiplayer_peer as ENetMultiplayerPeer
	if enet != null:
		enet.disconnect_peer(id)


func _tune_peer(id: int) -> void:
	var enet := _mp.multiplayer_peer as ENetMultiplayerPeer
	if enet == null:
		return
	var packet_peer := enet.get_peer(id)
	if packet_peer != null:
		packet_peer.set_timeout(PEER_TIMEOUT_LIMIT, PEER_TIMEOUT_MIN_MS, PEER_TIMEOUT_MAX_MS)


## The guest slot the host drives from the guest's packets; 0 = no guest.
func guest_slot() -> int:
	return _guest_slot if has_guest() else 0


## Neutral once the guest goes quiet, so a dropped link never leaves the robot
## holding the guest's last stick position.
func guest_pad_state() -> Dictionary:
	if _guest_pad.is_empty() or Time.get_ticks_msec() - _guest_pad_ms > GUEST_PAD_TIMEOUT_MS:
		return GamepadBridge.neutral_state()
	return _guest_pad


## The host keeps its own slot; a guest asking for it gets the other one.
func _assign_guest_slot() -> void:
	if not has_guest() or _guest_wanted == 0:
		return
	var host_slot := GamepadBridge.slot
	var other := 2 if host_slot == 1 else 1
	_set_guest_slot(_guest_wanted if _guest_wanted != host_slot else other)


func _set_guest_slot(new_slot: int) -> void:
	if new_slot == _guest_slot:
		return
	_guest_slot = new_slot
	_guest_pad = {}
	guest_slot_changed.emit(new_slot)
	if has_guest() and new_slot != 0:
		_mp.rpc(_guest_id, self, &"_rx_slot", [new_slot])


func _send_state(method: StringName, args: Array) -> void:
	if has_guest() and _mp.has_multiplayer_peer():
		_mp.rpc(_guest_id, self, method, args)


func _snapshot() -> Dictionary:
	return {
		"link": RobotClient.link,
		"phase": RobotClient.phase,
		"opmode": RobotClient.current_opmode,
		"elapsed": RobotClient.run_elapsed(),
		"opmodes": RobotClient.opmodes,
		"selected": RobotClient.selected_opmode,
		"error": RobotClient.opmode_error,
		"active_config": RobotClient.active_configuration,
		"configurations": RobotClient.configurations,
		"device_list": RobotClient.user_device_list,
		"battery": RobotClient.battery_volts,
	}


func _on_host_phase(phase: int, opmode_name: String) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_phase", [phase, opmode_name, RobotClient.run_elapsed()])


func _on_host_opmodes(list: Array) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_opmodes", [list])


func _on_host_selected(opmode_name: String) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_selected", [opmode_name])


func _on_host_telemetry(entries: Array) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_telemetry", [entries])


func _on_host_error(text: String) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_error", [text])


func _on_host_active_config(config: Dictionary) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_active_config", [config])


func _on_host_configurations(configs: Array) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_configurations", [configs])


func _on_host_device_list(json: String) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_device_list", [json])


func _on_host_battery(volts: float) -> void:
	if role == Role.HOST:
		_send_state(&"_rx_battery", [volts])


## Only the RC webcam needs relaying: the guest reaches the Limelight's HTTP
## stream on the hub directly. Frames go unreliable on purpose, past the MTU
## (ENet fragments them and Godot warns once): a frame that loses a fragment is
## dropped rather than retransmitted late, which is what live video wants.
func _on_host_video_jpeg(source: String, jpeg: PackedByteArray) -> void:
	if source != "webcam" or not has_guest():
		return
	var now := Time.get_ticks_msec()
	if now - _last_video_ms < VIDEO_MIN_INTERVAL_MS:
		return
	_last_video_ms = now
	_mp.rpc(_guest_id, self, &"_rx_video", [jpeg])


func _on_host_video_ended(source: String) -> void:
	if source == "webcam" and role == Role.HOST:
		_send_state(&"_rx_video_ended", [])


func send_config_xml(xml: String) -> void:
	_send_state(&"_rx_configuration", [xml])


func _is_guest_sender() -> bool:
	return role == Role.HOST and _guest_id != 0 and _mp.get_remote_sender_id() == _guest_id


## --- Guest -> host RPCs (run on the host) ---

@rpc("any_peer", "call_remote", "reliable", 0)
func _tx_hello(wanted_slot: int) -> void:
	if not _is_guest_sender():
		return
	_mp.rpc(_guest_id, self, &"_rx_snapshot", [_snapshot()])
	_guest_wanted = clampi(wanted_slot, 1, 2)
	_assign_guest_slot()


@rpc("any_peer", "call_remote", "reliable", 0)
func _tx_want_slot(wanted_slot: int) -> void:
	if not _is_guest_sender():
		return
	_guest_wanted = clampi(wanted_slot, 1, 2)
	_assign_guest_slot()
	if _guest_slot != _guest_wanted:
		_mp.rpc(_guest_id, self, &"_rx_slot", [_guest_slot])


@rpc("any_peer", "call_remote", "unreliable_ordered", 3)
func _tx_pad(state: Dictionary) -> void:
	if not _is_guest_sender():
		return
	_guest_pad = state
	_guest_pad_ms = Time.get_ticks_msec()


@rpc("any_peer", "call_remote", "reliable", 0)
func _tx_stop() -> void:
	if _is_guest_sender():
		RobotClient.stop_opmode()


@rpc("any_peer", "call_remote", "reliable", 0)
func _tx_request(kind: String, arg: Dictionary) -> void:
	if not _is_guest_sender():
		return
	match kind:
		"configurations":
			RobotClient.request_configurations()
		"active_config":
			RobotClient.request_active_config()
		"device_types":
			RobotClient.request_user_device_types()
		"configuration":
			RobotClient.request_particular_configuration(arg, true)


## --- Guest side ---


## Starts listening for a host's beacon. `peer` is the busy RC, for the notice.
func begin_search(_peer: String) -> bool:
	if not _may_join() or role != Role.SOLO:
		return false
	if not _searching:
		_searching = true
		_search_elapsed = 0.0
		_gave_up = false
		_rc_retry_accum = 0.0
		_open_beacon_rx()
	var direct := OS.get_environment("DECK_DS_DUO_HOST")
	if not direct.is_empty():
		_join(direct)
	return true


func stop_search() -> void:
	_searching = false
	_gave_up = false
	if _beacon_rx != null:
		_beacon_rx.close()
		_beacon_rx = null


func is_searching() -> bool:
	return _searching


func _open_beacon_rx() -> void:
	if _beacon_rx != null:
		return
	_beacon_rx = PacketPeerUDP.new()
	var err := _beacon_rx.bind(BEACON_PORT)
	if err != OK:
		push_warning(
			"DuoLink: cannot listen for hosts on %d (%s)" % [BEACON_PORT, error_string(err)]
		)
		_beacon_rx = null


func _poll_beacons() -> void:
	if _beacon_rx == null:
		return
	while _beacon_rx.get_available_packet_count() > 0:
		var text := _beacon_rx.get_packet().get_string_from_utf8()
		var ip := _beacon_rx.get_packet_ip()
		if text.begins_with(BEACON_MAGIC) and not ip.is_empty() and not _joining:
			_join(ip)


func _join(ip: String) -> void:
	if _joining or role != Role.SOLO:
		return
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_client(ip, PORT)
	if err != OK:
		push_warning("DuoLink: cannot reach host %s (%s)" % [ip, error_string(err)])
		return
	_joining = true
	_mp.multiplayer_peer = peer
	print("DuoLink: joining host %s" % ip)


func _on_connected_to_server() -> void:
	_joining = false
	stop_search()
	_leaving_on_purpose = false
	_tune_peer(1)
	_set_role(Role.GUEST)
	guest_entered.emit()
	_mp.rpc(1, self, &"_tx_hello", [GamepadBridge.slot])
	print("DuoLink: joined as guest")


func _on_connection_failed() -> void:
	_joining = false
	_mp.multiplayer_peer = null


func _on_server_disconnected() -> void:
	_leave_guest(not _leaving_on_purpose)


## Leaving on purpose keeps the Deck idle; losing the host retries the RC, which
## the departed host has just freed, so this Deck takes over as host.
func leave() -> void:
	if role != Role.GUEST:
		return
	_leaving_on_purpose = true
	_leave_guest(false)


func _leave_guest(retry_rc: bool) -> void:
	_joining = false
	_close_peer()
	if role != Role.GUEST:
		return
	_set_role(Role.SOLO)
	print("DuoLink: left host")
	if retry_rc and mode() == MODE_GUEST:
		begin_search("")
	guest_left.emit(retry_rc and mode() == MODE_AUTO)


## On the guest, the slot shown for the host's Deck.
func host_slot() -> int:
	if not is_guest():
		return 0
	return 2 if GamepadBridge.slot == 1 else 1


func run_elapsed() -> float:
	return maxf(0.0, (Time.get_ticks_msec() - _run_base_ms) / 1000.0)


func request_stop() -> void:
	if is_guest():
		_mp.rpc(1, self, &"_tx_stop", [])


func request(kind: String, arg := {}) -> void:
	if is_guest():
		_mp.rpc(1, self, &"_tx_request", [kind, arg])


func _on_local_slot_changed(new_slot: int) -> void:
	if role == Role.HOST:
		_assign_guest_slot()
	elif is_guest() and not _applying_slot:
		_mp.rpc(1, self, &"_tx_want_slot", [new_slot])


## --- Host -> guest RPCs (run on the guest) ---

@rpc("authority", "call_remote", "reliable", 0)
func _rx_snapshot(s: Dictionary) -> void:
	_run_base_ms = Time.get_ticks_msec() - int(float(s.get("elapsed", 0.0)) * 1000.0)
	mirrored.emit(EV_SNAPSHOT, [s])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_slot(new_slot: int) -> void:
	_applying_slot = true
	GamepadBridge.set_slot(new_slot)
	_applying_slot = false


@rpc("authority", "call_remote", "reliable", 0)
func _rx_link(link: int) -> void:
	mirrored.emit(EV_LINK, [link])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_phase(phase: int, opmode_name: String, elapsed: float) -> void:
	_run_base_ms = Time.get_ticks_msec() - int(elapsed * 1000.0)
	mirrored.emit(EV_PHASE, [phase, opmode_name])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_opmodes(list: Array) -> void:
	mirrored.emit(EV_OPMODES, [list])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_selected(opmode_name: String) -> void:
	mirrored.emit(EV_SELECTED, [opmode_name])


@rpc("authority", "call_remote", "unreliable_ordered", 1)
func _rx_telemetry(entries: Array) -> void:
	mirrored.emit(EV_TELEMETRY, [entries])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_error(text: String) -> void:
	mirrored.emit(EV_ERROR, [text])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_active_config(config: Dictionary) -> void:
	mirrored.emit(EV_ACTIVE_CONFIG, [config])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_configurations(configs: Array) -> void:
	mirrored.emit(EV_CONFIGURATIONS, [configs])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_configuration(xml: String) -> void:
	mirrored.emit(EV_CONFIGURATION, [xml])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_device_list(json: String) -> void:
	mirrored.emit(EV_DEVICE_LIST, [json])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_battery(volts: float) -> void:
	mirrored.emit(EV_BATTERY, [volts])


@rpc("authority", "call_remote", "unreliable_ordered", 2)
func _rx_video(jpeg: PackedByteArray) -> void:
	var image := Image.new()
	if image.load_jpg_from_buffer(jpeg) != OK:
		return
	mirrored.emit(EV_WEBCAM_FRAME, [ImageTexture.create_from_image(image)])


@rpc("authority", "call_remote", "reliable", 0)
func _rx_video_ended() -> void:
	mirrored.emit(EV_WEBCAM_ENDED, [])


## --- Per-frame work ---


func _process(delta: float) -> void:
	match role:
		Role.HOST:
			_tick_beacon(delta)
		Role.GUEST:
			_tick_guest_pad(delta)
		Role.SOLO:
			_tick_search(delta)


func _tick_beacon(delta: float) -> void:
	if _beacon_tx == null or RobotClient.link != RobotClient.Link.CONNECTED:
		return
	_beacon_accum += delta
	if _beacon_accum < BEACON_INTERVAL:
		return
	_beacon_accum = 0.0
	_beacon_tx.put_packet(("%s %d" % [BEACON_MAGIC, PORT]).to_utf8_buffer())


func _tick_search(delta: float) -> void:
	if not _searching:
		return
	_poll_beacons()
	_search_elapsed += delta
	if not _gave_up and _search_elapsed >= SEARCH_GIVE_UP:
		_gave_up = true
		search_timed_out.emit()
	if _joining:
		return
	_rc_retry_accum += delta
	if _rc_retry_accum < RC_RETRY_INTERVAL:
		return
	_rc_retry_accum = 0.0
	var direct := OS.get_environment("DECK_DS_DUO_HOST")
	if not direct.is_empty():
		_join(direct)
	if mode() == MODE_AUTO:
		rc_retry_due.emit()


## Sends this Deck's own slot to the host. Phases with no OpMode running send
## nothing, same as a solo Deck; UI navigation sends neutral.
func _tick_guest_pad(delta: float) -> void:
	if RobotClient.phase not in [RobotClient.Phase.INIT, RobotClient.Phase.RUNNING]:
		return
	_pad_accum += delta
	if _pad_accum < 1.0 / PAD_HZ:
		return
	_pad_accum = fmod(_pad_accum, 1.0 / PAD_HZ)
	var device = GamepadBridge.device_for_slot(GamepadBridge.slot)
	var neutral: bool = GamepadBridge.is_unclaimed(device) or RobotClient.nav_active()
	var state := GamepadBridge.neutral_state() if neutral else GamepadBridge.full_state(device)
	_mp.rpc(1, self, &"_tx_pad", [state])


## No close() here: closing ENet during engine shutdown crashes Godot 4.7.1.
## The other Deck notices within the peer timeout instead.
func _exit_tree() -> void:
	_guest_id = 0
	_mp.multiplayer_peer = null
	stop_search()
