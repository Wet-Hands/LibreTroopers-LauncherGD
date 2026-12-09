class_name GalaxyMap
extends Control
## Draws a LibreTroopers galaxy's war map the way the galaxy's website does:
## sector territories in the color of the faction holding them, supply
## lines, planets in their owner's color with progress rings, and planets
## under attack. Scroll or pinch to zoom, drag to pan, and click a planet
## for its details.
##
##     galaxy_map.set_site(site)            # GET /api/v1/site, optional
##     galaxy_map.set_background(texture)   # the layout's background image, optional
##     galaxy_map.show_war(layout, war)     # GET /api/v1/war/map and /api/v1/war
##
## Without a layout (galaxies older than the map settings) the map fits
## the planets and draws no territories.

## Emitted when the player clicks a planet, or "" when they click empty space.
signal planet_selected(planet_id: String)

const DEFAULT_LAYERS: Dictionary = {
	"sectors": true, "sector_labels": true, "supply_lines": true,
	"planet_labels": true, "liberation": true, "grid": false,
}
const LAYER_ORDER: PackedStringArray = ["sectors", "sector_labels", "supply_lines", "planet_labels", "liberation", "grid"]
# The website's fallback faction colors (web/src/lib/colors.ts on the server).
const PLAYER_COLORS: PackedStringArray = ["#4ea1ff", "#3ecf8e", "#7dd3fc"]
const ENEMY_COLORS: PackedStringArray = ["#ff6b6b", "#c084fc", "#f5b942", "#fb923c"]
# The website's dark theme, for galaxies that don't say theirs.
const DEFAULT_PALETTE: Dictionary = {
	"background": "#0b0e14", "text": "#e6e6e6", "muted": "#8b96a8",
	"accent": "#4ea1ff", "bad": "#ff6b6b", "panel": "#121821",
}
const DEFAULT_MAX_ZOOM := 6.0
const ZOOM_STEP := 1.5
const WHEEL_ZOOM_STEP := 1.15
const DRAG_THRESHOLD := 5.0
const PLANET_FONT_SIZE := 13
const SECTOR_FONT_SIZE := 15
const LEGEND_FONT_SIZE := 12
const LEGEND_HEIGHT := 26.0
const DETAILS_FONT_SIZE := 13
const CIRCLE_POINTS := 48
const ATTACK_DASHES := 16

## Shown when there is no map to draw.
var message: String = "":
	set(value):
		message = value
		queue_redraw()

var _layout: Dictionary = {}
var _war: Dictionary = {}
var _palette: Dictionary = DEFAULT_PALETTE.duplicate()
var _terms: Dictionary = {}
var _words: Dictionary = {}
var _uppercase_sectors: bool = true
var _background: Texture2D
var _layers: Dictionary = DEFAULT_LAYERS.duplicate()
## Once the player picks layers, a new layout no longer resets them.
var _layers_chosen: bool = false

# What show_war() works out, in map units.
var _bounds: Rect2 = Rect2(-100, -100, 200, 200)
var _max_zoom: float = DEFAULT_MAX_ZOOM
var _start_center: Vector2 = Vector2.ZERO
var _start_zoom: float = 1.0
var _view_key: String = ""
var _planets: Array[Dictionary] = []
var _planet_index: Dictionary = {}
var _territories: Array[Dictionary] = []
var _borders: PackedVector2Array = []
var _supply_lines: PackedVector2Array = []
var _grid: PackedVector2Array = []
var _sector_labels: Array[Dictionary] = []
var _legend: Array[Dictionary] = []
var _faction_names: Dictionary = {}
var _faction_colors: Dictionary = {}
var _sector_names: Dictionary = {}
var _biome_names: Dictionary = {}
var _colors: Dictionary = {}

# The view: the map point at the middle of the control, and the zoom
# (1 shows the whole of the bounds).
var _center: Vector2 = Vector2.ZERO
var _zoom: float = 1.0

var _hovered: String = ""
var _selected: String = ""
var _pressed: bool = false
var _dragging: bool = false
var _press_position: Vector2 = Vector2.ZERO
var _press_center: Vector2 = Vector2.ZERO

var _bar: HBoxContainer
var _zoom_in_button: Button
var _zoom_out_button: Button
var _layers_button: MenuButton
var _details_panel: PanelContainer
var _details_title: Label
var _details: RichTextLabel


