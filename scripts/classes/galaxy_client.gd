## Example LibreTroopers galaxy client for the launcher (Godot 4).
##
## Add it to the scene tree, then:
##
##     var result := await client.join("https://orion.example.net")
##     if not result.ok and result.error == "not_registered":
##         result = await client.register("Player Name", invite_code)
##
## On a galaxy that offers passkeys or sign-in providers, a player can
## sign in through their browser instead, then add this computer's key
## to their account so later logins need no browser:
##
##     if client.offers_browser_sign_in():
##         result = await client.sign_in_with_browser()
##         if result.ok:
##             await client.add_key_to_account()
##
## To draw the war map, read get_war() and get_war_map() (and get_site()
## for the galaxy's colors and names), and give them to a GalaxyMap.
##
## Every method returns a Dictionary with "ok": bool. On failure it also
## has "error" (the server's stable error code, or one of this script's
## own: "network", "invalid_manifest", "server_key_changed",
## "ruleset_hash_mismatch", "identity_missing", "identity_unreadable",
## "identity_save_failed", "browser_failed", "cancelled", "timeout"),
## "message" and, for some codes, "details".
##
## The account's ID is player["id"]. The key's fingerprint only names this
## computer's key: an account can have several keys, and they can change.
##
## The key is an RSA key stored unencrypted in user://identity.key. Its
## fingerprint is also recorded in user://identity.cfg, so a lost or
## unreadable key is reported ("identity_missing", "identity_unreadable")
## instead of being silently replaced by a new one.
class_name GalaxyClient
extends Node

const KEY_PATH := "user://identity.key"
const IDENTITY_PATH := "user://identity.cfg"
const PINS_PATH := "user://galaxies.cfg"
const RULESET_DIR := "user://rulesets"
const LOGIN_HEADER := "LibreTroopers login v1"

const BROWSER_SIGN_IN_TIMEOUT_SEC := 300.0
const CALLBACK_READ_TIMEOUT_MSEC := 10000
const CALLBACK_MAX_BYTES := 16384

## Where the identity and caches are stored. Tests point these elsewhere.
var key_path := KEY_PATH
var identity_path := IDENTITY_PATH
var pins_path := PINS_PATH
var ruleset_dir := RULESET_DIR
## Opens a URL in the player's browser. Tests replace it.
var browser_opener: Callable = OS.shell_open

var base_url := ""
var manifest: Dictionary = {}
var token := ""
var token_expires_at := ""
var player: Dictionary = {}
var ruleset_path := ""

var _crypto := Crypto.new()
var _key: CryptoKey
var _browser_sign_in_cancelled := false


# --- Identity -------------------------------------------------------------

## True when the identity key is loaded or its file exists.
func has_identity() -> bool:
	return _key != null or FileAccess.file_exists(key_path)


func is_logged_in() -> bool:
	return token != ""


## The fingerprint saved when the identity was created or last loaded.
## Still known after the key file is lost, so the player can be told.
func recorded_fingerprint() -> String:
	var record := ConfigFile.new()
	record.load(identity_path)  # A missing file just means nothing recorded.
	return record.get_value("identity", "fingerprint", "")


## The key file's location on disk, for backups.
func key_file_path() -> String:
	return ProjectSettings.globalize_path(key_path)


## Loads the identity key, or creates one if this player never had one.
## Never replaces a key that existed: a missing or unreadable key file
## fails, and only create_new_identity() starts over.
func prepare_identity() -> Dictionary:
	if _key != null:
		return {"ok": true}
	var recorded := recorded_fingerprint()
	if FileAccess.file_exists(key_path):
		var key := CryptoKey.new()
		if key.load(key_path) != OK:
			return {"ok": false, "error": "identity_unreadable",
				"message": "Your identity key file can't be read.",
				"details": {"path": key_file_path(), "fingerprint": recorded}}
		_key = key
	elif not recorded.is_empty():
		return {"ok": false, "error": "identity_missing",
			"message": "Your identity key file is missing.",
			"details": {"path": key_file_path(), "fingerprint": recorded}}
	else:
		return create_new_identity()
	# Records the fingerprint the first time, or after a restored backup.
	if fingerprint() != recorded:
		return _record_fingerprint()
	return {"ok": true}


