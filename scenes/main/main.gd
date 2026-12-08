extends Control

const FOCUSED_FPS = 60
const UNFOCUSED_FPS = 5
const CONFIG_PATH = "user://launcher.cfg"
const LAUNCHER_VERSION = "0.1.0"
const RELEASES_API_URL = "https://api.github.com/repos/LibreGamesFoundation/LibreTroopers-Client/releases?per_page=100"
const RELEASES_PAGE_URL = "https://github.com/LibreGamesFoundation/LibreTroopers-Client/releases"

@onready var version_label: Label = %VersionLabel
@onready var game_path_edit: LineEdit = %GamePathEdit
@onready var launch_args_edit: LineEdit = %LaunchArgsEdit
@onready var close_on_launch_check: CheckBox = %CloseOnLaunchCheck
@onready var status_label: Label = %StatusLabel
@onready var progress_bar: ProgressBar = %ProgressBar
@onready var update_button: Button = %UpdateButton
@onready var play_button: Button = %PlayButton
@onready var file_dialog: FileDialog = %FileDialog
@onready var release_search_edit: LineEdit = %ReleaseSearchEdit
@onready var prerelease_check: CheckBox = %PrereleaseCheck
@onready var refresh_button: Button = %RefreshButton
@onready var release_list: ItemList = %ReleaseList
@onready var release_notes: RichTextLabel = %ReleaseNotes
@onready var open_release_button: Button = %OpenReleaseButton
@onready var release_request: HTTPRequest = %ReleaseRequest
@onready var galaxy_panel: GalaxyPanel = %Galaxy
@onready var news_panel: NewsPanel = %News

var _installed_version: String = ""
var _busy_jobs: int = 0
## False for the automatic check at startup, which stays quiet unless an
## update is available so it doesn't hide the galaxy's status.
var _releases_user_requested: bool = false
var _releases: Array[Dictionary] = []
var _shown_releases: Array[Dictionary] = []


func _ready() -> void:
	Engine.max_fps = FOCUSED_FPS
	version_label.text = "Launcher v%s" % LAUNCHER_VERSION
	play_button.pressed.connect(_on_play_pressed)
	update_button.pressed.connect(_fetch_releases.bind(true))
	refresh_button.pressed.connect(_fetch_releases.bind(true))
	%BrowseButton.pressed.connect(file_dialog.popup_centered)
	%SaveButton.pressed.connect(_save_settings)
	file_dialog.file_selected.connect(func(path: String) -> void: game_path_edit.text = path)
	release_search_edit.text_changed.connect(func(_text: String) -> void: _refresh_release_list())
	prerelease_check.toggled.connect(func(_on: bool) -> void: _refresh_release_list())
	release_list.item_selected.connect(_show_release)
	open_release_button.pressed.connect(_open_selected_release)
	release_request.request_completed.connect(_on_releases_received)
	galaxy_panel.status_changed.connect(_set_status)
	galaxy_panel.busy_changed.connect(_set_busy)
	news_panel.client = galaxy_panel.client
	galaxy_panel.galaxy_changed.connect(news_panel.on_galaxy_changed)
	open_release_button.disabled = true
	_load_settings()
	_fetch_releases()
	_initalize_discord()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_APPLICATION_FOCUS_IN:
			Engine.max_fps = FOCUSED_FPS
		NOTIFICATION_APPLICATION_FOCUS_OUT:
			Engine.max_fps = UNFOCUSED_FPS


# --- Game launching ---------------------------------------------------------

func _on_play_pressed() -> void:
	var path: String = game_path_edit.text.strip_edges()
	if not FileAccess.file_exists(path):
		_set_status("Game executable not found. Set it in Settings.")
		return
	var args: PackedStringArray = launch_args_edit.text.split(" ", false)
	play_button.disabled = true
	args.append_array(await galaxy_panel.get_launch_args())
	play_button.disabled = false
	var pid: int = OS.create_process(path, args)
	if pid == -1:
		_set_status("Failed to start the game.")
		return
	_set_status("Game started (PID %d)." % pid)
	if close_on_launch_check.button_pressed:
		get_tree().quit()

# --- Discord RPC ------------------------------------------------------------

func _initalize_discord() -> void:
	var presence := DiscordRichPresence.new()
	presence.app_id = "1579363725985456270"  # Discord Developer Portal
	add_child(presence)  # An autoload is the perfect parent.
	presence.set_activity({
		"details": "In the Fungus Cave",
		"state": "Level 12",
		"timestamps": {"start": int(Time.get_unix_time_from_system())},
		"assets": {"large_image": "black_hole_icon"},
	})

# --- GitHub releases --------------------------------------------------------

func _fetch_releases(user_requested: bool = false) -> void:
	if release_request.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		return
	_releases_user_requested = user_requested
	var headers: PackedStringArray = [
		"User-Agent: LibreTroopers-Launcher/%s" % LAUNCHER_VERSION,
		"Accept: application/vnd.github+json",
		"X-GitHub-Api-Version: 2022-11-28",
	]
	if release_request.request(RELEASES_API_URL, headers) != OK:
		_set_status("Could not start the release check.")
		return
	_set_releases_busy(true)
	_set_release_status("Checking for releases...")