func _ready() -> void:
	clip_contents = true
	focus_mode = Control.FOCUS_NONE
	mouse_filter = Control.MOUSE_FILTER_STOP
	_build_controls()
	_update_colors()
	_refresh_controls()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_RESIZED:
			_set_view(_center, _zoom)
			if _details_panel != null:
				_place_details()
		NOTIFICATION_MOUSE_EXIT:
			if not _pressed:
				_set_hovered("")


# --- Public -------------------------------------------------------------------

## The galaxy's website settings (GET /api/v1/site): the map takes the
## dark theme's colors and the galaxy's names for things from it.
func set_site(site: Dictionary) -> void:
	var colors: Variant = site.get("colors")
	var dark: Variant = colors.get("dark") if colors is Dictionary else null
	_palette = DEFAULT_PALETTE.duplicate()
	if dark is Dictionary:
		for key: Variant in dark:
			if dark[key] is String:
				_palette[key] = dark[key]
	var terms: Variant = site.get("terms")
	_terms = terms if terms is Dictionary else {}
	var words: Variant = site.get("words")
	_words = words if words is Dictionary else {}
	_uppercase_sectors = site.get("sector_labels_uppercase", true) == true
	_rebuild_layer_menu()
	if not _war.is_empty():
		show_war(_layout, _war)
	else:
		_update_colors()
		queue_redraw()


## The layout's background image (background.image_url), or null for none.
func set_background(texture: Texture2D) -> void:
	_background = texture
	queue_redraw()


## Draws the war. layout: GET /api/v1/war/map, or {} if the galaxy has
## none. war: GET /api/v1/war.
func show_war(layout: Dictionary, war: Dictionary) -> void:
	_layout = layout
	_war = war
	message = ""
	if not _layers_chosen:
		_layers = DEFAULT_LAYERS.duplicate()
		var layers: Variant = layout.get("layers")
		if layers is Dictionary:
			for key: String in LAYER_ORDER:
				if layers.get(key) is bool:
					_layers[key] = layers[key]
		_rebuild_layer_menu()
	_build()
	if not _planet_index.has(_selected):
		_selected = ""
	if not _planet_index.has(_hovered):
		_hovered = ""
	_show_details()
	# Starts again at the layout's view only when the map itself changed,
	# so a war refresh keeps where the player was looking.
	var key: String = var_to_str([_bounds, _start_center, _start_zoom])
	if key != _view_key:
		_view_key = key
		_set_view(_start_center, _start_zoom)
	_refresh_controls()
	queue_redraw()


## Empties the map and shows text in its place.
func clear_map(text: String = "") -> void:
	_layout = {}
	_war = {}
	_background = null
	_planets.clear()
	_planet_index.clear()
	_territories.clear()
	_sector_labels.clear()
	_legend.clear()
	_borders = PackedVector2Array()
	_supply_lines = PackedVector2Array()
	_grid = PackedVector2Array()
	_selected = ""
	_hovered = ""
	_view_key = ""
	_palette = DEFAULT_PALETTE.duplicate()
	_terms = {}
	_words = {}
	_uppercase_sectors = true
	_rebuild_layer_menu()
	_update_colors()
	_show_details()
	_refresh_controls()
	message = text


## Shows a planet's details and marks it on the map; "" to clear.
func select_planet(planet_id: String) -> void:
	_selected = planet_id if _planet_index.has(planet_id) else ""
	_show_details()
	queue_redraw()


func reset_view() -> void:
	_set_view(_start_center, _start_zoom)


# --- Working out what to draw -----------------------------------------------------

