class_name GalaxyPanel
extends MarginContainer
## The Galaxy tab: connects to any LibreTroopers war server, signs in with
## this computer's key or through the browser, registers, and shows the
## galaxy, the player's account and the war.

signal status_changed(text: String)
signal busy_changed(busy: bool)
## Emitted when the player connects, signs in, or disconnects.
signal galaxy_changed

const CONFIG_PATH = "user://launcher.cfg"
const MAX_RECENT_GALAXIES = 8
const NAME_MIN_LENGTH = 2
const NAME_MAX_LENGTH = 32
## The war is read again at least this often, and just after each turn.
const WAR_POLL_SEC = 300.0
## How many of the war's latest events the War tab lists.
const LATEST_EVENTS = 6

## Where the recent galaxies are saved. Tests point it elsewhere.
var config_path: String = CONFIG_PATH

@onready var client: GalaxyClient = %GalaxyClient
@onready var url_edit: LineEdit = %GalaxyUrlEdit
@onready var recent_button: OptionButton = %RecentGalaxiesButton
@onready var connect_button: Button = %ConnectButton
@onready var browser_sign_in_button: Button = %BrowserSignInButton
@onready var cancel_browser_button: Button = %CancelBrowserButton
@onready var disconnect_button: Button = %DisconnectButton
@onready var auto_connect_check: CheckBox = %AutoConnectCheck
@onready var galaxy_info: RichTextLabel = %GalaxyInfo
@onready var manage_account_button: Button = %ManageAccountButton
@onready var register_panel: Control = %RegisterPanel
@onready var register_note: Label = %RegisterNote
@onready var player_name_edit: LineEdit = %PlayerNameEdit
@onready var invite_label: Label = %InviteCodeLabel
@onready var invite_edit: LineEdit = %InviteCodeEdit
@onready var register_button: Button = %RegisterButton
@onready var browser_sign_up_button: Button = %BrowserSignUpButton
@onready var war_tabs: TabContainer = %WarTabs
@onready var galaxy_map: GalaxyMap = %GalaxyMap
@onready var war_info: RichTextLabel = %WarInfo
@onready var refresh_war_button: Button = %RefreshWarButton
@onready var fingerprint_label: Label = %FingerprintLabel
@onready var copy_fingerprint_button: Button = %CopyFingerprintButton
@onready var show_key_file_button: Button = %ShowKeyFileButton
@onready var server_key_dialog: ConfirmationDialog = %ServerKeyDialog
@onready var identity_dialog: ConfirmationDialog = %IdentityDialog
@onready var add_key_dialog: ConfirmationDialog = %AddKeyDialog
@onready var war_refresh_timer: Timer = %WarRefreshTimer

var _recent_galaxies: PackedStringArray = []
var _busy: bool = false
var _browser_waiting: bool = false
var _identity_browser_button: Button
var _notice_dialog: AcceptDialog
## The galaxy's map layout, fetched again when its ruleset changes.
var _map_layout: Dictionary = {}
var _map_background_url: String = ""
var _site_loaded: bool = false


func _ready() -> void:
	connect_button.pressed.connect(_connect_to_galaxy)
	url_edit.text_submitted.connect(func(_submitted: String) -> void: _connect_to_galaxy())
	browser_sign_in_button.pressed.connect(_sign_in_with_browser)
	browser_sign_up_button.pressed.connect(_sign_in_with_browser)
	cancel_browser_button.pressed.connect(client.cancel_browser_sign_in)
	disconnect_button.pressed.connect(_disconnect)
	manage_account_button.pressed.connect(_open_account_page)
	recent_button.item_selected.connect(_on_recent_selected)
	auto_connect_check.toggled.connect(func(_on: bool) -> void: _save_config())
	register_button.pressed.connect(_register)
	player_name_edit.text_submitted.connect(func(_submitted: String) -> void: _register())
	refresh_war_button.pressed.connect(_refresh_war)
	copy_fingerprint_button.pressed.connect(_copy_fingerprint)
	show_key_file_button.pressed.connect(_show_key_file)
	server_key_dialog.confirmed.connect(_on_server_key_accepted)
	identity_dialog.add_button("Open Key Folder", false, "open_folder")
	_identity_browser_button = identity_dialog.add_button("Sign in with Browser", false, "browser")
	identity_dialog.custom_action.connect(_on_identity_dialog_action)
	identity_dialog.confirmed.connect(_on_create_new_identity)
	add_key_dialog.add_button("My Old Key Was Lost or Stolen", false, "replace")
	add_key_dialog.custom_action.connect(_on_add_key_dialog_action)
	add_key_dialog.confirmed.connect(_add_key_to_account.bind(false))
	_notice_dialog = AcceptDialog.new()
	_notice_dialog.dialog_autowrap = true
	_notice_dialog.size = Vector2i(560, 260)
	add_child(_notice_dialog)
	war_refresh_timer.timeout.connect(_refresh_war)
	war_tabs.set_tab_title(0, "Map")
	war_tabs.set_tab_title(1, "War")
	_load_config()
	_update_fingerprint()
	_show_galaxy_info()
	_refresh_controls()
	if auto_connect_check.button_pressed and not url_edit.text.is_empty():
		_connect_to_galaxy.call_deferred()