## Generates and saves a new identity. An existing key file is renamed,
## never deleted, so it can still be restored.
func create_new_identity() -> Dictionary:
	var key := _crypto.generate_rsa(2048)
	if FileAccess.file_exists(key_path):
		var backup := "%s.old-%d" % [key_path, int(Time.get_unix_time_from_system())]
		var moved := DirAccess.rename_absolute(key_path, backup)
		if moved != OK:
			return {"ok": false, "error": "identity_save_failed",
				"message": "Could not move the old identity key aside: " + error_string(moved)}
	var saved := key.save(key_path)
	if saved != OK or not FileAccess.file_exists(key_path):
		return {"ok": false, "error": "identity_save_failed",
			"message": "Could not save your identity key: " + error_string(saved)}
	_key = key
	return _record_fingerprint()


func _record_fingerprint() -> Dictionary:
	var record := ConfigFile.new()
	record.load(identity_path)
	record.set_value("identity", "fingerprint", fingerprint())
	record.set_value("identity", "key_file", key_path)
	record.set_value("identity", "recorded_at", Time.get_datetime_string_from_system(true))
	var saved := record.save(identity_path)
	if saved != OK:
		return {"ok": false, "error": "identity_save_failed",
			"message": "Could not save your identity record: " + error_string(saved)}
	return {"ok": true}


## The public key as a PEM "PUBLIC KEY" block, which the server expects.
## Call prepare_identity() first.
func public_key_pem() -> String:
	return _key.save_to_string(true) if _key != null else ""


## This computer's key's ID: hex SHA-256 of the public key's DER bytes.
## It names the key, not the player: the account's ID is account_id().
## A GM can give a player's account this key by its fingerprint.
## Falls back to the recorded one if the key isn't loaded.
func fingerprint() -> String:
	if _key == null and (not has_identity() or not prepare_identity().ok):
		return recorded_fingerprint()
	var body := ""
	for line in public_key_pem().split("\n", false):
		if not line.begins_with("-----"):
			body += line.strip_edges()
	return _sha256(Marshalls.base64_to_raw(body)).hex_encode()


# --- Joining --------------------------------------------------------------

## Reads the manifest, checks the server key, syncs the ruleset and logs in.
func join(url: String) -> Dictionary:
	# Drop the previous galaxy's session so its token is never sent elsewhere.
	reset()
	base_url = url.strip_edges().trim_suffix("/")
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/.well-known/libretroopers.json")
	if r.code != 200:
		var failure := _fail(r)
		if failure.error.begins_with("http_"):
			failure.error = "invalid_manifest"
		return failure
	if not (r.json is Dictionary and r.json.has("server_key") and r.json.get("ruleset") is Dictionary):
		return {"ok": false, "error": "invalid_manifest",
			"message": "This address doesn't serve a LibreTroopers galaxy manifest."}
	manifest = r.json

	var pinned := _check_server_key()
	if not pinned.ok:
		return pinned

	var synced: Dictionary = await sync_ruleset()
	if not synced.ok:
		return synced

	# Checked after the manifest is known, so a player whose key is lost
	# can still sign in through the browser.
	var identity := prepare_identity()
	if not identity.ok:
		return identity
	return await login()


## Pins the server key on first join and refuses a changed one afterwards.
## A changed key means the GM lost it, or someone is impersonating the
## galaxy: ask the player before calling accept_new_server_key().
func _check_server_key() -> Dictionary:
	var pins := ConfigFile.new()
	pins.load(pins_path)  # A missing file just means no pins yet.
	var pinned: String = pins.get_value("server_keys", base_url, "")
	if pinned == "":
		accept_new_server_key()
	elif pinned != manifest["server_key"]:
		return {"ok": false, "error": "server_key_changed",
			"message": "This galaxy's server key has changed since you last joined.",
			"details": {"pinned": pinned, "offered": manifest["server_key"]}}
	return {"ok": true}


func accept_new_server_key() -> void:
	var pins := ConfigFile.new()
	pins.load(pins_path)
	pins.set_value("server_keys", base_url, manifest["server_key"])
	pins.save(pins_path)