func _build() -> void:
	_faction_names.clear()
	_faction_colors.clear()
	_legend.clear()
	var player_count: int = 0
	var enemy_count: int = 0
	for faction: Variant in _array(_war, "factions"):
		if not faction is Dictionary:
			continue
		var id: String = _text(faction, "id")
		var fallback: String
		if _text(faction, "kind") == "player":
			fallback = PLAYER_COLORS[player_count % PLAYER_COLORS.size()]
			player_count += 1
		else:
			fallback = ENEMY_COLORS[enemy_count % ENEMY_COLORS.size()]
			enemy_count += 1
		var color: Color = _color(_text(faction, "color"), Color(fallback))
		_faction_colors[id] = color
		_faction_names[id] = _text(faction, "name") if not _text(faction, "name").is_empty() else id
		_legend.append({"name": _faction_names[id], "color": color})
	_sector_names = _names(_array(_war, "sectors"))
	_biome_names = _names(_array(_war, "biomes"))
	var biome_colors: Dictionary = {}
	for biome: Variant in _array(_war, "biomes"):
		if biome is Dictionary and not _text(biome, "color").is_empty():
			biome_colors[_text(biome, "id")] = _color(_text(biome, "color"), Color.TRANSPARENT)
	var sector_owners: Dictionary = {}
	for sector: Variant in _array(_war, "sectors"):
		if sector is Dictionary:
			sector_owners[_text(sector, "id")] = _text(sector, "owner")
	var attacks: Dictionary = {}
	for event: Variant in _array(_war, "defense_events"):
		if event is Dictionary:
			attacks[_text(event, "planet")] = event

	_update_colors()
	_bounds = _layout_bounds()
	var unit: float = maxf(_bounds.size.x, _bounds.size.y) * 0.018
	var scale: float = _number(_layout, "planet_scale", 1.0)
	_max_zoom = maxf(_number(_layout, "max_zoom", DEFAULT_MAX_ZOOM), 1.0)
	var view: Variant = _layout.get("view")
	if view is Dictionary and view.get("center") is Dictionary:
		_start_center = _point(view.center)
		_start_zoom = _number(view, "zoom", 1.0)
	else:
		_start_center = _bounds.get_center()
		_start_zoom = 1.0

	_planets.clear()
	_planet_index.clear()
	for planet: Variant in _array(_war, "planets"):
		if not planet is Dictionary or not planet.get("position") is Dictionary:
			continue
		var id: String = _text(planet, "id")
		var owner: String = _text(planet, "owner")
		var biome: String = _text(planet, "biome")
		var entry: Dictionary = {
			"id": id,
			"name": _text(planet, "name") if not _text(planet, "name").is_empty() else id,
			"position": _point(planet.position),
			"radius": unit * scale * _number(planet, "size", 1.0),
			"owner": owner,
			"color": _faction_colors.get(owner, Color(0.53, 0.53, 0.53)),
			"biome_color": biome_colors.get(biome, Color.TRANSPARENT),
			"liberation": clampf(_number(planet, "liberation", 0.0), 0.0, 100.0),
			"attack": attacks.get(id, {}),
			# An enemy planet the players can attack now (older servers
			# don't say).
			"attackable": planet.get("attackable", false) == true,
			"data": planet,
		}
		_planet_index[id] = _planets.size()
		_planets.append(entry)

	_supply_lines = PackedVector2Array()
	for line: Variant in _array(_war, "supply_lines"):
		if line is Array and line.size() == 2 and _planet_index.has(line[0]) and _planet_index.has(line[1]):
			_supply_lines.append(_planets[_planet_index[line[0]]].position)
			_supply_lines.append(_planets[_planet_index[line[1]]].position)

	_territories.clear()
	_borders = PackedVector2Array()
	_sector_labels.clear()
	for sector: Variant in _array(_layout, "sectors"):
		if not sector is Dictionary:
			continue
		var id: String = _text(sector, "id")
		var owner: String = sector_owners.get(id, "")
		var color: Color = _faction_colors.get(owner, _colors.muted)
		color.a = _number(_layout, "territory_opacity", 0.17)
		var cells: Array[PackedVector2Array] = []
		for cell: Variant in _array(sector, "cells"):
			var polygon: PackedVector2Array = _polygon(cell)
			# A hand-drawn border that crosses itself can't be filled.
			if polygon.size() >= 3 and not Geometry2D.triangulate_polygon(polygon).is_empty():
				cells.append(polygon)
		_territories.append({"color": color, "cells": cells})
		for edge: Variant in _array(sector, "borders"):
			if edge is Array and edge.size() == 4:
				_borders.append(Vector2(float(edge[0]), float(edge[1])))
				_borders.append(Vector2(float(edge[2]), float(edge[3])))
		if sector.get("label_position") is Dictionary:
			var label: String = _sector_names.get(id, id)
			_sector_labels.append({
				"position": _point(sector.label_position),
				"text": label.to_upper() if _uppercase_sectors else label,
			})

	_grid = PackedVector2Array()
	var spacing: float = _number(_layout, "grid_spacing", 0.0)
	if spacing > 0.0 and _bounds.size.x / spacing <= 400.0 and _bounds.size.y / spacing <= 400.0:
		var x: float = ceilf(_bounds.position.x / spacing) * spacing
		while x <= _bounds.end.x:
			_grid.append_array([Vector2(x, _bounds.position.y), Vector2(x, _bounds.end.y)])
			x += spacing
		var y: float = ceilf(_bounds.position.y / spacing) * spacing
		while y <= _bounds.end.y:
			_grid.append_array([Vector2(_bounds.position.x, y), Vector2(_bounds.end.x, y)])
			y += spacing


