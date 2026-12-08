class_name NewsPanel
extends MarginContainer
## The News tab: the connected galaxy's news posts, newest first with
## pinned ones on top. The tab's title counts posts the player hasn't
## seen yet, remembered per galaxy.

const CONFIG_PATH = "user://launcher.cfg"
const PAGE_SIZE = 10
## How often to look for new posts, such as scheduled ones going out.
const REFRESH_SECONDS = 300.0
## Looking at the tab reloads the news if it is older than this.
const STALE_MSEC = 60_000
const TAB_TITLE = "News"
const HEADING_SIZES: Array[int] = [22, 20, 18, 16, 15, 14]

## Where read news is remembered. Tests point it elsewhere.
var config_path: String = CONFIG_PATH
## The galaxy connection, from the Galaxy tab. Set before it is shown.
var client: GalaxyClient

@onready var title_label: Label = %NewsTitle
@onready var status_label: Label = %NewsStatus
@onready var refresh_button: Button = %RefreshNewsButton
@onready var website_button: Button = %NewsWebsiteButton
@onready var scroll: ScrollContainer = %NewsScroll
@onready var post_list: VBoxContainer = %PostList
@onready var refresh_timer: Timer = %NewsRefreshTimer

var _posts: Array[Dictionary] = []
var _total: int = 0
var _loaded_for: String = ""
var _loaded_at: int = -STALE_MSEC
var _loading: bool = false
var _more_button: Button


func _ready() -> void:
	refresh_button.pressed.connect(refresh)
	website_button.pressed.connect(_open_website)
	refresh_timer.timeout.connect(refresh)
	visibility_changed.connect(_on_visibility_changed)
	_show_posts()


## Loads the news again if the player connected to another galaxy or
## disconnected. The Galaxy tab calls it whenever its galaxy changes.
func on_galaxy_changed() -> void:
	var url: String = _galaxy_url()
	if url == _loaded_for:
		return
	_posts.clear()
	_total = 0
	_loaded_for = url
	_loaded_at = -STALE_MSEC
	refresh_timer.stop()
	_show_posts()
	_update_tab_title()
	if not url.is_empty():
		refresh()


## Loads the newest page of posts.
func refresh() -> void:
	var url: String = _galaxy_url()
	if url.is_empty() or _loading:
		return
	_loading = true
	refresh_button.disabled = true
	status_label.text = "Loading..."
	var result: Dictionary = await client.get_posts(PAGE_SIZE, 0)
	_loading = false
	refresh_button.disabled = false
	# Drop the answer if the player switched galaxy meanwhile.
	if _galaxy_url() != url:
		status_label.text = ""
		return
	refresh_timer.start(REFRESH_SECONDS)
	if not result.ok:
		status_label.text = _describe_error(result)
		return
	_loaded_at = Time.get_ticks_msec()
	_posts.clear()
	_add_posts(result.posts)
	_total = result.total
	status_label.text = ""
	_show_posts()
	if is_visible_in_tree():
		_mark_read()
	_update_tab_title()


func _load_more() -> void:
	var url: String = _galaxy_url()
	if url.is_empty() or _loading:
		return
	_loading = true
	_more_button.disabled = true
	var result: Dictionary = await client.get_posts(PAGE_SIZE, _posts.size())
	_loading = false
	if _galaxy_url() != url:
		return
	if not result.ok:
		_more_button.disabled = false
		status_label.text = _describe_error(result)
		return
	_add_posts(result.posts)
	_total = result.total
	_show_posts()


## Adds posts not already listed: one published meanwhile shifts the pages.
func _add_posts(posts: Array) -> void:
	var seen: Dictionary = {}
	for post: Dictionary in _posts:
		seen[post.get("id")] = true
	for post: Variant in posts:
		if post is Dictionary and not seen.has(post.get("id")):
			_posts.append(post)


func _on_visibility_changed() -> void:
	if not is_visible_in_tree():
		return
	if Time.get_ticks_msec() - _loaded_at > STALE_MSEC:
		refresh()
	_mark_read()
	_update_tab_title()


# --- Showing posts -------------------------------------------------------------

func _show_posts() -> void:
	for child: Node in post_list.get_children():
		post_list.remove_child(child)
		child.queue_free()
	_more_button = null
	var connected: bool = not _galaxy_url().is_empty()
	refresh_button.disabled = not connected or _loading
	website_button.disabled = not connected
	var galaxy: String = _text(client.manifest, "name") if client != null else ""
	title_label.text = "News from %s" % galaxy if connected and not galaxy.is_empty() else "News"
	if not connected:
		_add_note("Connect to a galaxy on the Galaxy tab to read its news.")
		return
	if _posts.is_empty():
		if _loaded_at >= 0:
			_add_note("%s hasn't posted any news yet." % (galaxy if not galaxy.is_empty() else "This galaxy"))
		return
	for post: Dictionary in _posts:
		post_list.add_child(_post_card(post))
	if _posts.size() < _total:
		_more_button = Button.new()
		_more_button.text = "Older Posts"
		_more_button.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		_more_button.pressed.connect(_load_more)
		post_list.add_child(_more_button)