## Arguments that hand the session to the game. Signs in again with this
## computer's key if the session ended. Empty when not signed in.
func get_launch_args() -> PackedStringArray:
	if not client.is_logged_in():
		return PackedStringArray()
	var me: Dictionary = await client.get_me()
	if not me.ok and me.error == "unauthorized":
		# Sessions can also end early, when the player replaces their keys
		# or deletes their account elsewhere.
		var relogin: Dictionary = await client.login()
		if not relogin.ok:
			_show_galaxy_info()
			_refresh_controls()
			_set_status("Your session ended. Sign in again before playing: %s" % _describe_error(relogin))
			return PackedStringArray()
	return PackedStringArray(["--galaxy", client.base_url, "--token", client.token])


# --- Connecting -------------------------------------------------------------

func _connect_to_galaxy() -> void:
	if _busy or _browser_waiting:
		return
	var url: String = _normalize_url(url_edit.text)
	if url.is_empty():
		_set_status("Enter a galaxy URL first.")
		return
	url_edit.text = url
	# End any previous session and clear its information before connecting,
	# so a failed connection never leaves the old galaxy on screen.
	client.logout()
	_clear_galaxy_display()
	_set_busy(true)
	if not client.has_identity() and client.recorded_fingerprint().is_empty():
		_set_status("Creating this computer's sign-in key (first run only)...")
		# Let the status message draw before the slow key generation.
		await get_tree().process_frame
		await get_tree().process_frame
	_set_status("Connecting to %s..." % url)
	var result: Dictionary = await client.join(url)
	_set_busy(false)
	_update_fingerprint()
	if not client.manifest.is_empty():
		_remember_galaxy(url)
	_handle_login_result(result)


func _handle_login_result(result: Dictionary) -> void:
	_show_galaxy_info()
	_refresh_controls()
	if not client.manifest.is_empty():
		_refresh_war()
	if result.ok:
		register_panel.hide()
		_set_status("Signed in to %s as %s." % [_manifest_text("name"), _text(client.player, "name")])
		return
	var details: Dictionary = _details(result)
	match result.error:
		"not_registered":
			var mode: String = _text(details, "registration")
			_show_register_panel(mode if not mode.is_empty() else _manifest_text("registration"), details)
		"provider_required":
			_show_register_panel("oidc", {})
		"server_key_changed":
			server_key_dialog.dialog_text = (
				"The server key of %s has changed since you last joined.\n\n"
				+ "Either the galaxy's GM replaced the key, or someone is impersonating "
				+ "the galaxy. Only continue if you trust this change."
			) % client.base_url
			server_key_dialog.popup_centered()
		"identity_missing", "identity_unreadable":
			_show_identity_dialog(result)
	_set_status(_describe_error(result))


func _on_server_key_accepted() -> void:
	client.accept_new_server_key()
	_connect_to_galaxy()


func _disconnect() -> void:
	# Also cancels a browser sign-in that is waiting.
	client.logout()
	_clear_galaxy_display()
	player_name_edit.clear()
	invite_edit.clear()
	_set_status("Disconnected.")


## Removes everything shown about the current galaxy: its details, the
## player's account, the war and the registration form.
func _clear_galaxy_display() -> void:
	war_refresh_timer.stop()
	server_key_dialog.hide()
	identity_dialog.hide()
	add_key_dialog.hide()
	register_panel.hide()
	refresh_war_button.disabled = true
	war_info.clear()
	war_info.add_text("The galaxy's war appears here once you connect.")
	_map_layout = {}
	_map_background_url = ""
	_site_loaded = false
	galaxy_map.clear_map("The galaxy's map appears here once you connect.")
	_show_galaxy_info()
	_refresh_controls()


func _normalize_url(raw: String) -> String:
	var url: String = raw.strip_edges().trim_suffix("/")
	if not url.is_empty() and not url.contains("://"):
		# Local test servers (make all && serve) speak plain HTTP.
		var is_local: bool = url.begins_with("localhost") or url.begins_with("127.")
		url = ("http://" if is_local else "https://") + url
	return url


