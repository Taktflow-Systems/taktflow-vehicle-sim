# Lockstep plant protocol `xil.plant/1`

A test world (the *plant client*) moves one car of the simulator step by step. The world owns the clock: the
simulator runs exactly one physics tick for each message it receives.

## Start

```
<godot> --headless --path godot --fixed-fps 100 -- --xil=127.0.0.1:<port> --seed=<n> --car=<n> --no-traffic
```

| Argument after `--` | Meaning |
|---|---|
| `--xil=<host:port>` | Connect out to this address and run in lockstep. Without it the simulator behaves as before. |
| `--seed=<n>` | Seed of every random source in the scene (default 0). |
| `--car=<n>` | Car that the world drives, 0 to 5 (default 0, the player car). |
| `--no-traffic` | Build only that car. Without it the other cars drive with seeded random choices. |

In lockstep mode the simulator binds no socket (the UDP bridge client stays off) and ignores the keyboard.
Without `--headless` the same mode draws a window; the frame rate (vsync) then limits the speed.

## Messages

TCP, one JSON object per line (UTF-8, newline at the end). The simulator is the TCP client.

| Order | Direction | Message |
|---|---|---|
| 1 | simulator to world | `{"type":"hello","protocol":"xil.plant/1","godot":"...","physics_engine":"...","physics_ticks_per_second":100,"car":0,"seed":1,"traffic":false}` |
| 2 | world to simulator | `{"type":"welcome","protocol":"xil.plant/1","period_us":10000,"mass_kg":1500,"range_m":12}` |
| 3 | simulator to world | `{"type":"ready","physics_steps":99}` after 100 ticks with the brakes on, so the car rests on its wheels |
| 4 | world to simulator | `{"type":"step","seq":1,"t_us":0,"actuators":{...},"obstacle":{"distance_m":8}}` |
| 5 | simulator to world | `{"type":"state","seq":1,"t_us":0,"physics_steps":100,"sensors":{...},"truth":{...}}` |
| end | world to simulator | `{"type":"bye"}` |

Steps 4 and 5 repeat; `seq` starts at 1 and grows by one.

- `actuators`: `drive_force_n` (positive forward), `brake_force_n` (all four wheels together), `resist_force_n`
  (rolling resistance and drag, always against the motion), `slope_force_n` (grade, positive pulls backwards),
  `steer_deg` (front wheels, positive left).
- `obstacle` (optional): places a block this far ahead of the car's sensor, fixed to the ground; `null` removes it.
- `sensors`: `speed_mps` (along the car), `obstacle_m` (level ray from the front; `range_m` when it hits nothing),
  `steer_deg` (wheel angle).
- `truth`: `speed_mps`, `position_m` (distance driven, signed), `obstacle_m`, `x`, `y`, `z` (metres), `yaw`
  (radians, 0 along +Z, positive to the left).

## Errors

Every error ends the run; nobody continues with an old value.

| Case | Who sees it | Result |
|---|---|---|
| `seq` wrong or missing in a `step` | simulator | `{"type":"error","reason":...}`, exit code 2 |
| wrong protocol or period in `welcome` | simulator | same |
| connection closed without `bye` | simulator | exit code 3 |
| no message for 600 s | simulator | exit code 3 |
| wrong `seq`, `t_us` or tick counter in a `state` | world | error |
| no answer within the world's deadline, or connection closed | world | error |
| `hello` with another protocol version, tick rate, seed, car or traffic setting | world | error |

## How the physics waits

`scripts/xil_link.gd` reads the next message inside its `_physics_process`, after every other node
(`process_physics_priority`), and **blocks the main thread** until the message is there. Godot's main loop runs
the physics server step right after the `_physics_process` calls, so the step cannot run before its message and
no second call can come before the step is done. The alternatives (pausing the tree, or switching the physics
server off) leave the number of ticks between two messages to the frame timing.

For exactly one tick per message the link also sets 100 physics ticks per second,
`Engine.max_physics_steps_per_frame = 1` and `Engine.physics_jitter_fix = 0`; `--fixed-fps 100` gives each
frame 10 ms of simulated time, so headless runs do not wait for real time.

**Proof in every run.** A body with a custom integrator (`StepClock`) counts the calls that the physics server
makes to it, one per physics step. The counter goes with each `state`; the world refuses a run in which it does
not grow by exactly one.

A force set for step `n` is in the velocity reported in `state` `n`. A window does not answer the desktop while
the simulator waits for a message.

## Repeatability

Each run starts a new process, so it starts from the same state. The only random sources (tree shapes, traffic
choices) use the global generator, which `--seed` seeds. The project does not set `physics/3d/physics_engine`,
so Godot's default, GodotPhysics3D, computes the steps (not Jolt). Equal inputs on the same machine and the
same Godot version give equal values; other machines or versions are not promised to.

## Forces

The motor drives the rear wheels (`VehicleWheel3D.engine_force`) and steering turns the front wheels. Brake,
resistance and slope act on the car body along its length; brake and resistance never push harder than what stops
the car within the tick, so a braked car stands still. The wheel brake of `VehicleBody3D` is not used: at rest it
leaves a speed of a few centimetres per second.