## The layout's bounds, or the planets with a margin as the website does.
func _layout_bounds() -> Rect2:
	var bounds: Variant = _layout.get("bounds")
	if bounds is Dictionary and _number(bounds, "width", 0.0) > 0.0 and _number(bounds, "height", 0.0) > 0.0:
		return Rect2(_number(bounds, "x", 0.0), _number(bounds, "y", 0.0),
			_number(bounds, "width", 0.0), _number(bounds, "height", 0.0))
	var points: PackedVector2Array = []
	for planet: Variant in _array(_war, "planets"):
		if planet is Dictionary and planet.get("position") is Dictionary:
			points.append(_point(planet.position))
	if points.is_empty():
		return Rect2(-100, -100, 200, 200)
	var rect: Rect2 = Rect2(points[0], Vector2.ZERO)
	for point: Vector2 in points:
		rect = rect.expand(point)
	var pad: float = maxf(40.0, 0.12 * maxf(rect.size.x, rect.size.y))
	return rect.grow(pad)


## The map's colors: the layout's, else the galaxy's theme, as on the website.
func _update_colors() -> void:
	var background: Color = _color(_palette.get("background", ""), Color(DEFAULT_PALETTE.background))
	var text: Color = _color(_palette.get("text", ""), Color(DEFAULT_PALETTE.text))
	var muted: Color = _color(_palette.get("muted", ""), Color(DEFAULT_PALETTE.muted))
	var accent: Color = _color(_palette.get("accent", ""), Color(DEFAULT_PALETTE.accent))
	var bad: Color = _color(_palette.get("bad", ""), Color(DEFAULT_PALETTE.bad))
	var panel: Color = _color(_palette.get("panel", ""), Color(DEFAULT_PALETTE.panel))
	var custom: Variant = _layout.get("colors")
	var layout_colors: Dictionary = custom if custom is Dictionary else {}
	var map_background: Variant = _layout.get("background")
	if map_background is Dictionary:
		background = _color(_text(map_background, "color"), background)
	var liberation: Color = accent
	for faction: Variant in _array(_war, "factions"):
		if faction is Dictionary and _text(faction, "kind") == "player":
			liberation = _faction_colors.get(_text(faction, "id"), accent)
			break
	_colors = {
		"background": background,
		"text": text,
		"muted": muted,
		"panel": Color(panel, 0.88),
		"grid": Color(text, 0.07),
		"supply": _color(_text(layout_colors, "supply_lines"), muted.lerp(background, 0.55)),
		"borders": _color(_text(layout_colors, "borders"), Color(text, 0.25)),
		"sector_labels": _color(_text(layout_colors, "sector_labels"), Color(text, 0.5)),
		"liberation": _color(_text(layout_colors, "liberation"), liberation),
		"attack": _color(_text(layout_colors, "attack"), bad),
		"selection": _color(_text(layout_colors, "selection"), accent),
		"hover": Color(text, 0.35),
		"track": Color(text, 0.12),
	}


# --- Drawing --------------------------------------------------------------------

func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), _colors.background)
	var font: Font = get_theme_default_font()
	if _planets.is_empty() and _territories.is_empty():
		var text: String = message if not message.is_empty() else "No planets to show."
		var width: float = maxf(size.x - 40.0, 40.0)
		draw_multiline_string(font, Vector2(20, size.y / 2), text, HORIZONTAL_ALIGNMENT_CENTER,
			width, PLANET_FONT_SIZE + 1, -1, _colors.muted)
		return

	# Shapes are drawn in map units; px is one screen pixel in map units.
	var scale: float = _scale()
	var px: float = 1.0 / scale
	draw_set_transform(_area() / 2 - _center * scale, 0.0, Vector2(scale, scale))
	if _background != null:
		var opacity: float = _number(_layout.get("background", {}), "image_opacity", 1.0)
		draw_texture_rect_region(_background, _bounds, _cover_region(_background), Color(1, 1, 1, opacity))
	if _layers.grid and not _grid.is_empty():
		draw_multiline(_grid, _colors.grid, px)
	if _layers.sectors:
		for territory: Dictionary in _territories:
			for cell: PackedVector2Array in territory.cells:
				draw_colored_polygon(cell, territory.color)
		if not _borders.is_empty():
			draw_multiline(_borders, _colors.borders, 1.2 * px, true)
	if _layers.supply_lines and not _supply_lines.is_empty():
		draw_multiline(_supply_lines, _colors.supply, 1.5 * px, true)
	for planet: Dictionary in _planets:
		_draw_planet(planet)
	draw_set_transform_matrix(Transform2D.IDENTITY)

	if _layers.sector_labels:
		for label: Dictionary in _sector_labels:
			_draw_centered_text(font, label.text, _to_screen(label.position) + Vector2(0, SECTOR_FONT_SIZE * 0.35),
				SECTOR_FONT_SIZE, _colors.sector_labels)
	for planet: Dictionary in _planets:
		if _layers.planet_labels or planet.id == _selected or planet.id == _hovered:
			var radius: float = planet.radius * scale
			_draw_centered_text(font, planet.name, _to_screen(planet.position) + Vector2(0, radius * 1.3 + PLANET_FONT_SIZE * 1.1),
				PLANET_FONT_SIZE, _colors.text)
	_draw_legend(font)