# --- Browser sign-in ------------------------------------------------------------

func _sign_in_with_browser() -> void:
	if _busy or _browser_waiting or client.manifest.is_empty():
		return
	_browser_waiting = true
	identity_dialog.hide()
	_refresh_controls()
	_set_status("Finish signing in to %s in your browser, or press Cancel." % _manifest_text("name"))
	var result: Dictionary = await client.sign_in_with_browser()
	_browser_waiting = false
	_refresh_controls()
	if result.ok:
		_handle_login_result(result)
		_offer_to_add_key()
		return
	match result.error:
		"cancelled":
			# A disconnect cancels too, and has already said so.
			if not client.manifest.is_empty():
				_set_status("Browser sign-in cancelled.")
		"browser_failed":
			DisplayServer.clipboard_set(_text(_details(result), "url"))
			_set_status("Couldn't open your browser. The sign-in link is on the clipboard: paste it into a browser.")
		_:
			_set_status(_describe_error(result))


## After a browser sign-in, offers to let this computer's key sign in to
## the account from now on. Skipped when this key already does.
func _offer_to_add_key() -> void:
	if not client.is_logged_in():
		return
	var key_ready: bool = client.has_identity() and client.prepare_identity().ok
	if key_ready and client.account_record().get("key", "") == client.fingerprint():
		return
	var text: String = (
		"You're signed in as %s. Add this computer's key to your account, and the launcher "
		+ "signs in without the browser next time."
	) % _text(client.player, "name")
	if not key_ready:
		text += "\n\nThis computer has no usable sign-in key, so the launcher will make a new one."
	text += (
		"\n\nIf your old key was lost or stolen, choose \"My Old Key Was Lost or Stolen\" instead: "
		+ "your account's other keys are removed and its other sessions end."
	)
	add_key_dialog.dialog_text = text
	add_key_dialog.popup_centered()


func _on_add_key_dialog_action(action: StringName) -> void:
	if action == &"replace":
		add_key_dialog.hide()
		_add_key_to_account(true)


func _add_key_to_account(replace: bool) -> void:
	if _busy or not client.is_logged_in():
		return
	var identity: Dictionary = client.prepare_identity()
	if not identity.ok and identity.error in ["identity_missing", "identity_unreadable"]:
		# The player chose to add this computer: make it a key. The old
		# file, if unreadable, is kept aside.
		identity = client.create_new_identity()
	_update_fingerprint()
	if not identity.ok:
		_set_status(_describe_error(identity))
		return
	_set_busy(true)
	_set_status("Adding this computer's key to your account...")
	var result: Dictionary = await client.add_key_to_account(replace)
	_set_busy(false)
	if result.ok:
		var done: String = "This computer now signs in to %s without the browser." % _manifest_text("name")
		if replace:
			done += " Your account's other keys were removed and its other sessions ended."
		_set_status(done)
		return
	if result.error == "key_in_use":
		_show_notice("This key belongs to another account", (
			"This computer's key already belongs to a different account on %s, and a key can "
			+ "only belong to one account.\n\nTo use this computer for the account you just signed "
			+ "in to, remove the key from the other account on the galaxy's account page "
			+ "(Manage Account), or keep signing in with the browser."
		) % _manifest_text("name"))
		_set_status("This computer's key belongs to another account on this galaxy.")
		return
	_set_status(_describe_error(result))


func _open_account_page() -> void:
	var url: String = client.account_page_url()
	if url.is_empty():
		return
	client.browser_opener.call(url)
	_set_status("Opened your account page. The website signs in separately from the launcher.")


# --- Registration -----------------------------------------------------------

## details: from a not_registered answer. With "key_removed", this key used
## to sign in here, so the account was deleted or the key removed from it.
func _show_register_panel(mode: String, details: Dictionary) -> void:
	register_panel.show()
	var browser: bool = client.offers_browser_sign_in()
	var needs_invite: bool = mode == "invite"
	invite_label.visible = needs_invite
	invite_edit.visible = needs_invite
	register_button.visible = mode != "oidc"
	var note: String = ""
	if details.get("key_removed", false):
		var account_name: String = _text(details, "account_name")
		note = (
			"This computer's key no longer signs in to your account%s here: the account was "
			+ "deleted, or the key was removed from it. "
		) % ((" " + account_name) if not account_name.is_empty() else "")
		note += ("Sign in with the browser to get back into your account, or register a new one."
			if browser else "Register a new account, or ask the galaxy's GM for help.")
	else:
		match mode:
			"open":
				note = "This galaxy is open to everyone. Pick a name to join."
			"invite":
				note = "This galaxy is invite-only. Enter your name and invite code."
			"approval":
				note = "A GM must approve new players on this galaxy before you can play."
			"oidc":
				note = ("This galaxy only takes new players through a sign-in provider. Sign up with the browser."
					if browser else "This galaxy only takes new players through a sign-in provider.")
			_:
				note = "Create an account to join this galaxy."
		if browser and mode != "oidc":
			note += " You can also sign up with the browser."
	register_note.text = note
	_refresh_controls()