## Downloads the ruleset if this exact version isn't cached, and checks its hash.
func sync_ruleset() -> Dictionary:
	var info: Dictionary = manifest["ruleset"]
	var sha: String = info["sha256"]
	ruleset_path = "%s/%s.zip" % [ruleset_dir, sha]
	if FileAccess.file_exists(ruleset_path):
		return {"ok": true, "path": ruleset_path}

	var r: Dictionary = await _request(HTTPClient.METHOD_GET, info["url"], null, false)
	if r.code != 200:
		return _fail(r)
	var bytes: PackedByteArray = r.body
	if _sha256(bytes).hex_encode() != sha:
		return {"ok": false, "error": "ruleset_hash_mismatch",
			"message": "The downloaded ruleset doesn't match the galaxy's manifest."}

	DirAccess.make_dir_recursive_absolute(ruleset_dir)
	var f := FileAccess.open(ruleset_path, FileAccess.WRITE)
	if f == null:
		return {"ok": false, "error": "io", "message": error_string(FileAccess.get_open_error())}
	f.store_buffer(bytes)
	f.close()
	return {"ok": true, "path": ruleset_path}


# --- Login and registration -----------------------------------------------

## Logs in. Fails with "not_registered" (details.registration gives the
## mode), "pending_approval" or "banned" among others.
func login() -> Dictionary:
	var s: Dictionary = await _signed()
	if not s.ok:
		return s
	var r: Dictionary = await _request(HTTPClient.METHOD_POST, "/api/v1/auth/verify", s.body)
	if r.code == 200:
		_set_session(r.json, true)
		return {"ok": true}
	var failure := _fail(r)
	# A key that signed in here before but is now unknown: the account was
	# deleted, or the key was removed from it (on the website, or replaced).
	var known := account_record()
	if failure.error == "not_registered" and known.get("key", "") == fingerprint():
		var details: Dictionary = failure.get("details", {})
		details["key_removed"] = true
		details["account_name"] = known.get("name", "")
		details["account_id"] = known.get("id", "")
		failure["details"] = details
	return failure


## Creates an account. In "approval" mode it fails with "pending_approval"
## until a GM approves it; then call login() again.
func register(player_name: String, invite_code := "") -> Dictionary:
	var s: Dictionary = await _signed()
	if not s.ok:
		return s
	var body: Dictionary = s.body
	body["name"] = player_name
	if invite_code != "":
		body["invite_code"] = invite_code
	var r: Dictionary = await _request(HTTPClient.METHOD_POST, "/api/v1/auth/register", body)
	match r.code:
		200:
			_set_session(r.json, true)
			return {"ok": true}
		202:
			return {"ok": false, "error": "pending_approval",
				"message": "Your account is waiting for a GM to approve it."}
	return _fail(r)


## Forgets the galaxy and session at once, then tells the server in the
## background. Nothing waits for the server, so a slow or offline galaxy
## can't delay the disconnect or clear a session made afterwards.
func logout() -> void:
	cancel_browser_sign_in()
	var old_url := base_url
	var old_token := token
	reset()
	if old_url.is_empty() or old_token.is_empty():
		return
	var http := HTTPRequest.new()
	http.use_threads = true
	http.timeout = 10.0
	add_child(http)
	http.request_completed.connect(http.queue_free.unbind(4))
	if http.request(old_url + "/api/v1/auth/logout",
			["Accept: application/json", "Authorization: Bearer " + old_token],
			HTTPClient.METHOD_POST) != OK:
		http.queue_free()


## Clears everything known about the current galaxy and session.
func reset() -> void:
	base_url = ""
	manifest = {}
	token = ""
	token_expires_at = ""
	player = {}
	ruleset_path = ""


## Requests a challenge and signs the login message. Each challenge works
## once, so every login or registration attempt needs a new one.
func _signed() -> Dictionary:
	# Never log in or register with a key that isn't safely saved.
	var identity := prepare_identity()
	if not identity.ok:
		return identity
	var r: Dictionary = await _request(HTTPClient.METHOD_POST, "/api/v1/auth/challenge",
		{"public_key": public_key_pem()})
	if r.code != 200:
		return _fail(r)
	var nonce: String = r.json["nonce"]
	var ts := int(Time.get_unix_time_from_system())
	var message := "%s\nserver_key: %s\nnonce: %s\ntimestamp: %d" % [
		LOGIN_HEADER, manifest["server_key"], nonce, ts]
	# RSA: PKCS #1 v1.5 signature over the SHA-256 of the message.
	var signature := _crypto.sign(HashingContext.HASH_SHA256, _sha256(message.to_utf8_buffer()), _key)
	return {"ok": true, "body": {
		"nonce": nonce,
		"timestamp": ts,
		"signature": Marshalls.raw_to_base64(signature),
	}}