func _draw_planet(planet: Dictionary) -> void:
	var at: Vector2 = planet.position
	var radius: float = planet.radius
	if planet.id == _selected:
		draw_arc(at, radius * 1.9, 0.0, TAU, CIRCLE_POINTS, _colors.selection, radius * 0.25, true)
	elif planet.id == _hovered:
		draw_arc(at, radius * 1.9, 0.0, TAU, CIRCLE_POINTS, _colors.hover, radius * 0.25, true)
	if not planet.attack.is_empty():
		# A dashed ring, as on the website.
		var dash: float = TAU / ATTACK_DASHES
		for i: int in ATTACK_DASHES:
			draw_arc(at, radius * 2.6, i * dash, i * dash + dash * 0.6, 6, _colors.attack, radius * 0.2, true)
	var liberation: float = planet.liberation
	# The ring's track marks every planet in play: being liberated, or on
	# the front line at 0%.
	if _layers.liberation and liberation < 100.0 and (liberation > 0.0 or planet.attackable):
		draw_arc(at, radius * 1.45, 0.0, TAU, CIRCLE_POINTS, _colors.track, radius * 0.32, true)
	if _layers.liberation and liberation > 0.0 and liberation < 100.0:
		var start: float = -PI / 2
		var points: int = maxi(4, int(CIRCLE_POINTS * liberation / 100.0))
		draw_arc(at, radius * 1.45, start, start + TAU * liberation / 100.0, points, _colors.liberation, radius * 0.32, true)
	draw_circle(at, radius, planet.color, true, -1.0, true)
	if planet.biome_color.a > 0.0:
		draw_arc(at, radius, 0.0, TAU, CIRCLE_POINTS, planet.biome_color, radius * 0.28, true)


func _draw_centered_text(font: Font, text: String, baseline: Vector2, font_size: int, color: Color) -> void:
	var width: float = font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x
	var at: Vector2 = Vector2(baseline.x - width / 2, baseline.y)
	draw_string_outline(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, 4, _colors.background)
	draw_string(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, color)


## Which faction is which color, in a strip under the map.
func _draw_legend(font: Font) -> void:
	if _legend.is_empty():
		return
	var strip: Rect2 = Rect2(0, size.y - LEGEND_HEIGHT, size.x, LEGEND_HEIGHT)
	draw_rect(strip, _colors.panel)
	draw_line(strip.position, Vector2(strip.end.x, strip.position.y), _colors.grid)
	var x: float = 10.0
	var middle: float = strip.get_center().y
	for entry: Dictionary in _legend:
		draw_rect(Rect2(x, middle - 5, 10, 10), entry.color)
		x += 16.0
		draw_string(font, Vector2(x, middle + LEGEND_FONT_SIZE * 0.35), entry.name,
			HORIZONTAL_ALIGNMENT_LEFT, -1, LEGEND_FONT_SIZE, _colors.text)
		x += font.get_string_size(entry.name, HORIZONTAL_ALIGNMENT_LEFT, -1, LEGEND_FONT_SIZE).x + 18.0


## The part of the image that covers the bounds, cropping it to their shape
## (the website's "slice").
func _cover_region(texture: Texture2D) -> Rect2:
	var image_size: Vector2 = texture.get_size()
	if image_size.x <= 0.0 or image_size.y <= 0.0:
		return Rect2(Vector2.ZERO, image_size)
	var aspect: float = _bounds.size.x / _bounds.size.y
	var region: Vector2 = image_size
	if image_size.x / image_size.y > aspect:
		region.x = image_size.y * aspect
	else:
		region.y = image_size.x / aspect
	return Rect2((image_size - region) / 2, region)


# --- View -------------------------------------------------------------------------

## The part of the control the map is drawn in: all of it but the legend.
func _area() -> Vector2:
	return Vector2(size.x, size.y - (LEGEND_HEIGHT if not _legend.is_empty() else 0.0))