func _register() -> void:
	if _busy or _browser_waiting or not register_panel.visible or not register_button.visible:
		return
	var player_name: String = player_name_edit.text.strip_edges()
	if player_name.length() < NAME_MIN_LENGTH or player_name.length() > NAME_MAX_LENGTH:
		_set_status("Your name must be %d to %d characters." % [NAME_MIN_LENGTH, NAME_MAX_LENGTH])
		return
	_set_busy(true)
	_set_status("Registering on %s..." % _manifest_text("name"))
	var result: Dictionary = await client.register(player_name, invite_edit.text.strip_edges())
	_set_busy(false)
	if result.ok:
		_handle_login_result(result)
	elif result.error == "pending_approval":
		register_panel.hide()
		_set_status("Registered. A GM must approve your account; connect again once they have.")
	elif result.error == "provider_required":
		_show_register_panel("oidc", {})
		_set_status(_describe_error(result))
	else:
		_set_status(_describe_error(result))


# --- Galaxy, account and war display -------------------------------------------

func _show_galaxy_info() -> void:
	galaxy_changed.emit()
	galaxy_info.clear()
	if client.manifest.is_empty():
		galaxy_info.add_text("Not connected.\n\nEnter the address of a LibreTroopers galaxy and press Connect.")
		return
	var ruleset: Dictionary = client.manifest.get("ruleset", {})
	_add_heading(galaxy_info, _manifest_text("name"))
	galaxy_info.add_text("Address: %s\n" % client.base_url)
	galaxy_info.add_text("Registration: %s\n" % _manifest_text("registration").capitalize())
	galaxy_info.add_text("Sign-in: %s\n" % ", ".join(_sign_in_methods()))
	galaxy_info.add_text("Ruleset: %s %s (%s)\n" % [
		_text(ruleset, "name"), _text(ruleset, "version"),
		String.humanize_size(int(ruleset.get("size", 0)))])
	galaxy_info.add_text("Server version: %s\n" % _manifest_text("server_version"))
	galaxy_info.add_text("Server key: %s\n" % _shorten(_manifest_text("server_key"), 32))

	var player: Dictionary = client.player
	if player.is_empty():
		return
	var progress: Dictionary = player.get("progress", {})
	galaxy_info.add_text("\n")
	_add_heading(galaxy_info, "Your account")
	galaxy_info.add_text("Name: %s\n" % _text(player, "name"))
	galaxy_info.add_text("Account ID: %s\n" % client.account_id())
	galaxy_info.add_text("Role: %s\n" % _text(player, "role").to_upper())
	galaxy_info.add_text("Level %d  |  %d XP  |  %d currency\n" % [
		int(progress.get("level", 0)), int(progress.get("xp", 0)), int(progress.get("currency", 0))])
	galaxy_info.add_text("Missions completed: %d\n" % int(player.get("missions_completed", 0)))
	galaxy_info.add_text("Trust level: %d\n" % int(player.get("trust_level", 0)))
	if player.get("probation", false):
		galaxy_info.add_text("On probation (new accounts can't host missions yet)\n")


func _sign_in_methods() -> PackedStringArray:
	var methods: PackedStringArray = ["Key"]
	if client.offers_passkeys():
		methods.append("Passkeys")
	for provider: Variant in client.sign_in_providers():
		if provider is Dictionary:
			methods.append(_text(provider, "name") if not _text(provider, "name").is_empty() else _text(provider, "id"))
	return methods


func _refresh_war() -> void:
	if client.base_url.is_empty() or client.manifest.is_empty():
		return
	refresh_war_button.disabled = true
	var requested_from: String = client.base_url
	var result: Dictionary = await client.get_war()
	# Drop the answer if the player disconnected or switched galaxy meanwhile.
	if client.base_url != requested_from or client.manifest.is_empty():
		return
	refresh_war_button.disabled = false
	if not result.ok:
		war_info.text = "Could not load the war: %s" % _describe_error(result)
		return
	var war: Dictionary = result.war
	_show_war(war)
	if not await _update_map(war, requested_from):
		return
	war_refresh_timer.start(_seconds_until_refresh(war))


