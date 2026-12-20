extends PanelContainer

const PHASE_NAMES := {
	RobotClient.Phase.DISCONNECTED: "—",
	RobotClient.Phase.IDLE: "IDLE",
	RobotClient.Phase.INIT: "INIT",
	RobotClient.Phase.RUNNING: "RUNNING",
}

const MATCH_SECONDS := 120.0
const ENDGAME_SECONDS := 30.0
const SLOT_STATUS := {1: &"slot1", 2: &"slot2"}
const LINK_LABELS := {
	RobotClient.Link.DISCONNECTED: ["DISCONNECTED", &"disconnected"],
	RobotClient.Link.CONNECTING: ["CONNECTING", &"warn"],
	RobotClient.Link.CONNECTED: ["CONNECTED", &"connected"],
}
const DISCONNECT_TEXT := "Disconnect from the Robot Controller?"
const LINK_FONT_COLORS := [
	&"font_color",
	&"font_hover_color",
	&"font_focus_color",
	&"font_pressed_color",
	&"font_hover_pressed_color",
]

var _clock_idle := false
var _disconnect_dialog: ConfirmationDialog


func _ready() -> void:
	%StopButton.pressed.connect(PhaseAction.advance)
	_size_action_button()
	_build_disconnect_dialog()
	%ConnectionButton.pressed.connect(_on_connection_pressed)
	RobotClient.link_changed.connect(_on_link_changed)
	RobotClient.connection_notice.connect(_on_connection_notice)
	%ConnectionDismiss.pressed.connect(_on_connection_notice.bind(""))
	_on_link_changed(RobotClient.link)
	DuoLink.role_changed.connect(_on_duo_changed)
	DuoLink.guest_changed.connect(_on_duo_changed)
	DuoLink.guest_slot_changed.connect(_on_duo_changed)
	RobotClient.phase_changed.connect(_on_phase_changed)
	RobotClient.selected_opmode_changed.connect(_on_selected_opmode_changed)
	RobotClient.battery_voltage_changed.connect(_on_battery_voltage)
	RobotClient.opmode_error_changed.connect(_on_opmode_error_changed)
	%ErrorDismiss.pressed.connect(RobotClient.clear_opmode_error)
	_on_opmode_error_changed(RobotClient.opmode_error)
	GamepadBridge.slot_changed.connect(_on_slot_changed)
	GamepadBridge.claims_changed.connect(_update_slot_badge)
	Input.joy_connection_changed.connect(_on_joy_connection_changed)
	UsbGamepads.devices_changed.connect(_update_slot_badge)
	_update_slot_badge()
	_update_action()


func _process(_delta: float) -> void:
	_update_clock()


func _tint(label: Label, status: StringName) -> void:
	label.add_theme_color_override("font_color", get_theme_color(status, ThemeTokens.STATUS_TYPE))


func _untint(label: Label) -> void:
	label.remove_theme_color_override("font_color")


func refresh_tints() -> void:
	_on_link_changed(RobotClient.link)
	_update_slot_badge()
	_clock_idle = false


func _build_disconnect_dialog() -> void:
	_disconnect_dialog = ConfirmationDialog.new()
	_disconnect_dialog.title = "Disconnect"
	_disconnect_dialog.dialog_text = DISCONNECT_TEXT
	_disconnect_dialog.ok_button_text = "Disconnect"
	_disconnect_dialog.confirmed.connect(RobotClient.set_link_enabled.bind(false))
	add_child(_disconnect_dialog)
	DialogCancel.install(_disconnect_dialog)


func _on_connection_pressed() -> void:
	if DuoLink.is_guest():
		_disconnect_dialog.dialog_text = "Leave the host Deck? This Deck stops driving."
		_disconnect_dialog.ok_button_text = "Leave"
		_disconnect_dialog.popup_centered()
	elif RobotClient.link == RobotClient.Link.CONNECTED:
		_disconnect_dialog.dialog_text = DISCONNECT_TEXT
		if DuoLink.has_guest():
			_disconnect_dialog.dialog_text += "\nThe guest Deck loses the robot too."
		_disconnect_dialog.ok_button_text = "Disconnect"
		_disconnect_dialog.popup_centered()
	else:
		RobotClient.set_link_enabled(true)


