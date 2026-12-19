extends Node

## Two-Deck smoke test: one fake_rc, two headless instances. DUO_SMOKE=host
## plays the Deck that reaches the RC first; DUO_SMOKE=guest starts second,
## is refused as busy, joins the host, drives its slot, STOPs, gets bumped off
## the host's slot, then takes over as host once the host quits. Each prints
## `DUO <role> OK` and exits 0, or `DUO FAIL` and exits 1. See dev/README.md.

const OPMODE := "Duo (TeleOp)"
const STEP_TIMEOUT := 20.0
const WATCHDOG := 90.0


func _ready() -> void:
	get_tree().create_timer(WATCHDOG).timeout.connect(_fail.bind("watchdog expired"))
	match OS.get_environment("DUO_SMOKE"):
		"host":
			await _host()
		"guest":
			await _guest()
		_:
			_fail("set DUO_SMOKE=host or DUO_SMOKE=guest")


func _host() -> void:
	# Leave slot 1 free so the guest gets the one it asks for.
	GamepadBridge.set_slot(2)
	await _until(func() -> bool: return RobotClient.link == RobotClient.Link.CONNECTED, "RC link")
	await _until(func() -> bool: return DuoLink.role == DuoLink.Role.HOST, "host role")
	await _until(DuoLink.has_guest, "guest joined")
	await _until(func() -> bool: return DuoLink.guest_slot() == 1, "guest on GP1")
	print("DUO host: guest joined on GP%d" % DuoLink.guest_slot())

	RobotClient.select_opmode(OPMODE)
	RobotClient.init_opmode()
	await _until(_phase_is.bind(RobotClient.Phase.INIT), "INIT")
	await _until(func() -> bool: return DuoLink.guest_pad_state().get("x", false), "guest X")
	print("DUO host: guest pressed X on GP1")

	RobotClient.start_opmode()
	await _until(_phase_is.bind(RobotClient.Phase.RUNNING), "RUNNING")
	await _until(_phase_is.bind(RobotClient.Phase.IDLE), "guest STOP")
	print("DUO host: guest stopped the OpMode")

	GamepadBridge.set_slot(1)
	_check(DuoLink.guest_slot() == 2, "host taking GP1 bumps the guest to GP2")
	await get_tree().create_timer(1.0).timeout
	print("DUO host OK")
	get_tree().quit(0)


func _guest() -> void:
	GamepadBridge.claim(1, GamepadBridge.KEYBOARD_DEVICE_ID)
	GamepadBridge.set_slot(1)
	await _until(DuoLink.is_guest, "guest role")
	await _until(func() -> bool: return RobotClient.link == RobotClient.Link.CONNECTED, "link")
	await _until(func() -> bool: return not RobotClient.opmodes.is_empty(), "opmode list")
	print("DUO guest: mirrored %d opmodes" % RobotClient.opmodes.size())

	await _until(_phase_is.bind(RobotClient.Phase.INIT), "host INIT")
	_check(RobotClient.selected_opmode == OPMODE, "selection mirrored")
	_check(RobotClient.current_opmode == OPMODE, "INIT opmode mirrored")
	var configs := RobotClient.configurations
	_check(not configs.is_empty(), "config list mirrored")

	RobotClient.init_opmode()
	RobotClient.select_opmode("Crash Test")
	_check(RobotClient.selected_opmode == OPMODE, "guest cannot change the selection")

	var webcam := await _capture(RobotClient.video_frame, Callable())
	_check(webcam[0] == "webcam" and webcam[1] is Texture2D, "webcam frame relayed")
	print("DUO guest: webcam frame %s" % [webcam[1].get_size()])

	await _press(KEY_F)
	await _until(_phase_is.bind(RobotClient.Phase.RUNNING), "host START")
	var entries: Array = (await _capture(RobotClient.telemetry_received, Callable()))[0]
	_check(not entries.is_empty(), "telemetry mirrored")
	print("DUO guest: %d telemetry entries" % entries.size())
	await get_tree().create_timer(1.0).timeout
	_check(RobotClient.run_elapsed() > 0.5, "match clock runs on the guest")

	var xml: String = (await _capture(
		RobotClient.configuration_received,
		RobotClient.request_particular_configuration.bind(configs[0])
	))[0]
	_check(xml.contains("<Robot"), "config XML routed back to the guest")
	print("DUO guest: config read %d bytes" % xml.length())

	RobotClient.stop_opmode()
	await _until(_phase_is.bind(RobotClient.Phase.IDLE), "STOP reaches the RC")
	await _until(func() -> bool: return GamepadBridge.slot == 2, "bumped to GP2")
	print("DUO guest: bumped to GP2")

	await _until(func() -> bool: return DuoLink.role == DuoLink.Role.SOLO, "host left")
	await _until(func() -> bool: return DuoLink.role == DuoLink.Role.HOST, "take over as host")
	await _until(func() -> bool: return RobotClient.link == RobotClient.Link.CONNECTED, "relink")
	print("DUO guest OK (took over as host)")
	get_tree().quit(0)


func _phase_is(phase: int) -> bool:
	return RobotClient.phase == phase


func _press(key: Key) -> void:
	var down := InputEventKey.new()
	down.keycode = key
	down.pressed = true
	Input.parse_input_event(down)
	await get_tree().create_timer(0.4).timeout
	var up := down.duplicate() as InputEventKey
	up.pressed = false
	Input.parse_input_event(up)


func _until(cond: Callable, what: String) -> void:
	var deadline := Time.get_ticks_msec() + int(STEP_TIMEOUT * 1000.0)
	while not cond.call():
		if Time.get_ticks_msec() > deadline:
			_fail("timed out waiting for " + what)
			return
		await get_tree().process_frame


## Listens before acting, so a signal fired by `action` itself is not missed.
func _capture(sig: Signal, action: Callable) -> Array:
	var state := {"args": null}
	var cb := func(a = null, b = null) -> void: state.args = [a, b]
	sig.connect(cb, CONNECT_ONE_SHOT)
	if action.is_valid():
		action.call()
	await _until(func() -> bool: return state.args != null, sig.get_name())
	return state.args


func _check(cond: bool, what: String) -> void:
	if not cond:
		_fail(what)


func _fail(why: String) -> void:
	print("DUO FAIL (%s): %s" % [OS.get_environment("DUO_SMOKE"), why])
	get_tree().quit(1)