## When to look at the war again: just after the next turn ends, and at
## least every few minutes, so the war starting, pausing or ending, and new
## attacks, show up between turns.
func _seconds_until_refresh(war: Dictionary) -> float:
	var next_turn: float = _unix_time(_text(war, "next_tick_at"))
	if next_turn <= 0.0:
		return WAR_POLL_SEC
	# A few seconds late, so the turn has been played.
	return clampf(next_turn - Time.get_unix_time_from_system() + 5.0, 10.0, WAR_POLL_SEC)


## Seconds since 1970 for an RFC 3339 time in UTC, or 0 if there is none.
func _unix_time(rfc3339: String) -> float:
	if rfc3339.length() < 19:
		return 0.0
	return float(Time.get_unix_time_from_datetime_string(rfc3339.left(19)))


## "11 h 42 min", "5 min", "under a minute".
func _duration(seconds: float) -> String:
	var minutes: int = int(seconds / 60.0)
	if minutes < 1:
		return "under a minute"
	if minutes < 60:
		return "%d min" % minutes
	if minutes < 48 * 60:
		return "%d h %d min" % [minutes / 60, minutes % 60]
	return "%d days" % (minutes / (24 * 60))


## A turn length in hours: "12 hours", "30 minutes", "2 days".
func _turn_length(turn_hours: float) -> String:
	if turn_hours < 1.0:
		return "%d minutes" % roundi(turn_hours * 60.0)
	if turn_hours >= 48.0 and is_zero_approx(fmod(turn_hours, 24.0)):
		return "%d days" % roundi(turn_hours / 24.0)
	if is_equal_approx(turn_hours, 1.0):
		return "1 hour"
	if is_equal_approx(turn_hours, roundf(turn_hours)):
		return "%d hours" % roundi(turn_hours)
	return "%s hours" % String.num(turn_hours, 2)


## Draws the war on the map. Loads what changes rarely first: the galaxy's
## colors and names once, and the map's layout when the ruleset changes.
## False if the player disconnected or switched galaxy meanwhile.
func _update_map(war: Dictionary, requested_from: String) -> bool:
	if not _site_loaded:
		var site: Dictionary = await client.get_site()
		if client.base_url != requested_from:
			return false
		# Older galaxies have none: the map keeps the launcher's colors.
		_site_loaded = true
		if site.ok:
			galaxy_map.set_site(site.site)
	if _map_layout.is_empty() or _text(_map_layout, "ruleset_version") != _text(war, "ruleset_version"):
		var loaded: Dictionary = await client.get_war_map()
		if client.base_url != requested_from:
			return false
		# Older galaxies have no layout: the map then fits the planets.
		_map_layout = loaded.map if loaded.ok else {}
	var background: Variant = _map_layout.get("background")
	var image_url: String = _text(background, "image_url") if background is Dictionary else ""
	if image_url != _map_background_url:
		_map_background_url = image_url
		var texture: Texture2D = null
		if not image_url.is_empty():
			var image: Dictionary = await client.get_map_background(image_url)
			if client.base_url != requested_from:
				return false
			if image.ok:
				texture = ImageTexture.create_from_image(image.image)
		galaxy_map.set_background(texture)
	galaxy_map.show_war(_map_layout, war)
	return true


