extends Node

signal connection_changed(connected: bool)
signal link_changed(link: int)
signal connection_notice(text: String)
signal opmode_list_changed(opmodes: Array)
signal phase_changed(phase: int, opmode_name: String)
signal selected_opmode_changed(opmode_name: String)
signal telemetry_received(entries: Array)
signal opmode_error_changed(text: String)
signal system_telemetry_shown_changed(shown: bool)
signal active_config_changed(config: Dictionary)
signal configurations_changed(configs: Array)
signal configuration_received(xml: String)
signal scan_result_received(xml: String)
signal user_device_list_received(json: String)
signal lynx_modules_received(json: String)
signal battery_voltage_changed(volts: float)
signal video_frame(source: String, texture: Texture2D)
signal video_stream_ended(source: String)
signal video_jpeg(source: String, jpeg: PackedByteArray)

enum Phase { DISCONNECTED, IDLE, INIT, RUNNING }
enum Link { DISCONNECTED, CONNECTING, CONNECTED }

const GAMEPAD_HZ := 50.0
const BUSY_NOTICE := (
	"The Robot Controller at %s is already connected to another Driver Station. "
	+ "Disconnect it there, then select DISCONNECTED to try again."
)
const SEARCH_NOTICE := (
	"The Robot Controller at %s is busy with another Driver Station. "
	+ "Looking for a host Deck to join as guest..."
)
const NO_HOST_NOTICE := (
	"No host Deck has answered yet. If the robot's other Driver Station is a Deck, "
	+ "make sure Two-Deck Play is on there. Still listening."
)
const WEBCAM := "webcam"

const LOCATION_RESOURCE := "RESOURCE"
const LOCATION_LOCAL := "LOCAL_STORAGE"
const LOCATION_NONE := "NONE"

## Falls back to the Control Hub's own address (the Limelight's Ethernet-over-USB
## link is reachable there too) — same default peer Robocol itself tries first,
## see DEFAULT_PEER_ADDRS in robocol/src/lib.rs. DECK_LIMELIGHT_STREAM overrides
## this for any other topology (direct-to-PC via mDNS, RC phone AP, ...).
const DEFAULT_LIMELIGHT_STREAM := "http://192.168.43.1:5800/"

var phase: int = Phase.DISCONNECTED
var link: int = Link.DISCONNECTED
var selected_opmode := ""
var opmodes: Array = []
var configurations: Array = []
var active_configuration: Dictionary = {}
var opmode_error := ""
var show_system_telemetry := true
var current_opmode := ""
var battery_volts := 0.0
var user_device_list := ""

var _reselect_after_stop := ""
var _bridge = null
var _gamepad_accum := 0.0
var _slot_active := {}
var _busy_peer := ""
var _config_requesters: Array[bool] = []  # FIFO: was each pending config read asked by the guest?