## Screen pixels per map unit.
func _scale() -> float:
	var area: Vector2 = _area()
	if area.x <= 0.0 or area.y <= 0.0:
		return 1.0
	return minf(area.x / _bounds.size.x, area.y / _bounds.size.y) * _zoom


func _to_screen(point: Vector2) -> Vector2:
	return (point - _center) * _scale() + _area() / 2


func _to_map(point: Vector2) -> Vector2:
	return (point - _area() / 2) / _scale() + _center


## Keeps the view inside the bounds, and the bounds in the middle when the
## whole of them fits.
func _set_view(center: Vector2, zoom: float) -> void:
	_zoom = clampf(zoom, 1.0, _max_zoom)
	var half: Vector2 = _area() / 2 / _scale()
	for axis: int in 2:
		var low: float = _bounds.position[axis] + half[axis]
		var high: float = _bounds.end[axis] - half[axis]
		center[axis] = (_bounds.position[axis] + _bounds.end[axis]) / 2 if low > high else clampf(center[axis], low, high)
	_center = center
	_refresh_controls()
	queue_redraw()


## Zooms keeping the map point under the screen point where it is.
func _zoom_at(screen_point: Vector2, zoom: float) -> void:
	var anchor: Vector2 = _to_map(screen_point)
	_zoom = clampf(zoom, 1.0, _max_zoom)
	_set_view(anchor - (screen_point - _area() / 2) / _scale(), _zoom)


# --- Input --------------------------------------------------------------------------

func _gui_input(event: InputEvent) -> void:
	if _planets.is_empty() and _territories.is_empty():
		return
	if event is InputEventMouseButton:
		var button: InputEventMouseButton = event
		match button.button_index:
			MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN:
				if button.pressed:
					var steps: float = button.factor if button.factor > 0.0 else 1.0
					var direction: float = 1.0 if button.button_index == MOUSE_BUTTON_WHEEL_UP else -1.0
					_zoom_at(button.position, _zoom * pow(WHEEL_ZOOM_STEP, steps * direction))
				accept_event()
			MOUSE_BUTTON_LEFT:
				if button.pressed:
					_pressed = true
					_dragging = false
					_press_position = button.position
					_press_center = _center
				elif _pressed:
					_pressed = false
					if _dragging:
						_dragging = false
						mouse_default_cursor_shape = Control.CURSOR_ARROW
					else:
						_selected = _planet_at(button.position)
						_show_details()
						queue_redraw()
						planet_selected.emit(_selected)
					_set_hovered(_planet_at(button.position))
				accept_event()
	elif event is InputEventMouseMotion:
		var motion: InputEventMouseMotion = event
		if _pressed:
			var moved: Vector2 = motion.position - _press_position
			if not _dragging and moved.length() >= DRAG_THRESHOLD:
				_dragging = true
				mouse_default_cursor_shape = Control.CURSOR_DRAG
				_set_hovered("")
			if _dragging:
				_set_view(_press_center - moved / _scale(), _zoom)
		else:
			_set_hovered(_planet_at(motion.position))
	elif event is InputEventMagnifyGesture:
		var magnify: InputEventMagnifyGesture = event
		_zoom_at(magnify.position, _zoom * magnify.factor)
		accept_event()
	elif event is InputEventPanGesture:
		var pan: InputEventPanGesture = event
		_set_view(_center + pan.delta * 16.0 / _scale(), _zoom)
		accept_event()


func _set_hovered(planet_id: String) -> void:
	if planet_id == _hovered:
		return
	_hovered = planet_id
	if not _dragging:
		mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND if not planet_id.is_empty() else Control.CURSOR_ARROW
	queue_redraw()


## The planet drawn at a screen point, or "".
func _planet_at(screen_point: Vector2) -> String:
	if screen_point.y > _area().y:
		return ""
	var scale: float = _scale()
	var best: String = ""
	var best_distance: float = INF
	for planet: Dictionary in _planets:
		var distance: float = _to_screen(planet.position).distance_to(screen_point)
		var reach: float = maxf(planet.radius * scale * 1.9, 8.0)
		if distance <= reach and distance < best_distance:
			best = planet.id
			best_distance = distance
	return best


func _get_tooltip(at_position: Vector2) -> String:
	var planet_id: String = _planet_at(at_position)
	if planet_id.is_empty():
		return ""
	var planet: Dictionary = _planets[_planet_index[planet_id]]
	var text: String = "%s\n%s, %d%% %s" % [planet.name, _faction_names.get(planet.owner, planet.owner),
		roundi(planet.liberation), _word("liberated", "liberated")]
	if not planet.attack.is_empty():
		text += "\n" + _cap(_word("under_attack", "under attack"))
	elif planet.attackable:
		text += "\n%s can attack it" % _cap(_term("player", true))
	return text