## signed_in_with_key: true when this computer's key made the session,
## which proves the key belongs to the account.
func _set_session(session: Dictionary, signed_in_with_key: bool) -> void:
	token = session["token"]
	token_expires_at = session["expires_at"]
	player = session["player"]
	_remember_account(signed_in_with_key)


# --- Accounts -------------------------------------------------------------

## The signed-in account's own ID. Older accounts use their first key's
## fingerprint as their ID, but it is not a fingerprint: don't treat it as one.
func account_id() -> String:
	var value: Variant = player.get("id")
	return value if value is String else ""


## What this launcher last knew about its account on the current galaxy:
## {"id", "name", "key"}, where "key" is the fingerprint of this computer's
## key if that key has signed in to the account. Empty if never signed in.
func account_record() -> Dictionary:
	var pins := ConfigFile.new()
	pins.load(pins_path)
	var record: Variant = pins.get_value("accounts", base_url, {})
	return record if record is Dictionary else {}


func _remember_account(signed_in_with_key: bool) -> void:
	if base_url.is_empty() or account_id().is_empty():
		return
	var previous := account_record()
	var record := {"id": account_id(), "name": player.get("name", "")}
	if signed_in_with_key:
		record["key"] = fingerprint()
	elif previous.get("id", "") == record["id"]:
		record["key"] = previous.get("key", "")
	var pins := ConfigFile.new()
	pins.load(pins_path)
	pins.set_value("accounts", base_url, record)
	pins.save(pins_path)


## The galaxy's account page, where players manage keys, passkeys and
## linked accounts, or delete their account. It signs in separately.
func account_page_url() -> String:
	return base_url + "/account" if not base_url.is_empty() else ""


# --- Browser sign-in ------------------------------------------------------

## True when the galaxy offers passkeys or sign-in providers, which happen
## on its website (manifest auth.passkeys and auth.providers).
func offers_browser_sign_in() -> bool:
	var auth: Variant = manifest.get("auth")
	if not auth is Dictionary:
		return false
	var providers: Variant = auth.get("providers")
	return auth.get("passkeys", false) == true or (providers is Array and not providers.is_empty())


## The sign-in providers the GM set up, as [{"id", "name"}].
func sign_in_providers() -> Array:
	var auth: Variant = manifest.get("auth")
	var providers: Variant = auth.get("providers") if auth is Dictionary else null
	return providers if providers is Array else []


func offers_passkeys() -> bool:
	var auth: Variant = manifest.get("auth")
	return auth is Dictionary and auth.get("passkeys", false) == true


func _browser_login_path() -> String:
	var auth: Variant = manifest.get("auth")
	var path: Variant = auth.get("browser_login") if auth is Dictionary else null
	if not path is String or path.is_empty():
		return "/login"
	return path if path.begins_with("/") else "/" + path


## Signs in on the galaxy's website, where the player can use a passkey or
## a sign-in provider, or sign up. Uses a loopback redirect with PKCE: the
## code the browser brings back is useless without the verifier, which
## never leaves this computer. Fails with "cancelled" after
## cancel_browser_sign_in(), "timeout", or the server's errors
## ("invalid_code", "banned", "pending_approval").
func sign_in_with_browser(timeout_sec := BROWSER_SIGN_IN_TIMEOUT_SEC) -> Dictionary:
	if manifest.is_empty():
		return {"ok": false, "error": "invalid_manifest", "message": "Connect to a galaxy first."}
	_browser_sign_in_cancelled = false
	var server := TCPServer.new()
	var listening := server.listen(0, "127.0.0.1")
	if listening != OK:
		return {"ok": false, "error": "network",
			"message": "Could not listen on a local port: " + error_string(listening)}

	# 48 random bytes make a 64-character verifier of A-Z a-z 0-9 - _.
	var verifier := _base64url(_crypto.generate_random_bytes(48))
	var state := _base64url(_crypto.generate_random_bytes(24))
	var challenge := _base64url(_sha256(verifier.to_ascii_buffer()))
	var redirect_uri := "http://127.0.0.1:%d/callback" % server.get_local_port()
	var url := "%s%s?redirect_uri=%s&code_challenge=%s&state=%s" % [
		base_url, _browser_login_path(), redirect_uri.uri_encode(), challenge, state]
	var opened: Variant = browser_opener.call(url)
	if opened is int and opened != OK:
		server.stop()
		return {"ok": false, "error": "browser_failed",
			"message": "Could not open the browser.", "details": {"url": url}}

	var outcome: Dictionary = await _wait_for_callback(server, state, timeout_sec)
	server.stop()
	if not outcome.ok:
		return outcome

	# The code expires 2 minutes after the browser got it: redeem it now.
	var r: Dictionary = await _request(HTTPClient.METHOD_POST, "/api/v1/auth/token",
		{"code": outcome.code, "code_verifier": verifier})
	if r.code == 200:
		_set_session(r.json, false)
		return {"ok": true}
	return _fail(r)