func _ready() -> void:
	GamepadBridge.slot_changed.connect(_on_slot_changed)
	DuoLink.mirrored.connect(_on_duo_mirrored)
	DuoLink.guest_entered.connect(_enter_guest)
	DuoLink.guest_left.connect(_exit_guest)
	DuoLink.guest_changed.connect(_on_duo_guest_changed)
	DuoLink.rc_retry_due.connect(_on_duo_rc_retry)
	DuoLink.search_timed_out.connect(_on_duo_search_timed_out)

	if not ClassDB.class_exists("RobocolBridge"):
		push_error(
			"RobotClient: RobocolBridge extension not built — run `cargo build -p robocol_godot` in rust/"
		)
		return

	_assert_phase_constants_match()
	_bridge = ClassDB.instantiate("RobocolBridge")
	add_child(_bridge)
	_bridge.connection_changed.connect(_on_bridge_connection_changed)
	_bridge.peer_busy.connect(_on_bridge_peer_busy)
	_bridge.opmode_list_changed.connect(_on_bridge_opmode_list)
	_bridge.phase_changed.connect(_on_bridge_phase_changed)
	_bridge.telemetry_received.connect(_on_bridge_telemetry)
	_bridge.stacktrace_received.connect(_on_bridge_stacktrace)
	_bridge.active_config_changed.connect(_on_bridge_active_config)
	_bridge.configurations_changed.connect(_on_bridge_configurations)
	_bridge.configuration_received.connect(_on_bridge_configuration)
	_bridge.scan_result_received.connect(scan_result_received.emit)
	_bridge.user_device_list_received.connect(_on_bridge_device_list)
	_bridge.lynx_modules_received.connect(lynx_modules_received.emit)
	_bridge.battery_voltage_changed.connect(_on_bridge_battery)
	_bridge.video_frame.connect(_on_bridge_video_frame)
	_bridge.video_jpeg.connect(_on_bridge_video_jpeg)
	_bridge.video_stream_ended.connect(_on_bridge_video_ended)
	_bridge.client_error.connect(
		func(message: String) -> void: push_warning("RobocolBridge: " + message)
	)

	print("RobotClient: RobocolBridge backend")
	_setup_video_streams()
	if DuoLink.mode() == DuoLink.MODE_GUEST:
		# A forced guest never contacts the RC; DuoLink finds a host instead.
		_set_link(Link.CONNECTING)
		return
	var peers := PackedStringArray()
	var peer_env := OS.get_environment("DECK_DS_PEER")
	if not peer_env.is_empty():
		peers.append(peer_env)
	var bind_env := OS.get_environment("DECK_DS_BIND_PORT")
	var peer_port_env := OS.get_environment("DECK_DS_PEER_PORT")
	_bridge.start_client(
		peers,
		-1 if bind_env.is_empty() else int(bind_env),
		-1 if peer_port_env.is_empty() else int(peer_port_env)
	)
	_set_link(Link.CONNECTING)


func _assert_phase_constants_match() -> void:
	for phase_name in Phase.keys():
		var rust_value: int = ClassDB.class_get_integer_constant(
			&"RobocolBridge", "PHASE_" + phase_name
		)
		assert(
			rust_value == Phase[phase_name],
			(
				"RobotClient.Phase.%s (%d) != RobocolBridge.PHASE_%s (%d)"
				% [phase_name, Phase[phase_name], phase_name, rust_value]
			)
		)


## The RC webcam needs no registration call — it rides the Robocol connection
## itself and arrives as "webcam" video_frame/video_stream_ended signals.
func _setup_video_streams() -> void:
	var limelight := OS.get_environment("DECK_LIMELIGHT_STREAM")
	if limelight.is_empty():
		limelight = DEFAULT_LIMELIGHT_STREAM
	_bridge.add_video_stream("limelight", limelight)


func set_link_enabled(enabled: bool) -> void:
	if _is_guest():
		if not enabled:
			DuoLink.leave()
		return
	if DuoLink.mode() == DuoLink.MODE_GUEST:
		connection_notice.emit("")
		if enabled and DuoLink.begin_search(""):
			_set_link(Link.CONNECTING)
		else:
			DuoLink.stop_search()
			_set_link(Link.DISCONNECTED)
		return
	# A fresh attempt starts the busy -> find-host sequence over.
	DuoLink.stop_search()
	_busy_peer = ""
	if enabled:
		connection_notice.emit("")
		_set_link(Link.CONNECTING)
		_bridge.connect_rc()
	else:
		_set_link(Link.DISCONNECTED)
		_bridge.disconnect_rc()


func _set_link(new_link: int) -> void:
	if new_link == link:
		return
	link = new_link
	link_changed.emit(new_link)


func select_opmode(opmode_name: String) -> void:
	if _is_guest():
		return
	if phase == Phase.IDLE:
		selected_opmode = opmode_name
		selected_opmode_changed.emit(opmode_name)
	_bridge.select_opmode(opmode_name)


func init_opmode() -> void:
	if _is_guest():
		return
	clear_opmode_error()
	_bridge.init_opmode()


func clear_opmode_error() -> void:
	if opmode_error.is_empty():
		return
	opmode_error = ""
	opmode_error_changed.emit("")


func start_opmode() -> void:
	if _is_guest():
		return
	_bridge.start_opmode()


func stop_opmode() -> void:
	if _is_guest():
		DuoLink.request_stop()
		return
	_reselect_after_stop = selected_opmode if phase in [Phase.INIT, Phase.RUNNING] else ""
	_bridge.stop_opmode()


func run_elapsed() -> float:
	if phase != Phase.RUNNING:
		return 0.0
	if _is_guest():
		return DuoLink.run_elapsed()
	return _bridge.run_elapsed() if _bridge != null else 0.0


