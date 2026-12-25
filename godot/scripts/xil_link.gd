extends Node
## Lockstep plant link, protocol xil.plant/1 (see docs/lockstep-protocol.md): one message, one physics tick.

const PROTOCOL := "xil.plant/1"
const TICKS_PER_SECOND := 100
const SETTLE_TICKS := 100
const CONNECT_MS := 10000
const IDLE_MS := 600000

var car: VehicleBody3D
var options := {}

var _peer := StreamPeerTCP.new()
var _buffer := PackedByteArray()
var _ray: RayCast3D
var _range_m := 12.0
var _obstacle: StaticBody3D
var _clock: RigidBody3D
var _settle := SETTLE_TICKS
var _pending := {}
var _next_seq := 1
var _position_m := 0.0
var _dt := 0.01

## Options after "--"; empty when no --xil=<host:port> is given.
static func parse_options() -> Dictionary:
	var found := {"car": 0, "seed": 0, "traffic": true}
	for arg in OS.get_cmdline_user_args():
		var parts := arg.split("=", true, 1)
		match parts[0]:
			"--xil":
				found["xil"] = parts[1]
			"--car":
				found["car"] = parts[1].to_int()
			"--seed":
				found["seed"] = parts[1].to_int()
			"--no-traffic":
				found["traffic"] = false
	return found

## Counts physics steps inside the physics server, independent of this script's own calls.
class StepClock extends RigidBody3D:
	var steps := 0

	func _init() -> void:
		custom_integrator = true
		can_sleep = false
		position = Vector3(0, -100, 0)

	func _integrate_forces(_state: PhysicsDirectBodyState3D) -> void:
		steps += 1

func _ready() -> void:
	process_physics_priority = 1000
	Engine.physics_ticks_per_second = TICKS_PER_SECOND
	Engine.physics_jitter_fix = 0.0
	Engine.max_physics_steps_per_frame = 1
	_clock = StepClock.new()
	add_child(_clock)
	_prepare_car()
	if not _connect():
		return
	_send({"type": "hello", "protocol": PROTOCOL, "godot": Engine.get_version_info()["string"],
		"physics_engine": str(ProjectSettings.get_setting("physics/3d/physics_engine")),
		"physics_ticks_per_second": Engine.physics_ticks_per_second,
		"car": options["car"], "seed": options["seed"], "traffic": options["traffic"]})
	var welcome := _read()
	if welcome.get("type") != "welcome" or welcome.get("protocol") != PROTOCOL:
		_fail("expected welcome of %s, got %s" % [PROTOCOL, welcome])
		return
	var period_us := int(welcome["period_us"])
	if period_us * Engine.physics_ticks_per_second != 1000000:
		_fail("period_us %d does not match %d ticks per second" % [period_us, Engine.physics_ticks_per_second])
		return
	_dt = period_us / 1e6
	car.mass = float(welcome["mass_kg"])
	_range_m = float(welcome["range_m"])

func _prepare_car() -> void:
	car.can_sleep = false
	car.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	car.linear_damp = 0.0
	_ray = car.get_node("LidarRay")
	_ray.add_exception(car)
	# at an impact the start point is in the block: without this the ray passes through and reads clear
	_ray.hit_from_inside = true

func _connect() -> bool:
	var address: PackedStringArray = str(options["xil"]).rsplit(":", true, 1)
	if address.size() != 2 or _peer.connect_to_host(address[0], address[1].to_int()) != OK:
		_fail("bad --xil=%s" % options["xil"])
		return false
	var deadline := Time.get_ticks_msec() + CONNECT_MS
	while _peer.get_status() == StreamPeerTCP.STATUS_CONNECTING and Time.get_ticks_msec() < deadline:
		OS.delay_msec(5)
		_peer.poll()
	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_fail("cannot connect to %s" % options["xil"])
		return false
	_peer.set_no_delay(true)
	return true

## Blocks the main thread until the next message: the physics step cannot run without it.
func _read() -> Dictionary:
	var started := Time.get_ticks_usec()
	while true:
		var end := _buffer.find(10)
		if end >= 0:
			var message = JSON.parse_string(_buffer.slice(0, end).get_string_from_utf8())
			_buffer = _buffer.slice(end + 1)
			return message if message is Dictionary else {"type": "unreadable"}
		_peer.poll()
		if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			break
		var available := _peer.get_available_bytes()
		if available > 0:
			_buffer.append_array(_peer.get_partial_data(available)[1])
			continue
		var waited := Time.get_ticks_usec() - started
		if waited > IDLE_MS * 1000:
			break
		if waited > 2000:
			OS.delay_usec(1000)
	return {"type": "closed"}