## Stops a browser sign-in that is waiting for the browser.
func cancel_browser_sign_in() -> void:
	_browser_sign_in_cancelled = true


## Serves the loopback port until the browser brings back the code for
## this sign-in. Each connection is read on its own, so an idle connection
## a browser opens in advance can't hold up the real one, and a request for
## an older sign-in (wrong state) is answered and ignored.
func _wait_for_callback(server: TCPServer, state: String, timeout_sec: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)
	var connections: Array[Dictionary] = []
	var outcome := {}
	while outcome.is_empty():
		if _browser_sign_in_cancelled:
			outcome = {"ok": false, "error": "cancelled", "message": "Browser sign-in cancelled."}
			break
		if Time.get_ticks_msec() > deadline:
			outcome = {"ok": false, "error": "timeout", "message": "The browser sign-in wasn't finished in time."}
			break
		# Polling 10 times a second keeps the launcher idle while it waits.
		await get_tree().create_timer(0.1).timeout
		while server.is_connection_available():
			connections.append({"peer": server.take_connection(), "data": PackedByteArray(),
				"since": Time.get_ticks_msec()})
		for connection: Dictionary in connections.duplicate():
			var peer: StreamPeerTCP = connection.peer
			peer.poll()
			var available := peer.get_available_bytes()
			if available > 0:
				var read: Array = peer.get_data(available)
				if read[0] == OK:
					connection["data"] = (connection.data as PackedByteArray) + (read[1] as PackedByteArray)
			var request: String = (connection.data as PackedByteArray).get_string_from_utf8()
			if request.contains("\r\n\r\n") or connection.data.size() > CALLBACK_MAX_BYTES:
				var answer := _answer_callback(peer, request, state)
				connections.erase(connection)
				if not answer.is_empty():
					outcome = answer
			elif peer.get_status() != StreamPeerTCP.STATUS_CONNECTED \
					or Time.get_ticks_msec() - int(connection.since) > CALLBACK_READ_TIMEOUT_MSEC:
				peer.disconnect_from_host()
				connections.erase(connection)
	for connection: Dictionary in connections:
		(connection.peer as StreamPeerTCP).disconnect_from_host()
	return outcome