func _on_duo_changed(_value) -> void:
	_on_link_changed(RobotClient.link)
	_update_slot_badge()
	_update_action()


## Two-Deck play tags the link: GUEST on the guest's Deck, HOST once a guest
## has joined this one.
func _on_link_changed(link: int) -> void:
	var button: Button = %ConnectionButton
	button.text = LINK_LABELS[link][0]
	if DuoLink.is_guest():
		button.text += " · GUEST"
	elif DuoLink.has_guest():
		button.text += " · HOST"

	var color := get_theme_color(LINK_LABELS[link][1], ThemeTokens.STATUS_TYPE)
	for font_color: StringName in LINK_FONT_COLORS:
		button.add_theme_color_override(font_color, color)
	if link != RobotClient.Link.CONNECTED:
		_disconnect_dialog.hide()


func _on_connection_notice(text: String) -> void:
	%ConnectionText.text = text
	%ConnectionBanner.visible = not text.is_empty()


func _on_phase_changed(phase: int, opmode_name: String) -> void:
	_refresh_phase_label(phase, opmode_name)
	_update_action()


func _refresh_phase_label(phase: int, opmode_name: String) -> void:
	var label: String = PHASE_NAMES.get(phase, "?")
	var name := opmode_name if not opmode_name.is_empty() else RobotClient.selected_opmode
	if not name.is_empty():
		label += "  ·  " + name
	%PhaseLabel.text = label


func _on_selected_opmode_changed(_opmode_name: String) -> void:
	_refresh_phase_label(RobotClient.phase, "")
	_update_action()


func _update_action() -> void:
	PhaseAction.apply(%StopButton, RobotClient.phase)


func _size_action_button() -> void:
	var btn: Button = %StopButton
	var font := btn.get_theme_font(&"font")
	var font_size := btn.get_theme_font_size(&"font_size")
	var widest := 0.0
	for label: String in PhaseAction.LABELS.values():
		widest = maxf(
			widest, font.get_string_size(label, HORIZONTAL_ALIGNMENT_CENTER, -1, font_size).x
		)
	var style := btn.get_theme_stylebox(&"normal")
	btn.custom_minimum_size.x = ceilf(
		widest + style.get_margin(SIDE_LEFT) + style.get_margin(SIDE_RIGHT)
	)


func _on_slot_changed(_slot: int) -> void:
	_update_slot_badge()


func _on_joy_connection_changed(_device: int, _connected: bool) -> void:
	_update_slot_badge()


func _update_slot_badge() -> void:
	%GP1Badge.text = "1:" + _slot_letter(1)
	_tint(%GP1Badge, SLOT_STATUS[1])
	%GP2Badge.text = "2:" + _slot_letter(2)
	_tint(%GP2Badge, SLOT_STATUS[2])


## D = this Deck, C = an extra controller, K = keyboard, G = the guest Deck
## (seen from the host), H = the host Deck (seen from the guest).
func _slot_letter(slot_n: int) -> String:
	if slot_n == DuoLink.guest_slot():
		return "G"
	if slot_n == DuoLink.host_slot():
		return "H"
	var device = GamepadBridge.device_for_slot(slot_n)
	if GamepadBridge.is_unclaimed(device):
		return "—"
	if device == GamepadBridge.KEYBOARD_DEVICE_ID:
		return "K"
	if GamepadBridge.is_steam_deck() and device == GamepadBridge.deck_device():
		return "D"
	return "C"


func _on_battery_voltage(volts: float) -> void:
	%BatteryLabel.text = "%0.2f V" % volts


func _on_opmode_error_changed(text: String) -> void:
	%ErrorText.text = text
	%ErrorBanner.visible = not text.is_empty()


func _update_clock() -> void:
	if RobotClient.phase != RobotClient.Phase.RUNNING:
		if not _clock_idle:
			%MatchClockLabel.text = "-:--"
			_untint(%MatchClockLabel)
			_clock_idle = true
		return
	_clock_idle = false
	var remaining := maxf(0.0, MATCH_SECONDS - RobotClient.run_elapsed())
	%MatchClockLabel.text = "%d:%04.1f" % [int(remaining) / 60, fmod(remaining, 60.0)]
	if remaining <= ENDGAME_SECONDS:
		_tint(%MatchClockLabel, &"endgame")
	else:
		_untint(%MatchClockLabel)