func _on_releases_received(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_set_releases_busy(false)
	if result != HTTPRequest.RESULT_SUCCESS:
		_set_release_status("Could not reach GitHub. Check your connection.")
		return
	if code == 403 or code == 429:
		_set_release_status("GitHub rate limit reached. Try again later.")
		return
	if code != 200:
		_set_release_status("GitHub returned HTTP %d." % code)
		return
	var data: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not data is Array:
		_set_release_status("Unexpected response from GitHub.")
		return
	_releases.clear()
	for entry: Variant in data:
		if entry is Dictionary and not entry.get("draft", false):
			_releases.append(entry)
	_refresh_release_list()
	_report_latest_release()


func _refresh_release_list() -> void:
	var query: String = release_search_edit.text.strip_edges().to_lower()
	release_list.clear()
	_shown_releases.clear()
	for release: Dictionary in _releases:
		if release.get("prerelease", false) and not prerelease_check.button_pressed:
			continue
		if not query.is_empty() and not _release_matches(release, query):
			continue
		_shown_releases.append(release)
		var label: String = "%s  (%s)" % [_release_title(release), _field(release, "published_at").left(10)]
		if release.get("prerelease", false):
			label += "  [pre-release]"
		release_list.add_item(label)

	open_release_button.disabled = _shown_releases.is_empty()
	if not _shown_releases.is_empty():
		release_list.select(0)
		_show_release(0)
	elif _releases.is_empty():
		release_notes.text = "No releases have been published yet."
	else:
		release_notes.text = "No releases match your search."


func _show_release(index: int) -> void:
	var release: Dictionary = _shown_releases[index]
	release_notes.clear()
	release_notes.push_bold()
	release_notes.add_text(_release_title(release))
	release_notes.pop()
	release_notes.add_text("\nTag: %s\nPublished: %s\n\n" % [_field(release, "tag_name"), _field(release, "published_at").left(10)])
	var notes: String = _field(release, "body").strip_edges()
	release_notes.add_text(notes if not notes.is_empty() else "No release notes.")
	var assets: Array = release.get("assets", [])
	if not assets.is_empty():
		release_notes.push_bold()
		release_notes.add_text("\n\nDownloads")
		release_notes.pop()
		for asset: Dictionary in assets:
			release_notes.add_text("\n- %s (%s)" % [_field(asset, "name"), String.humanize_size(int(asset.get("size", 0)))])


func _open_selected_release() -> void:
	var selected: PackedInt32Array = release_list.get_selected_items()
	var url: String = RELEASES_PAGE_URL
	if not selected.is_empty():
		url = _field(_shown_releases[selected[0]], "html_url")
	OS.shell_open(url)


func _report_latest_release() -> void:
	var latest: Dictionary = {}
	for release: Dictionary in _releases:
		if prerelease_check.button_pressed or not release.get("prerelease", false):
			latest = release
			break
	if latest.is_empty():
		_set_release_status("No releases published yet.")
		return
	var tag: String = _field(latest, "tag_name")
	if tag == _installed_version:
		_set_release_status("Up to date (%s)." % tag)
	else:
		_set_status("Latest release: %s" % tag)


func _release_matches(release: Dictionary, query: String) -> bool:
	for key: String in ["tag_name", "name", "body"]:
		if _field(release, key).to_lower().contains(query):
			return true
	return false


func _release_title(release: Dictionary) -> String:
	var title: String = _field(release, "name")
	return title if not title.is_empty() else _field(release, "tag_name")


## Returns a string field from GitHub JSON, treating null/missing as empty.
func _field(data: Dictionary, key: String) -> String:
	var value: Variant = data.get(key)
	return value if value is String else ""


func _set_releases_busy(busy: bool) -> void:
	update_button.disabled = busy
	refresh_button.disabled = busy
	_set_busy(busy)


## Counts running jobs so the progress bar only stops when all have finished.
func _set_busy(busy: bool) -> void:
	_busy_jobs = maxi(_busy_jobs + (1 if busy else -1), 0)
	progress_bar.indeterminate = _busy_jobs > 0


# --- Settings ---------------------------------------------------------------

func _load_settings() -> void:
	var config: ConfigFile = ConfigFile.new()
	if config.load(CONFIG_PATH) != OK:
		return
	game_path_edit.text = config.get_value("game", "path", "")
	launch_args_edit.text = config.get_value("game", "args", "")
	_installed_version = config.get_value("game", "installed_version", "")
	close_on_launch_check.button_pressed = config.get_value("launcher", "close_on_launch", true)


func _save_settings() -> void:
	# Load first so sections owned by other panels (e.g. galaxies) are kept.
	var config: ConfigFile = ConfigFile.new()
	config.load(CONFIG_PATH)
	config.set_value("game", "path", game_path_edit.text.strip_edges())
	config.set_value("game", "args", launch_args_edit.text.strip_edges())
	config.set_value("game", "installed_version", _installed_version)
	config.set_value("launcher", "close_on_launch", close_on_launch_check.button_pressed)
	if config.save(CONFIG_PATH) == OK:
		_set_status("Settings saved.")
	else:
		_set_status("Could not save settings.")


## Status for release checks: only shown when the user asked for the check.
func _set_release_status(text: String) -> void:
	if _releases_user_requested:
		_set_status(text)


func _set_status(text: String) -> void:
	status_label.text = text