func _send(message: Dictionary) -> void:
	_peer.put_data((JSON.stringify(message, "", true, true) + "\n").to_utf8_buffer())

func _fail(reason: String) -> void:
	printerr("[xil] " + reason)
	if _peer.get_status() == StreamPeerTCP.STATUS_CONNECTED:
		_send({"type": "error", "reason": reason})
	_stop(2)

func _stop(code: int) -> void:
	set_physics_process(false)
	_peer.disconnect_from_host()
	get_tree().quit(code)

func _physics_process(_delta: float) -> void:
	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	if _settle > 0:
		_settle -= 1
		_push(0.0, 0.0, 8000.0)
		if _settle == 0:
			_send({"type": "ready", "physics_steps": _clock.steps})
			_take_step()
		return
	_report()
	_take_step()

func _take_step() -> void:
	var message := _read()
	match message.get("type"):
		"step":
			if int(message.get("seq", -1)) != _next_seq:
				_fail("expected step %d, got %s" % [_next_seq, message.get("seq")])
				return
			_next_seq += 1
			_pending = message
			_apply(message)
		"bye":
			_stop(0)
		"closed":
			printerr("[xil] the plant closed the connection")
			_stop(3)
		_:
			_fail("unexpected message %s" % [message])

func _apply(message: Dictionary) -> void:
	if message.has("obstacle"):
		_place_obstacle(message["obstacle"]["distance_m"])
	var act: Dictionary = message["actuators"]
	car.steering = deg_to_rad(float(act["steer_deg"]))
	_push(float(act["drive_force_n"]), float(act["slope_force_n"]),
		float(act["brake_force_n"]) + float(act["resist_force_n"]))

## Drive goes through the rear wheels. Slope, brake and resistance act on the body along the car.
func _push(drive_n: float, slope_n: float, opposing_n: float) -> void:
	for wheel in car.get_children():
		if wheel is VehicleWheel3D and wheel.use_as_traction:
			wheel.engine_force = drive_n * 0.5
	var forward := car.global_transform.basis.z
	# Brake and resistance oppose the motion and never more than stops the car within this tick.
	var free := _state().linear_velocity.dot(forward) + (drive_n - slope_n) / car.mass * _dt
	var stop := absf(free) * car.mass / _dt
	car.apply_central_force(-forward * (slope_n + signf(free) * minf(opposing_n, stop)))

func _state() -> PhysicsDirectBodyState3D:
	return PhysicsServer3D.body_get_direct_state(car.get_rid())

func _place_obstacle(distance_m) -> void:
	if _obstacle:
		_obstacle.free()
		_obstacle = null
	if distance_m == null:
		return
	var forward := _flat_forward()
	_obstacle = StaticBody3D.new()
	var shape := BoxShape3D.new()
	shape.size = Vector3(1.5, 2.0, 1.0)
	var collision := CollisionShape3D.new()
	collision.shape = shape
	_obstacle.add_child(collision)
	var mesh := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = shape.size
	mesh.mesh = box
	_obstacle.add_child(mesh)
	var front := _ray.global_position + forward * (float(distance_m) + shape.size.z * 0.5)
	_obstacle.transform = Transform3D(Basis.looking_at(forward, Vector3.UP), Vector3(front.x, 1.0, front.z))
	get_parent().add_child(_obstacle)

func _flat_forward() -> Vector3:
	var forward := car.global_transform.basis.z
	return Vector3(forward.x, 0.0, forward.z).normalized()

## The ray stays level, so that pitching under braking does not turn the road into an obstacle.
func _obstacle_m() -> float:
	_ray.target_position = _ray.global_transform.basis.inverse() * (_flat_forward() * _range_m)
	_ray.force_raycast_update()
	if _ray.is_colliding():
		return _ray.global_position.distance_to(_ray.get_collision_point())
	return _range_m

func _report() -> void:
	var state := _state()
	var at := state.transform
	var forward := at.basis.z
	var speed := state.linear_velocity.dot(forward)
	_position_m += speed * _dt
	var obstacle := _obstacle_m()
	var steer := 0.0
	for wheel in car.get_children():
		if wheel is VehicleWheel3D and wheel.use_as_steering:
			steer = rad_to_deg(wheel.steering)
	_send({"type": "state", "seq": _pending["seq"], "t_us": _pending["t_us"], "physics_steps": _clock.steps,
		"sensors": {"speed_mps": speed, "obstacle_m": obstacle, "steer_deg": steer},
		"truth": {"speed_mps": speed, "position_m": _position_m, "obstacle_m": obstacle,
			"x": at.origin.x, "y": at.origin.y, "z": at.origin.z, "yaw": atan2(forward.x, forward.z)}})