## Answers one browser request. Returns {"ok": true, "code"} for this
## sign-in's callback, an error for a callback reporting one, or {} for
## anything to ignore (another path, or an older sign-in's state).
func _answer_callback(peer: StreamPeerTCP, request: String, state: String) -> Dictionary:
	var target := request.get_slice("\r\n", 0).get_slice(" ", 1)
	var params := {}
	if target.get_slice("?", 0) == "/callback":
		for pair in target.get_slice("?", 1).split("&", false):
			params[pair.get_slice("=", 0).uri_decode()] = pair.get_slice("=", 1).replace("+", " ").uri_decode()

	var galaxy := str(manifest.get("name", "the galaxy"))
	var result := {}
	var status := "200 OK"
	var heading := ""
	var text := ""
	if params.is_empty():
		status = "404 Not Found"
		heading = "Not found"
	elif params.get("state", "") != state:
		status = "400 Bad Request"
		heading = "This sign-in is out of date"
		text = "Go back to the launcher and use its newest sign-in."
	elif params.has("error"):
		heading = "Sign-in didn't finish"
		text = "%s Go back to the launcher to try again." % params.get("message", params.error)
		result = {"ok": false, "error": params.error, "message": params.get("message", "")}
	elif str(params.get("code", "")).is_empty():
		status = "400 Bad Request"
		heading = "Sign-in didn't finish"
		text = "The galaxy didn't send a sign-in code. Go back to the launcher to try again."
		result = {"ok": false, "error": "invalid_code", "message": "No sign-in code."}
	else:
		# The launcher still has to redeem the code, so don't claim success here.
		heading = "Signing in to %s" % galaxy
		text = "The sign-in was handed to the launcher. You can close this tab and go back to it."
		result = {"ok": true, "code": params.code}

	var html := (
		"<!doctype html><meta charset=\"utf-8\"><title>%s</title>"
		+ "<body style=\"font-family:sans-serif;background:#202531;color:#e0e0e0;"
		+ "display:flex;align-items:center;justify-content:center;height:90vh;text-align:center\">"
		+ "<div><h2>%s</h2><p>%s</p></div>"
	) % [heading.xml_escape(), heading.xml_escape(), text.xml_escape()]
	var body := html.to_utf8_buffer()
	var header := ("HTTP/1.1 %s\r\nContent-Type: text/html; charset=utf-8\r\n"
		+ "Content-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n") % [status, body.size()]
	peer.put_data(header.to_utf8_buffer())
	peer.put_data(body)
	peer.disconnect_from_host()
	return result


## Adds this computer's key to the signed-in account, so login() works
## from now on. With replace, the account's other keys are removed and its
## other sessions end (for a player whose old key was lost or stolen).
## Fails with "key_in_use" if the key belongs to another account here.
func add_key_to_account(replace := false) -> Dictionary:
	if not is_logged_in():
		return {"ok": false, "error": "unauthorized", "message": "Sign in first."}
	var s: Dictionary = await _signed()
	if not s.ok:
		return s
	var body: Dictionary = s.body
	body["replace"] = replace
	var r: Dictionary = await _request(HTTPClient.METHOD_POST, "/api/v1/me/keys", body)
	if r.code != 200:
		return _fail(r)
	_remember_account(true)
	return {"ok": true, "credentials": r.json}


# --- Reading the galaxy ---------------------------------------------------

## The logged-in player's profile. Fails with "unauthorized" when the
## session has expired: call login() again.
func get_me() -> Dictionary:
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/me")
	if r.code != 200:
		return _fail(r)
	player = r.json
	return {"ok": true, "player": player}


## The whole war state. It changes once per turn: war.next_tick_at says
## when the next ends (war.turn_hours apart) while the war runs, so poll no
## more often than every few minutes.
func get_war() -> Dictionary:
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/war")
	if r.code != 200:
		return _fail(r)
	return {"ok": true, "war": r.json}


## A planet's liberation history, for charts. Times are RFC 3339 strings.
func get_history(planet_id: String, from := "", to := "") -> Dictionary:
	var query := "?planet=" + planet_id.uri_encode()
	if from != "":
		query += "&from=" + from.uri_encode()
	if to != "":
		query += "&to=" + to.uri_encode()
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/war/history" + query)
	if r.code != 200:
		return _fail(r)
	return {"ok": true, "history": r.json}


## How to draw the galaxy map: its settings and each sector's territory.
## It only changes with the ruleset, so fetch it again only when the war's
## ruleset_version differs from the map's. Galaxies older than the map
## settings answer "not_found" (or "http_404").
func get_war_map() -> Dictionary:
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/war/map")
	if r.code != 200:
		return _fail(r)
	if not r.json is Dictionary:
		return {"ok": false, "error": "invalid_response", "message": "The galaxy sent a map that can't be read."}
	return {"ok": true, "map": r.json}