func nav_active() -> bool:
	return GripInput.ui_nav_active or phase in [Phase.IDLE, Phase.DISCONNECTED]


func set_show_system_telemetry(shown: bool) -> void:
	if shown == show_system_telemetry:
		return
	show_system_telemetry = shown
	system_telemetry_shown_changed.emit(shown)


## System entries lead, tinted; opmode telemetry follows in its own order. The
## caller passes the theme-fitted tint so the lines survive a light panel.
func format_telemetry(
	entries: Array, system_color := ThemeTokens.STATUS_COLORS[&"system"] as Color
) -> String:
	var tint := system_color.to_html(false)
	var system := PackedStringArray()
	var lines := PackedStringArray()
	for e in entries:
		if e.phase == "SYSTEM":
			if show_system_telemetry:
				system.append("[color=#%s]%s[/color]" % [tint, e.key])
			continue
		if FieldContract.consumed(e):
			continue
		lines.append(e.key if str(e.value).is_empty() else "%s: %s" % [e.key, e.value])
	return "\n".join(system + lines)


func request_active_config() -> void:
	if _is_guest():
		DuoLink.request("active_config")
		return
	_bridge.request_active_config()


func request_configurations() -> void:
	if _is_guest():
		DuoLink.request("configurations")
		return
	_bridge.request_configurations()


## `for_guest` routes the reply to the guest Deck instead of this Deck's own
## config page. The RC answers config reads in the order they were asked.
func request_particular_configuration(config: Dictionary, for_guest := false) -> void:
	if _is_guest():
		DuoLink.request("configuration", config)
		return
	_config_requesters.append(for_guest)
	_bridge.request_particular_configuration(config)


func activate_configuration(config: Dictionary) -> void:
	if _is_guest():
		return
	_bridge.activate_configuration(config)


func delete_configuration(config: Dictionary) -> void:
	if _is_guest():
		return
	_bridge.delete_configuration(config)


func scan() -> void:
	if _is_guest():
		return
	_bridge.scan()


func request_user_device_types() -> void:
	if _is_guest():
		DuoLink.request("device_types")
		return
	_bridge.request_user_device_types()


func save_configuration(meta: Dictionary, xml: String) -> void:
	if _is_guest():
		return
	_bridge.save_configuration(JSON.stringify(meta), xml)


## Mirrors RobotConfigFile.isReadOnly() in the SDK.
static func location_is_read_only(location: String) -> bool:
	return location == LOCATION_RESOURCE or location == LOCATION_NONE


func config_is_active(meta: Dictionary) -> bool:
	return (
		not active_configuration.is_empty()
		and active_configuration.get("name") == meta.get("name")
		and active_configuration.get("location") == meta.get("location")
	)


func _process(delta: float) -> void:
	if _bridge == null or _is_guest() or phase == Phase.DISCONNECTED or phase == Phase.IDLE:
		return
	_gamepad_accum += delta
	if _gamepad_accum < 1.0 / GAMEPAD_HZ:
		return
	_gamepad_accum = fmod(_gamepad_accum, 1.0 / GAMEPAD_HZ)

	# A guest Deck owns one slot outright; its packets arrive through DuoLink.
	var guest_slot := DuoLink.guest_slot()
	for slot_n in GamepadBridge.SLOTS:
		if slot_n == guest_slot:
			_bridge.send_gamepad(slot_n, DuoLink.guest_pad_state())
			_slot_active[slot_n] = true
			continue
		var device = GamepadBridge.device_for_slot(slot_n)
		var unclaimed := GamepadBridge.is_unclaimed(device)
		if unclaimed and not _slot_active.get(slot_n, false):
			continue
		var use_neutral := unclaimed or nav_active()
		_bridge.send_gamepad(
			slot_n,
			GamepadBridge.neutral_state() if use_neutral else GamepadBridge.full_state(device)
		)
		_slot_active[slot_n] = not unclaimed


func _on_slot_changed(new_slot: int) -> void:
	if _bridge == null or _is_guest() or phase == Phase.DISCONNECTED:
		return
	var vacated := 1 if new_slot == 2 else 2
	if vacated != DuoLink.guest_slot():
		_bridge.send_gamepad(vacated, GamepadBridge.neutral_state())