func _post_card(post: Dictionary) -> Control:
	var card: PanelContainer = PanelContainer.new()
	var margin: MarginContainer = MarginContainer.new()
	for side: String in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 14)
	card.add_child(margin)
	var column: VBoxContainer = VBoxContainer.new()
	column.add_theme_constant_override("separation", 6)
	margin.add_child(column)

	var title: Label = Label.new()
	title.text = _text(post, "title")
	title.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	title.add_theme_font_size_override("font_size", 20)
	column.add_child(title)

	var meta: Label = Label.new()
	meta.theme_type_variation = &"SubtleLabel"
	var parts: PackedStringArray = []
	if post.get("pinned", false) == true:
		parts.append("Pinned")
	parts.append(_local_time(_text(post, "published_at")))
	if _edited(post):
		parts.append("edited")
	meta.text = "  ·  ".join(parts)
	column.add_child(meta)

	var body: MarkdownLabel = MarkdownLabel.new()
	body.heading_sizes = HEADING_SIZES
	body.fit_content = true
	body.scroll_active = false
	body.selection_enabled = true
	body.focus_mode = Control.FOCUS_NONE
	# Lines the text up with the title; the theme pads rich text labels.
	body.add_theme_stylebox_override("normal", StyleBoxEmpty.new())
	body.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	body.markdown_text = _prepare_markdown(_text(post, "body"))
	column.add_child(body)
	return card


func _add_note(text: String) -> void:
	var note: Label = Label.new()
	note.text = text
	note.theme_type_variation = &"SubtleLabel"
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	post_list.add_child(note)


## Makes a post's Markdown safe and useful in the launcher: images become
## links (the label would read an image's address as a file on this
## computer), and links within the galaxy's website get its address so
## they open in the browser.
func _prepare_markdown(markdown: String) -> String:
	var images: RegEx = RegEx.create_from_string("!\\[([^\\]]*)\\]\\(([^)\\s]+)(?:\\s+\"[^\"]*\")?\\)")
	var out: String = images.sub(markdown, "[Image: $1]($2)", true)
	var site_links: RegEx = RegEx.create_from_string("\\]\\((/[^)/][^)]*|/)\\)")
	return site_links.sub(out, "](%s$1)" % _galaxy_url(), true)


# --- Read and unread ----------------------------------------------------------

## Remembers the newest post shown as read, for this galaxy.
func _mark_read() -> void:
	var url: String = _galaxy_url()
	var newest: String = _newest_time()
	if url.is_empty() or newest.is_empty() or newest <= _last_read(url):
		return
	var config: ConfigFile = ConfigFile.new()
	config.load(config_path)  # Load first so the other sections are kept.
	config.set_value("news_read", url, newest)
	config.save(config_path)


func _update_tab_title() -> void:
	var tabs: TabContainer = get_parent() as TabContainer
	if tabs == null:
		return
	var unread: int = 0
	var url: String = _galaxy_url()
	if not url.is_empty() and not is_visible_in_tree():
		var read_up_to: String = _last_read(url)
		for post: Dictionary in _posts:
			if _text(post, "published_at") > read_up_to:
				unread += 1
	var title: String = TAB_TITLE
	if unread > 0:
		# Only the loaded page is counted: there may be more.
		var more: bool = unread == _posts.size() and _posts.size() < _total
		title = "%s (%d%s)" % [TAB_TITLE, unread, "+" if more else ""]
	tabs.set_tab_title(get_index(), title)


func _last_read(url: String) -> String:
	var config: ConfigFile = ConfigFile.new()
	config.load(config_path)
	var value: Variant = config.get_value("news_read", url, "")
	return value if value is String else ""


func _newest_time() -> String:
	var newest: String = ""
	for post: Dictionary in _posts:
		var published: String = _text(post, "published_at")
		if published > newest:
			newest = published
	return newest


# --- Helpers --------------------------------------------------------------------

func _galaxy_url() -> String:
	if client == null or client.manifest.is_empty():
		return ""
	return client.base_url


func _open_website() -> void:
	var url: String = _galaxy_url()
	if not url.is_empty():
		OS.shell_open(url + "/news")


func _describe_error(result: Dictionary) -> String:
	match result.get("error", ""):
		"not_found", "http_404":
			return "This galaxy's server doesn't offer news yet."
		"network":
			return "Couldn't reach the galaxy to load its news."
	return "Couldn't load the news: %s" % _text(result, "message")


## Whether a GM changed the post more than a minute after publishing it.
func _edited(post: Dictionary) -> bool:
	var published: int = _unix_time(_text(post, "published_at"))
	var updated: int = _unix_time(_text(post, "updated_at"))
	return published > 0 and updated - published > 60


## An RFC 3339 UTC time as this computer's local date and time.
func _local_time(rfc3339: String) -> String:
	var unix: int = _unix_time(rfc3339)
	if unix <= 0:
		return rfc3339
	var bias_minutes: int = int(Time.get_time_zone_from_system().get("bias", 0))
	var local: Dictionary = Time.get_datetime_dict_from_unix_time(unix + bias_minutes * 60)
	return "%04d-%02d-%02d %02d:%02d" % [local.year, local.month, local.day, local.hour, local.minute]


## Seconds since 1970 for a UTC time such as "2026-12-08T02:13:00Z", or 0.
func _unix_time(rfc3339: String) -> int:
	if rfc3339.length() < 19:
		return 0
	return Time.get_unix_time_from_datetime_string(rfc3339.left(19))


## Reads a string from server JSON, treating null or missing as empty.
func _text(data: Dictionary, key: String) -> String:
	var value: Variant = data.get(key)
	return value if value is String else ""