func _show_war(war: Dictionary) -> void:
	var factions: Dictionary = {}
	for faction: Dictionary in war.get("factions", []):
		factions[_text(faction, "id")] = faction
	var planet_names: Dictionary = {}
	for planet: Dictionary in war.get("planets", []):
		planet_names[_text(planet, "id")] = _text(planet, "name")

	war_info.clear()
	var status: String = _text(war, "status")
	var title: String = "Galactic War  |  Turn %d" % int(war.get("tick", 0))
	match status:
		"preparing":
			title += "  (not started)"
		"ended":
			title += "  (ended)"
		_:
			if war.get("paused", false):
				title += "  (paused)"
	_add_heading(war_info, title)
	war_info.add_text(_war_status_line(war) + "\n\n")

	var orders: Array = war.get("major_orders", [])
	if not orders.is_empty():
		_add_heading(war_info, "Major Orders")
		for order: Dictionary in orders:
			war_info.add_text("- %s  |  reward %d  |  until %s\n" % [
				_text(order, "kind").capitalize(), int(order.get("reward", 0)), _short_date(_text(order, "deadline"))])
		war_info.add_text("\n")

	var defenses: Array = war.get("defense_events", [])
	if not defenses.is_empty():
		_add_heading(war_info, "Planets Under Attack")
		for event: Dictionary in defenses:
			war_info.add_text("- %s by " % planet_names.get(_text(event, "planet"), _text(event, "planet")))
			_add_faction_name(factions, _text(event, "attacker"))
			war_info.add_text("  |  %.0f / %.0f  |  until %s\n" % [
				float(event.get("progress", 0.0)), float(event.get("target_progress", 0.0)),
				_short_date(_text(event, "deadline"))])
		war_info.add_text("\n")

	var events: Array = war.get("events", [])
	if not events.is_empty():
		_add_heading(war_info, "Latest")
		for event: Variant in events.slice(0, LATEST_EVENTS):
			if event is Dictionary:
				war_info.add_text("- %s  |  turn %d, %s\n" % [_event_text(event, factions, planet_names),
					int(event.get("tick", 0)), _short_date(_text(event, "at"))])
		war_info.add_text("\n")

	var attacked: Dictionary = {}
	for event: Dictionary in defenses:
		attacked[_text(event, "planet")] = true
	_add_heading(war_info, "Planets")
	war_info.push_table(4)
	for header: String in ["Planet", "Owner", "Liberation", ""]:
		war_info.push_cell()
		war_info.push_bold()
		war_info.add_text(header + "   ")
		war_info.pop()
		war_info.pop()
	for planet: Dictionary in war.get("planets", []):
		war_info.push_cell()
		war_info.add_text(_text(planet, "name") + "   ")
		war_info.pop()
		war_info.push_cell()
		_add_faction_name(factions, _text(planet, "owner"))
		war_info.add_text("   ")
		war_info.pop()
		war_info.push_cell()
		war_info.add_text("%.1f%%   " % float(planet.get("liberation", 0.0)))
		war_info.pop()
		war_info.push_cell()
		if attacked.has(_text(planet, "id")):
			war_info.add_text("Under attack")
		elif planet.get("attackable", false) == true:
			war_info.add_text("Front line" if _text(war, "attack_scope") != "any" else "Can be attacked")
		war_info.pop()
	war_info.pop()


## The line under the war's title: when the next turn ends, or why none is
## coming.
func _war_status_line(war: Dictionary) -> String:
	var every: String = ""
	if war.get("turn_hours") is float or war.get("turn_hours") is int:
		every = " (a turn every %s)" % _turn_length(float(war.turn_hours))
	match _text(war, "status"):
		"preparing":
			return "The war hasn't started yet."
		"ended":
			var outcome: String = _text(war, "outcome")
			return "The war is over: %s." % (outcome.capitalize() if outcome in ["victory", "defeat"] else "it ended")
	if war.get("paused", false):
		return "The war is paused%s." % every
	var next_turn: float = _unix_time(_text(war, "next_tick_at"))
	if next_turn <= 0.0:
		return "The war is running%s." % every
	return "Next turn in %s%s." % [_duration(next_turn - Time.get_unix_time_from_system()), every]


## One war event as a sentence.
func _event_text(event: Dictionary, factions: Dictionary, planet_names: Dictionary) -> String:
	var planet: String = planet_names.get(_text(event, "planet"), _text(event, "planet"))
	var faction_id: String = _text(event, "faction")
	var faction: String = _text(factions.get(faction_id, {}), "name")
	if faction.is_empty():
		faction = faction_id
	match _text(event, "kind"):
		"war_started":
			return "The war began"
		"war_paused":
			return "The war was paused"
		"war_resumed":
			return "The war resumed"
		"war_ended":
			match _text(event, "outcome"):
				"victory":
					return "The war ended in victory"
				"defeat":
					return "The war ended in defeat"
			return "The war is over"
		"planet_captured":
			return "%s taken from %s" % [planet, faction]
		"planet_lost":
			return "%s lost to %s" % [planet, faction]
		"attack_started":
			return "%s attacked %s" % [faction, planet]
		"attack_held":
			return "%s held against %s" % [planet, faction]
		"attack_cancelled":
			return "%s's attack on %s ended" % [faction, planet]
	return _text(event, "kind").capitalize()


func _add_faction_name(factions: Dictionary, faction_id: String) -> void:
	var faction: Dictionary = factions.get(faction_id, {})
	var faction_name: String = _text(faction, "name") if not faction.is_empty() else faction_id
	var color_code: String = _text(faction, "color")
	if color_code.is_empty():
		war_info.add_text(faction_name)
		return
	war_info.push_color(Color.from_string(color_code, Color.WHITE))
	war_info.add_text(faction_name)
	war_info.pop()