## --- Two-Deck play (DuoLink drives these through its signals) ---


## A guest Deck mirrors the host. It drives its own gamepad slot and may STOP,
## but INIT, START, OpMode selection and config writes belong to the host.
func _is_guest() -> bool:
	return DuoLink.is_guest()


## Only a host with a guest attached pays for the raw webcam bytes.
func _on_duo_guest_changed(present: bool) -> void:
	if _bridge != null:
		_bridge.set_jpeg_relay(present)


## Re-tries the RC while a busy Deck waits for a host, so it takes over as soon
## as the RC frees up.
func _on_duo_rc_retry() -> void:
	if _bridge != null and not _is_guest() and link != Link.CONNECTED:
		_bridge.connect_rc()


func _on_duo_search_timed_out() -> void:
	if _is_guest() or link == Link.CONNECTED:
		return
	_set_link(Link.DISCONNECTED)
	connection_notice.emit(NO_HOST_NOTICE)


func _enter_guest() -> void:
	if _bridge != null:
		_bridge.disconnect_rc()
	_busy_peer = ""
	_reselect_after_stop = ""
	_config_requesters.clear()
	connection_notice.emit("")


## Back to solo: the host's state no longer applies. `retry_rc_now` reconnects
## to the RC the departed host has just freed.
func _exit_guest(retry_rc_now: bool) -> void:
	_apply_phase(Phase.DISCONNECTED, "")
	connection_changed.emit(false)
	video_stream_ended.emit(WEBCAM)
	_apply_opmodes([])
	if retry_rc_now and _bridge != null:
		set_link_enabled(true)
	elif DuoLink.is_searching():
		_set_link(Link.CONNECTING)
	else:
		_set_link(Link.DISCONNECTED)


## One host event, replayed on the guest through the same paths the bridge
## feeds, so every page reacts exactly as it would to the RC itself.
func _on_duo_mirrored(kind: StringName, args: Array) -> void:
	match kind:
		DuoLink.EV_SNAPSHOT:
			_mirror_snapshot(args[0])
		DuoLink.EV_LINK:
			_mirror_link(args[0])
		DuoLink.EV_PHASE:
			_apply_phase(args[0], args[1])
		DuoLink.EV_OPMODES:
			_apply_opmodes(args[0])
		DuoLink.EV_SELECTED:
			_mirror_selected(args[0])
		DuoLink.EV_TELEMETRY:
			telemetry_received.emit(args[0])
		DuoLink.EV_ERROR:
			opmode_error = args[0]
			opmode_error_changed.emit(opmode_error)
		DuoLink.EV_ACTIVE_CONFIG:
			_apply_active_config(args[0])
		DuoLink.EV_CONFIGURATIONS:
			_apply_configurations(args[0])
		DuoLink.EV_CONFIGURATION:
			configuration_received.emit(args[0])
		DuoLink.EV_DEVICE_LIST:
			_apply_device_list(args[0])
		DuoLink.EV_BATTERY:
			_apply_battery(args[0])
		DuoLink.EV_WEBCAM_FRAME:
			video_frame.emit(WEBCAM, args[0])
		DuoLink.EV_WEBCAM_ENDED:
			video_stream_ended.emit(WEBCAM)


func _mirror_snapshot(s: Dictionary) -> void:
	_mirror_link(int(s.get("link", Link.DISCONNECTED)))
	_apply_opmodes(s.get("opmodes", []))
	_mirror_selected(str(s.get("selected", "")))
	_apply_phase(int(s.get("phase", Phase.DISCONNECTED)), str(s.get("opmode", "")))
	opmode_error = str(s.get("error", ""))
	opmode_error_changed.emit(opmode_error)
	_apply_configurations(s.get("configurations", []))
	_apply_active_config(s.get("active_config", {}))
	var devices := str(s.get("device_list", ""))
	if not devices.is_empty():
		_apply_device_list(devices)
	var volts := float(s.get("battery", 0.0))
	if volts > 0.0:
		_apply_battery(volts)


func _mirror_link(new_link: int) -> void:
	var was_connected := link == Link.CONNECTED
	_set_link(new_link)
	if (new_link == Link.CONNECTED) != was_connected:
		connection_changed.emit(new_link == Link.CONNECTED)


