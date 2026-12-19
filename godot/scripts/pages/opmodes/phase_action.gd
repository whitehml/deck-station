class_name PhaseAction

## The one description of the phase-advance button, shared by the shell's STOP
## button and the OpModes page's action button.

const LABELS := {
	RobotClient.Phase.IDLE: "INIT",
	RobotClient.Phase.INIT: "START",
	RobotClient.Phase.RUNNING: "STOP",
}
const DEFAULT_LABEL := "STOP"

const STATUS_NAMES := {
	RobotClient.Phase.IDLE: &"idle",
	RobotClient.Phase.INIT: &"init",
	RobotClient.Phase.RUNNING: &"running",
}
const DEFAULT_STATUS := &"neutral"

const STOPPABLE := [RobotClient.Phase.INIT, RobotClient.Phase.RUNNING]


static func apply(button: Button, phase: int) -> void:
	button.text = label(phase)
	button.add_theme_color_override(
		&"font_color",
		button.get_theme_color(STATUS_NAMES.get(phase, DEFAULT_STATUS), ThemeTokens.STATUS_TYPE)
	)
	if DuoLink.is_guest():
		button.disabled = phase not in STOPPABLE
		return
	button.disabled = (
		phase == RobotClient.Phase.DISCONNECTED
		or (phase == RobotClient.Phase.IDLE and RobotClient.selected_opmode.is_empty())
	)


## A guest Deck can only STOP, so its button reads STOP through INIT too.
static func label(phase: int) -> String:
	if DuoLink.is_guest() and phase in STOPPABLE:
		return DEFAULT_LABEL
	return LABELS.get(phase, DEFAULT_LABEL)


static func advance() -> void:
	if DuoLink.is_guest():
		if RobotClient.phase in STOPPABLE:
			RobotClient.stop_opmode()
		return
	match RobotClient.phase:
		RobotClient.Phase.IDLE:
			RobotClient.init_opmode()
		RobotClient.Phase.INIT:
			RobotClient.start_opmode()
		RobotClient.Phase.RUNNING:
			RobotClient.stop_opmode()