func _add_heading(label: RichTextLabel, heading: String) -> void:
	label.push_bold()
	label.add_text(heading + "\n")
	label.pop()


# --- This computer's key --------------------------------------------------------

func _update_fingerprint() -> void:
	var key_fingerprint: String = client.fingerprint()
	copy_fingerprint_button.disabled = key_fingerprint.is_empty()
	show_key_file_button.disabled = not client.has_identity()
	if key_fingerprint.is_empty():
		fingerprint_label.text = "Created when you first connect to a galaxy"
	elif not client.has_identity():
		fingerprint_label.text = "%s  (key file missing)" % key_fingerprint
	else:
		fingerprint_label.text = key_fingerprint
	fingerprint_label.tooltip_text = key_fingerprint


func _copy_fingerprint() -> void:
	DisplayServer.clipboard_set(client.fingerprint())
	_set_status("Key fingerprint copied. A GM can give your account this key with it.")


## Opens the folder holding identity.key so the player can back it up.
func _show_key_file() -> void:
	OS.shell_open(client.key_file_path().get_base_dir())
	_set_status("Back up identity.key from this folder to keep this computer's sign-in key.")


func _show_identity_dialog(result: Dictionary) -> void:
	var details: Dictionary = _details(result)
	var problem: String = "is missing" if result.error == "identity_missing" else "can't be read"
	var browser: bool = client.offers_browser_sign_in()
	var text: String = (
		"This computer's sign-in key %s.\n\nKey fingerprint: %s\nKey file: %s\n\n"
		+ "To keep signing in with it, copy your backup of identity.key to that location "
		+ "and connect again.\n\n"
		+ "Or create a new key. To get back into your accounts with it, "
	) % [problem, _text(details, "fingerprint"), _text(details, "path")]
	if browser:
		text += "sign in with the browser and add this computer, or "
	text += "ask the galaxy's GM to give your account the new key (its fingerprint is in Settings)."
	identity_dialog.dialog_text = text
	_identity_browser_button.visible = browser
	identity_dialog.popup_centered()


func _on_identity_dialog_action(action: StringName) -> void:
	identity_dialog.hide()
	match action:
		&"open_folder":
			_show_key_file()
		&"browser":
			_sign_in_with_browser()


func _on_create_new_identity() -> void:
	var created: Dictionary = client.create_new_identity()
	_update_fingerprint()
	if not created.ok:
		_set_status(_describe_error(created))
		return
	_set_status("Created a new sign-in key for this computer.")
	_connect_to_galaxy()


# --- Saved galaxies -------------------------------------------------------------

func _remember_galaxy(url: String) -> void:
	var index: int = _recent_galaxies.find(url)
	if index != -1:
		_recent_galaxies.remove_at(index)
	_recent_galaxies.insert(0, url)
	_recent_galaxies.resize(mini(_recent_galaxies.size(), MAX_RECENT_GALAXIES))
	_rebuild_recent_menu()
	_save_config()


func _rebuild_recent_menu() -> void:
	recent_button.clear()
	recent_button.add_item("Recent galaxies")
	for url: String in _recent_galaxies:
		recent_button.add_item(url)
	recent_button.select(0)
	recent_button.visible = not _recent_galaxies.is_empty()


func _on_recent_selected(index: int) -> void:
	if index > 0:
		url_edit.text = recent_button.get_item_text(index)
		recent_button.select(0)
		_connect_to_galaxy()


func _load_config() -> void:
	var config: ConfigFile = ConfigFile.new()
	config.load(config_path)  # A missing file just means defaults.
	_recent_galaxies = config.get_value("galaxy", "recent", PackedStringArray())
	auto_connect_check.set_pressed_no_signal(config.get_value("galaxy", "auto_connect", true))
	if not _recent_galaxies.is_empty():
		url_edit.text = _recent_galaxies[0]
	_rebuild_recent_menu()


func _save_config() -> void:
	# Load first so the other sections of the shared file are kept.
	var config: ConfigFile = ConfigFile.new()
	config.load(config_path)
	config.set_value("galaxy", "recent", _recent_galaxies)
	config.set_value("galaxy", "auto_connect", auto_connect_check.button_pressed)
	config.save(config_path)


# --- Helpers --------------------------------------------------------------------