func _mirror_selected(opmode_name: String) -> void:
	selected_opmode = opmode_name
	selected_opmode_changed.emit(opmode_name)


## --- Bridge events ---


## A guest's own bridge is off the RC, so only its Limelight stream still
## counts; everything else comes from the host.
func _ignore_bridge() -> bool:
	return _is_guest()


func _on_bridge_connection_changed(connected: bool) -> void:
	if _ignore_bridge():
		return
	if connected:
		_busy_peer = ""
		connection_notice.emit("")
		_set_link(Link.CONNECTED)
	elif link == Link.CONNECTED:
		_set_link(Link.CONNECTING)
	connection_changed.emit(connected)


## With Two-Deck Play on, a busy RC most likely means the other Deck got there
## first, so this Deck waits for its beacon and joins as guest.
func _on_bridge_peer_busy(peer: String) -> void:
	if _ignore_bridge():
		return
	var first := _busy_peer.is_empty()
	_busy_peer = peer
	if DuoLink.begin_search(peer):
		if first:
			_set_link(Link.CONNECTING)
			connection_notice.emit(SEARCH_NOTICE % peer)
		return
	_set_link(Link.DISCONNECTED)
	connection_notice.emit(BUSY_NOTICE % peer)


func _on_bridge_opmode_list(list: Array) -> void:
	if not _ignore_bridge():
		_apply_opmodes(list)


func _apply_opmodes(list: Array) -> void:
	opmodes = list
	opmode_list_changed.emit(list)


func _on_bridge_phase_changed(new_phase: int, opmode_name: String) -> void:
	if not _ignore_bridge():
		_apply_phase(new_phase, opmode_name)


func _apply_phase(new_phase: int, opmode_name: String) -> void:
	phase = new_phase
	current_opmode = opmode_name
	if new_phase == Phase.DISCONNECTED:
		_reselect_after_stop = ""
	if new_phase == Phase.IDLE and not _reselect_after_stop.is_empty():
		var target := _reselect_after_stop
		_reselect_after_stop = ""
		phase_changed.emit(new_phase, opmode_name)
		select_opmode(target)
		return
	phase_changed.emit(new_phase, opmode_name)


func _on_bridge_telemetry(entries: Array) -> void:
	if not _ignore_bridge():
		telemetry_received.emit(entries)


func _on_bridge_stacktrace(text: String) -> void:
	if _ignore_bridge():
		return
	opmode_error = text.strip_edges()
	opmode_error_changed.emit(opmode_error)


func _on_bridge_active_config(config: Dictionary) -> void:
	if not _ignore_bridge():
		_apply_active_config(config)


func _apply_active_config(config: Dictionary) -> void:
	active_configuration = config
	active_config_changed.emit(config)


func _on_bridge_configurations(configs: Array) -> void:
	if not _ignore_bridge():
		_apply_configurations(configs)


func _apply_configurations(configs: Array) -> void:
	configurations = configs
	configurations_changed.emit(configs)


func _on_bridge_configuration(xml: String) -> void:
	if _ignore_bridge():
		return
	var for_guest := false
	if not _config_requesters.is_empty():
		for_guest = _config_requesters.pop_front()
	if for_guest:
		DuoLink.send_config_xml(xml)
	else:
		configuration_received.emit(xml)


func _on_bridge_device_list(json: String) -> void:
	if not _ignore_bridge():
		_apply_device_list(json)


func _apply_device_list(json: String) -> void:
	user_device_list = json
	user_device_list_received.emit(json)


func _on_bridge_battery(volts: float) -> void:
	if not _ignore_bridge():
		_apply_battery(volts)


func _apply_battery(volts: float) -> void:
	battery_volts = volts
	battery_voltage_changed.emit(volts)


func _on_bridge_video_frame(source: String, texture: Texture2D) -> void:
	if source == WEBCAM and _ignore_bridge():
		return
	video_frame.emit(source, texture)


func _on_bridge_video_jpeg(source: String, jpeg: PackedByteArray) -> void:
	if not _ignore_bridge():
		video_jpeg.emit(source, jpeg)


func _on_bridge_video_ended(source: String) -> void:
	if source == WEBCAM and _ignore_bridge():
		return
	video_stream_ended.emit(source)