## The map's background image, from the map's background.image_url, as an
## Image. Only loads images from the galaxy itself.
func get_map_background(image_url: String) -> Dictionary:
	var path := image_url
	if path.begins_with(base_url + "/"):
		path = path.trim_prefix(base_url)
	if not path.begins_with("/") or path.begins_with("//"):
		return {"ok": false, "error": "invalid_url", "message": "The map's background isn't on this galaxy."}
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, path, null, false)
	if r.code != 200:
		return _fail(r)
	var bytes: PackedByteArray = r.body
	var image := Image.new()
	var loaded := ERR_FILE_UNRECOGNIZED
	# The server only takes PNG, JPEG and WebP backgrounds.
	if bytes.size() >= 8 and bytes.slice(0, 8) == PackedByteArray([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]):
		loaded = image.load_png_from_buffer(bytes)
	elif bytes.size() >= 3 and bytes.slice(0, 3) == PackedByteArray([0xFF, 0xD8, 0xFF]):
		loaded = image.load_jpg_from_buffer(bytes)
	elif bytes.size() >= 12 and bytes.slice(0, 4).get_string_from_ascii() == "RIFF" \
			and bytes.slice(8, 12).get_string_from_ascii() == "WEBP":
		loaded = image.load_webp_from_buffer(bytes)
	if loaded != OK:
		return {"ok": false, "error": "invalid_image", "message": "The map's background image can't be read."}
	return {"ok": true, "image": image}


## A page of the galaxy's news: {"posts": [...], "total": n}, pinned
## posts first, then newest first. Each post has "id", "title", "body"
## (Markdown), "pinned", "published_at" and "updated_at". Scheduled posts
## appear once their time comes, so ask again now and then. Galaxies
## without news answer "not_found" (or "http_404").
func get_posts(limit := 20, offset := 0) -> Dictionary:
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/posts?limit=%d&offset=%d" % [limit, offset])
	if r.code != 200:
		return _fail(r)
	if not (r.json is Dictionary and r.json.get("posts") is Array):
		return {"ok": false, "error": "invalid_response", "message": "The galaxy sent news that can't be read."}
	return {"ok": true, "posts": r.json.posts, "total": int(r.json.get("total", 0))}


## The galaxy website's look and names (colors, terms and words), which
## the launcher can use to match it. Older galaxies answer "not_found".
func get_site() -> Dictionary:
	var r: Dictionary = await _request(HTTPClient.METHOD_GET, "/api/v1/site")
	if r.code != 200:
		return _fail(r)
	if not r.json is Dictionary:
		return {"ok": false, "error": "invalid_response", "message": "The galaxy sent settings that can't be read."}
	return {"ok": true, "site": r.json}


# --- Plumbing -------------------------------------------------------------

## Sends one request. Returns {"code", "body", "json"}; code 0 means the
## request never got an HTTP answer.
func _request(method: HTTPClient.Method, path: String, body: Variant = null, parse_json := true) -> Dictionary:
	var http := HTTPRequest.new()
	http.use_threads = true
	http.timeout = 30.0
	add_child(http)
	var headers := PackedStringArray(["Accept: application/json"])
	var data := ""
	if body != null:
		headers.append("Content-Type: application/json")
		data = JSON.stringify(body)
	if token != "":
		headers.append("Authorization: Bearer " + token)

	var err := http.request(base_url + path, headers, method, data)
	if err != OK:
		http.queue_free()
		return {"code": 0, "body": PackedByteArray(), "json": null,
			"network_error": "could not send request: " + error_string(err)}
	var res: Array = await http.request_completed
	http.queue_free()

	var out := {"code": res[1], "body": res[3], "json": null}
	if res[0] != HTTPRequest.RESULT_SUCCESS:
		out["code"] = 0
		out["network_error"] = "request failed (HTTPRequest result %d)" % res[0]
		return out
	if parse_json:
		var bytes: PackedByteArray = res[3]
		if bytes.size() > 0:
			out["json"] = JSON.parse_string(bytes.get_string_from_utf8())
	return out


func _fail(r: Dictionary) -> Dictionary:
	if r.code == 0:
		return {"ok": false, "error": "network", "message": r.get("network_error", "network error")}
	var json = r.json
	if json is Dictionary and json.has("error"):
		return {"ok": false, "error": json["error"], "message": json.get("message", ""),
			"details": json.get("details", {}), "status": r.code}
	return {"ok": false, "error": "http_%d" % r.code, "message": "unexpected response", "status": r.code}


## Base64url without padding, as PKCE uses for the code challenge.
static func _base64url(data: PackedByteArray) -> String:
	return Marshalls.raw_to_base64(data).replace("+", "-").replace("/", "_").rstrip("=")


static func _sha256(data: PackedByteArray) -> PackedByteArray:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(data)
	return ctx.finish()
