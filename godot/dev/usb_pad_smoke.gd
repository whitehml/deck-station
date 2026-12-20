extends Node

## macOS XInput pad smoke test, runnable on any OS: plays the reports the
## bridge's UsbPads node would emit for a Logitech F310 on X (no hardware needed)
## and checks the pad lists, claims GP1 with Start+A, drives the UI, reaches
## fake_rc as gamepad1, and releases cleanly on unplug. Prints `USBPAD OK`.
## See dev/README.md.

const OPMODE := "Duo (TeleOp)"
const PAD := 0
const DEVICE := UsbGamepads.FIRST_DEVICE_ID + PAD
const STEP_TIMEOUT := 20.0
const BIT_A := 1 << JOY_BUTTON_A
const BIT_START := 1 << JOY_BUTTON_START


func _ready() -> void:
	get_tree().create_timer(60.0).timeout.connect(_fail.bind("watchdog expired"))
	await _until(func() -> bool: return RobotClient.link == RobotClient.Link.CONNECTED, "RC link")

	UsbGamepads._on_pad_connected(PAD, "Logitech Gamepad F310")
	_check(DEVICE in GamepadBridge._joypads(), "USB pad listed with Godot's joypads")
	_check(GamepadBridge._joy_name(DEVICE) == "Logitech Gamepad F310", "USB pad name")

	await _report(BIT_START)
	await _report(BIT_START | BIT_A)
	_check(Input.is_action_pressed(&"ui_accept"), "A drives ui_accept")
	await _report(0)
	await _until(func() -> bool: return GamepadBridge.device_for_slot(1) == DEVICE, "claim GP1")
	_check(GamepadBridge.claim_name(1) == "Logitech Gamepad F310", "claim remembered by name")
	print("USBPAD claimed GP1 with Start+A")

	RobotClient.select_opmode(OPMODE)
	RobotClient.init_opmode()
	await _until(func() -> bool: return RobotClient.phase == RobotClient.Phase.INIT, "INIT")
	await _report(0, [0.0, -0.5, 0.0, 0.0, 0.0, 1.0])
	var state := GamepadBridge.full_state(DEVICE)
	_check(is_equal_approx(state.left_stick_y, -0.5), "left stick reaches full_state")
	_check(is_equal_approx(state.right_trigger, 1.0), "right trigger reaches full_state")
	await get_tree().create_timer(0.5).timeout
	print("USBPAD stick sent to the robot")

	UsbGamepads._on_pad_disconnected(PAD)
	await get_tree().process_frame
	_check(DEVICE not in GamepadBridge._joypads(), "unplugged pad leaves the list")
	_check(is_zero_approx(Input.get_joy_axis(DEVICE, JOY_AXIS_LEFT_Y)), "unplug centers stick")
	_check(not Input.is_joy_button_pressed(DEVICE, JOY_BUTTON_A), "unplug releases buttons")
	RobotClient.stop_opmode()
	await get_tree().create_timer(0.5).timeout
	print("USBPAD OK")
	get_tree().quit(0)


func _report(buttons: int, axes := [0.0, 0.0, 0.0, 0.0, 0.0, 0.0]) -> void:
	UsbGamepads._on_pad_report(PAD, buttons, PackedFloat32Array(axes))
	await get_tree().process_frame
	await get_tree().process_frame


func _until(cond: Callable, what: String) -> void:
	var deadline := Time.get_ticks_msec() + int(STEP_TIMEOUT * 1000.0)
	while not cond.call():
		if Time.get_ticks_msec() > deadline:
			_fail("timed out waiting for " + what)
			return
		await get_tree().process_frame


func _check(cond: bool, what: String) -> void:
	if not cond:
		_fail(what)


func _fail(why: String) -> void:
	print("USBPAD FAIL: " + why)
	get_tree().quit(1)
