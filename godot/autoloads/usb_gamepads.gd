extends Node

## Wired XInput gamepads on macOS: the Logitech F310/F510/F710 with the switch on
## X (the FTC setting) and wired Xbox 360 pads. macOS has no driver for them and
## Godot's macOS joypad stack can't see them, so the bridge's `UsbPads` node
## reads them straight off USB and this replays each report into Godot's
## `Input` as ordinary joypad events. Actions, UI navigation, Start+A claiming
## and `Input.get_joy_axis` then work as for any other pad. Elsewhere the OS
## already drives these pads and this stays idle. DECK_DS_USB_PADS=0 turns it
## off.

signal devices_changed

## Godot numbers real joypads 0..15 (Input.JOYPADS_MAX), so ids from here up
## can never collide with one.
const FIRST_DEVICE_ID := 64
const BUTTON_COUNT := 15
const AXIS_COUNT := 6

var _pads := {}  # device id -> {"name": String, "buttons": int, "axes": PackedFloat32Array}
var _reader: Node = null


func _ready() -> void:
	if OS.get_environment("DECK_DS_USB_PADS") == "0":
		return
	if not ClassDB.class_exists("UsbPads"):
		return
	_reader = ClassDB.instantiate("UsbPads")
	if not _reader.is_supported():
		_reader.free()
		_reader = null
		return
	add_child(_reader)
	_reader.pad_connected.connect(_on_pad_connected)
	_reader.pad_report.connect(_on_pad_report)
	_reader.pad_disconnected.connect(_on_pad_disconnected)
	_reader.start()


func device_ids() -> Array[int]:
	var ids: Array[int] = []
	ids.assign(_pads.keys())
	ids.sort()
	return ids


func has_device(device_id: int) -> bool:
	return _pads.has(device_id)


func device_name(device_id: int) -> String:
	return _pads[device_id].name if _pads.has(device_id) else ""


func _on_pad_connected(pad_id: int, pad_name: String) -> void:
	_pads[FIRST_DEVICE_ID + pad_id] = {
		"name": pad_name,
		"buttons": 0,
		"axes": _neutral_axes(),
	}
	devices_changed.emit()


## Only what changed is replayed, so a held button stays one press.
func _on_pad_report(pad_id: int, buttons: int, axes: PackedFloat32Array) -> void:
	var device := FIRST_DEVICE_ID + pad_id
	if not _pads.has(device):
		return
	var pad: Dictionary = _pads[device]
	var changed: int = buttons ^ int(pad.buttons)
	for i in BUTTON_COUNT:
		if changed & (1 << i):
			var press := InputEventJoypadButton.new()
			press.device = device
			press.button_index = i as JoyButton
			press.pressed = buttons & (1 << i) != 0
			press.pressure = 1.0 if press.pressed else 0.0
			Input.parse_input_event(press)
	var old: PackedFloat32Array = pad.axes
	for a in mini(axes.size(), AXIS_COUNT):
		if axes[a] != old[a]:
			var motion := InputEventJoypadMotion.new()
			motion.device = device
			motion.axis = a as JoyAxis
			motion.axis_value = axes[a]
			Input.parse_input_event(motion)
	pad.buttons = buttons
	pad.axes = axes


## Releases everything first, so an unplugged pad never leaves a button held or
## a stick deflected.
func _on_pad_disconnected(pad_id: int) -> void:
	var device := FIRST_DEVICE_ID + pad_id
	if not _pads.has(device):
		return
	_on_pad_report(pad_id, 0, _neutral_axes())
	_pads.erase(device)
	devices_changed.emit()


func _neutral_axes() -> PackedFloat32Array:
	var axes := PackedFloat32Array()
	axes.resize(AXIS_COUNT)
	axes.fill(0.0)
	return axes