# --- Overlay controls ---------------------------------------------------------------

func _build_controls() -> void:
	_bar = HBoxContainer.new()
	_bar.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT, Control.PRESET_MODE_MINSIZE, 8)
	_bar.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_bar.add_theme_constant_override("separation", 4)
	add_child(_bar)
	_layers_button = MenuButton.new()
	_layers_button.text = "Layers"
	_layers_button.flat = false
	_layers_button.tooltip_text = "Choose what the map shows."
	_layers_button.get_popup().hide_on_checkable_item_selection = false
	_layers_button.get_popup().id_pressed.connect(_on_layer_toggled)
	_bar.add_child(_layers_button)
	_zoom_out_button = _overlay_button("\u2212", "Zoom out (or scroll)", func() -> void: _set_view(_center, _zoom / ZOOM_STEP))
	_zoom_in_button = _overlay_button("+", "Zoom in (or scroll)", func() -> void: _set_view(_center, _zoom * ZOOM_STEP))
	_overlay_button("Reset", "Back to the starting view", reset_view)
	for button: Button in [_zoom_out_button, _zoom_in_button]:
		button.custom_minimum_size = Vector2(32, 0)
	_rebuild_layer_menu()

	_details_panel = PanelContainer.new()
	_details_panel.visible = false
	add_child(_details_panel)
	var margin: MarginContainer = MarginContainer.new()
	for side: String in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 8)
	_details_panel.add_child(margin)
	var column: VBoxContainer = VBoxContainer.new()
	column.add_theme_constant_override("separation", 2)
	margin.add_child(column)
	var header: HBoxContainer = HBoxContainer.new()
	column.add_child(header)
	_details_title = Label.new()
	_details_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_details_title.add_theme_font_size_override("font_size", DETAILS_FONT_SIZE + 2)
	header.add_child(_details_title)
	var close: Button = Button.new()
	close.text = "\u00d7"
	close.flat = true
	close.focus_mode = Control.FOCUS_NONE
	close.tooltip_text = "Close"
	close.pressed.connect(func() -> void:
		select_planet("")
		planet_selected.emit(""))
	header.add_child(close)
	_details = RichTextLabel.new()
	_details.custom_minimum_size = Vector2(250, 0)
	_details.add_theme_stylebox_override("normal", StyleBoxEmpty.new())
	_details.fit_content = true
	_details.scroll_active = false
	_details.selection_enabled = true
	_details.add_theme_font_size_override("normal_font_size", DETAILS_FONT_SIZE)
	_details.add_theme_font_size_override("bold_font_size", DETAILS_FONT_SIZE + 1)
	column.add_child(_details)


func _overlay_button(text: String, tooltip: String, action: Callable) -> Button:
	var button: Button = Button.new()
	button.text = text
	button.tooltip_text = tooltip
	button.focus_mode = Control.FOCUS_NONE
	button.pressed.connect(action)
	_bar.add_child(button)
	return button


func _rebuild_layer_menu() -> void:
	if _layers_button == null:
		return
	var names: Dictionary = {
		"sectors": _cap(_term("sector", true)),
		"sector_labels": "%s names" % _cap(_term("sector")),
		"supply_lines": _cap(_term("supply_line", true)),
		"planet_labels": "%s names" % _cap(_term("planet")),
		"liberation": "%s progress" % _cap(_word("liberation", "liberation")),
		"grid": "Grid",
	}
	var popup: PopupMenu = _layers_button.get_popup()
	popup.clear()
	for i: int in LAYER_ORDER.size():
		var key: String = LAYER_ORDER[i]
		popup.add_check_item(names[key], i)
		popup.set_item_checked(i, _layers.get(key, false))


func _on_layer_toggled(id: int) -> void:
	var key: String = LAYER_ORDER[id]
	_layers[key] = not _layers.get(key, false)
	_layers_chosen = true
	_layers_button.get_popup().set_item_checked(id, _layers[key])
	queue_redraw()


func _refresh_controls() -> void:
	if _zoom_in_button == null:
		return
	var has_map: bool = not (_planets.is_empty() and _territories.is_empty())
	_bar.visible = has_map
	_zoom_in_button.disabled = _zoom >= _max_zoom
	_zoom_out_button.disabled = _zoom <= 1.0