func _describe_error(result: Dictionary) -> String:
	var details: Dictionary = _details(result)
	match result.get("error", ""):
		"network":
			return "Could not reach the galaxy. Check the address and your connection."
		"invalid_manifest":
			return "That address isn't a LibreTroopers galaxy."
		"server_key_changed":
			return "The galaxy's server key changed. Confirm the change to continue."
		"ruleset_hash_mismatch":
			return "The downloaded ruleset was corrupted or tampered with. Try again."
		"not_registered":
			if details.get("key_removed", false):
				return "This computer's key no longer signs in to your account here: it was deleted, or the key was removed."
			if _text(details, "registration") == "oidc":
				return "You don't have an account on this galaxy yet. Sign up with the browser."
			return "You don't have an account on this galaxy yet. Register below."
		"provider_required":
			return "This galaxy only takes new players through a sign-in provider. Sign up with the browser."
		"identity_missing":
			return "This computer's sign-in key is missing. Restore your backup or create a new key."
		"identity_unreadable":
			return "This computer's sign-in key can't be read. Restore your backup or create a new key."
		"identity_save_failed":
			return "Could not save this computer's sign-in key: %s" % _text(result, "message")
		"invalid_code":
			return "The browser sign-in expired or didn't match. Start the browser sign-in again."
		"key_in_use":
			return "This computer's key belongs to another account on this galaxy."
		"cancelled":
			return "Browser sign-in cancelled."
		"timeout":
			return "The browser sign-in wasn't finished in time. Start it again when you're ready."
		"browser_failed":
			return "Couldn't open your browser."
		"unauthorized":
			return "Your session ended. Sign in again."
		"invalid_timestamp":
			return "Your computer's clock is more than 5 minutes off. Fix it and try again."
		"invalid_signature", "invalid_key":
			return "The galaxy rejected this computer's sign-in key."
		"challenge_expired":
			return "The sign-in took too long. Try again."
		"banned":
			var text: String = "You are banned from this galaxy"
			if not _text(details, "expires_at").is_empty():
				text += " until %s" % _short_date(_text(details, "expires_at"))
			if _text(details, "source").begins_with("http"):
				text += ". Appeal at %s" % _text(details, "source")
			return text + "."
		"pending_approval":
			return "Your account is waiting for a GM's approval."
		"invite_required":
			return "This galaxy needs an invite code."
		"invite_invalid":
			return "That invite code isn't valid."
		"registration_closed":
			return "This galaxy isn't accepting new players."
		"invalid_name":
			return "Your name must be %d to %d characters." % [NAME_MIN_LENGTH, NAME_MAX_LENGTH]
		"already_registered":
			return "You already have an account here. Connect again to sign in."
		"rate_limited":
			return "Too many requests. Wait a moment and try again."
		"busy":
			return "The galaxy is busy. Try again shortly."
		"not_implemented":
			return "This galaxy's sign-up method isn't supported yet."
	var message: String = _text(result, "message")
	return message if not message.is_empty() else "Something went wrong (%s)." % result.get("error", "unknown")


## Enables and shows the controls that fit the current state.
func _refresh_controls() -> void:
	var connected: bool = not client.manifest.is_empty()
	var browser: bool = connected and client.offers_browser_sign_in()
	var idle: bool = not _busy and not _browser_waiting
	connect_button.disabled = not idle
	register_button.disabled = not idle
	# A reply arriving after a disconnect would put the galaxy back on screen,
	# so only a browser wait (which a disconnect cancels) allows it.
	disconnect_button.disabled = _busy or not connected
	browser_sign_in_button.visible = browser and not client.is_logged_in() and not _browser_waiting
	browser_sign_in_button.disabled = not idle
	browser_sign_up_button.visible = browser
	browser_sign_up_button.disabled = not idle
	cancel_browser_button.visible = _browser_waiting
	manage_account_button.disabled = not connected


func _show_notice(title: String, text: String) -> void:
	_notice_dialog.title = title
	_notice_dialog.dialog_text = text
	_notice_dialog.popup_centered()


func _set_busy(busy: bool) -> void:
	_busy = busy
	_refresh_controls()
	busy_changed.emit(busy)


func _set_status(text: String) -> void:
	status_changed.emit(text)


func _manifest_text(key: String) -> String:
	return _text(client.manifest, key)


func _details(result: Dictionary) -> Dictionary:
	var details: Variant = result.get("details")
	return details if details is Dictionary else {}


## Reads a string from server JSON, treating null or missing as empty.
func _text(data: Dictionary, key: String) -> String:
	var value: Variant = data.get(key)
	return value if value is String else ""


func _shorten(text: String, max_length: int) -> String:
	return text if text.length() <= max_length else text.left(max_length) + "..."


func _short_date(rfc3339: String) -> String:
	return rfc3339.left(16).replace("T", " ")