## The selected planet's details, in the bottom right corner.
func _show_details() -> void:
	if _details == null:
		return
	if _selected.is_empty():
		_details_panel.visible = false
		return
	var planet: Dictionary = _planets[_planet_index[_selected]]
	var data: Dictionary = planet.data
	var style: StyleBoxFlat = StyleBoxFlat.new()
	style.bg_color = Color(_colors.panel, 0.96)
	style.border_color = Color(_colors.text, 0.18)
	style.set_border_width_all(1)
	style.set_corner_radius_all(6)
	_details_panel.add_theme_stylebox_override("panel", style)
	_details_title.text = planet.name
	_details.clear()
	_details.add_text("Held by ")
	_details.push_color(planet.color)
	_details.add_text(_faction_names.get(planet.owner, planet.owner))
	_details.pop()
	var sector: String = _text(data, "sector")
	if not sector.is_empty():
		_details.add_text("\n%s: %s" % [_cap(_term("sector")), _sector_names.get(sector, sector)])
	var biome: String = _text(data, "biome")
	if not biome.is_empty():
		_details.add_text("\nBiome: %s" % _biome_names.get(biome, biome))
	_details.add_text("\n%s: %.1f%%" % [_cap(_word("liberation", "liberation")), planet.liberation])
	if planet.attackable:
		_details.add_text("\n")
		_details.push_color(_colors.liberation)
		_details.add_text("%s can attack it" % _cap(_term("player", true)))
		_details.pop()
	if not planet.attack.is_empty():
		var attacker: String = _text(planet.attack, "attacker")
		_details.add_text("\n")
		_details.push_color(_colors.attack)
		_details.add_text("%s by %s (%.0f / %.0f)" % [_cap(_word("under_attack", "under attack")),
			_faction_names.get(attacker, attacker), _number(planet.attack, "progress", 0.0),
			_number(planet.attack, "target_progress", 0.0)])
		_details.pop()
	var description: String = _text(data, "description")
	if not description.is_empty():
		_details.add_text("\n\n" + description)
	_details_panel.visible = true
	# The label measures its wrapped text once laid out.
	_place_details.call_deferred()


## Keeps the details box in the bottom right corner, above the legend.
func _place_details() -> void:
	if not _details_panel.visible:
		return
	var box: Vector2 = _details_panel.get_combined_minimum_size()
	var bottom: float = size.y - 8.0 - (LEGEND_HEIGHT if not _legend.is_empty() else 0.0)
	_details_panel.position = Vector2(size.x - 8.0 - box.x, bottom - box.y)
	_details_panel.size = box


# --- Helpers --------------------------------------------------------------------------

## The galaxy's name for a thing (site terms), such as "sector".
func _term(key: String, plural: bool = false) -> String:
	var term: Variant = _terms.get(key)
	if term is Dictionary and term.get("other" if plural else "one") is String:
		return term["other" if plural else "one"]
	var fallback: String = key.replace("_", " ")
	return fallback + "s" if plural else fallback


## The galaxy's word for something (site words), such as "liberated".
func _word(key: String, fallback: String) -> String:
	var value: Variant = _words.get(key)
	return value if value is String and not value.is_empty() else fallback


func _cap(text: String) -> String:
	return text.left(1).to_upper() + text.substr(1)


func _names(list: Array) -> Dictionary:
	var out: Dictionary = {}
	for entry: Variant in list:
		if entry is Dictionary:
			out[_text(entry, "id")] = _text(entry, "name") if not _text(entry, "name").is_empty() else _text(entry, "id")
	return out


func _polygon(cell: Variant) -> PackedVector2Array:
	var out: PackedVector2Array = []
	if cell is Array:
		for point: Variant in cell:
			if point is Array and point.size() == 2:
				out.append(Vector2(float(point[0]), float(point[1])))
	return out


func _point(position: Dictionary) -> Vector2:
	return Vector2(_number(position, "x", 0.0), _number(position, "y", 0.0))


func _color(code: String, fallback: Color) -> Color:
	return Color.from_string(code, fallback) if not code.is_empty() else fallback


func _array(data: Dictionary, key: String) -> Array:
	var value: Variant = data.get(key)
	return value if value is Array else []


func _number(data: Variant, key: String, fallback: float) -> float:
	if not data is Dictionary:
		return fallback
	var value: Variant = data.get(key)
	return float(value) if value is float or value is int else fallback


## Reads a string from server JSON, treating null or missing as empty.
func _text(data: Dictionary, key: String) -> String:
	var value: Variant = data.get(key)
	return value if value is String else ""
