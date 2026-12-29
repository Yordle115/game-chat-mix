#!/usr/bin/env bats

load 'test_helper'

GCM_GAME_SINK="game_sink"

# probe_start with extra environment, so a probe can look like a Steam game.
game_probe_start() {
  local client="$1" pid
  shift
  env -i PATH="$PATH" HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
    PULSE_SERVER="$PULSE_SERVER" "$@" \
    paplay --device="$GCM_MASTER" --client-name="$client" --raw --rate=48000 \
    --channels=2 --format=s16le /dev/zero >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >"$GCM_RUN/probes/$pid.pid"
  GCM_PROBE_PIDS+=("$pid")
}

# A stand-in process called $2 that plays as client $1; the rest is appended to
# its command line.
renamed_probe_start() {
  local client="$1" binary="$BATS_TEST_TMPDIR/$2"
  shift 2
  [ -f "$binary" ] || cp "$(readlink -f "$(command -v paplay)")" "$binary"
  env -i PATH="$PATH" HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
    PULSE_SERVER="$PULSE_SERVER" \
    bash -c 'exec -a paplay "$0" "$@"' "$binary" \
    --device="$GCM_MASTER" --client-name="$client" --raw --rate=48000 \
    --channels=2 --format=s16le "$@" /dev/zero >/dev/null 2>&1 &
  printf '%s\n' "$!" >"$GCM_RUN/probes/$!.pid"
}

# A program that talks to PipeWire directly instead of through PipeWire-Pulse.
native_probe_start() {
  local name="$1" wav="$BATS_FILE_TMPDIR/silence.wav"
  shift
  if [ ! -f "$wav" ]; then
    {
      printf 'RIFF\xff\xff\xff\x7fWAVEfmt \x10\x00\x00\x00\x01\x00\x02\x00'
      printf '\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x10\x00data\xdb\xff\xff\x7f'
      head -c 23040000 /dev/zero
    } >"$wav"
  fi
  env -i PATH="$PATH" HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" "$@" \
    pw-play --target "$GCM_MASTER" -P "{ application.name = \"$name\" node.name = \"$name\" }" \
    "$wav" >/dev/null 2>&1 &
  printf '%s\n' "$!" >"$GCM_RUN/probes/$!.pid"
}

stream_gone() {
  [ -z "$(stream_id_of_client "$1")" ]
}

all_sinks_at() {
  set_volume_retry "$GCM_CHAT_SINK" "$1"
  set_volume_retry "$GCM_CATCHALL_SINK" "$2"
  set_volume_retry "$GCM_GAME_SINK" "$3"
}

volumes_are() {
  wait_volume "$GCM_CHAT_SINK" "$1" 4
  wait_volume "$GCM_CATCHALL_SINK" "$2" 4
  wait_volume "$GCM_GAME_SINK" "$3" 4
}

@test "fresh start creates the game sink on the master at INITIAL_VOLUME" {
  daemon_start INITIAL_VOLUME=40
  wait_sink_exists "$GCM_GAME_SINK"
  wait_volume "$GCM_GAME_SINK" 40
  [ "$(module_master_of "$GCM_GAME_SINK")" = "$GCM_MASTER" ]
}

@test "a process started by Steam lands on the game sink, others do not" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  game_probe_start "gcm-native-game" SteamAppId=570 SteamGameId=570
  game_probe_start "gcm-shortcut-game" SteamAppId=0 SteamGameId=12345678901234567890
  game_probe_start "gcm-steam-client" SteamAppId=0 SteamGameId=0
  probe_start "gcm-browser"
  wait_stream_on "gcm-native-game" "$GCM_GAME_SINK"
  wait_stream_on "gcm-shortcut-game" "$GCM_GAME_SINK"
  wait_stream_on "gcm-steam-client" "$GCM_CATCHALL_SINK"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
}

@test "programs named after an .exe land on the game sink" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "Some Launcher.EXE"
  probe_start "vlc.exeggutor"
  wait_stream_on "Some Launcher.EXE" "$GCM_GAME_SINK"
  wait_stream_on "vlc.exeggutor" "$GCM_CATCHALL_SINK"
}

@test "Wine's loader is recognised by its binary, whatever the program calls itself" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  renamed_probe_start "Some Game" wine64-preloader
  wait_stream_on "Some Game" "$GCM_GAME_SINK"
}

@test "chat inside a Steam environment is still chat" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  game_probe_start "WEBRTC VoiceEngine" SteamAppId=570
  wait_stream_on "WEBRTC VoiceEngine" "$GCM_CHAT_SINK"
}

@test "a Steam game that talks to PipeWire directly is found through its client" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  native_probe_start "gcm-direct-game" SteamAppId=570
  native_probe_start "gcm-direct-other"
  wait_stream_on "gcm-direct-game" "$GCM_GAME_SINK"
  wait_stream_on "gcm-direct-other" "$GCM_CATCHALL_SINK"
}

@test "Minecraft is told apart from other Java programs" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  renamed_probe_start "java" java --stream-name=/libraries/com/mojang/minecraft/client.jar
  renamed_probe_start "java-ide" java --stream-name=/opt/some-ide/lib/app.jar
  wait_stream_on "java" "$GCM_GAME_SINK"
  wait_stream_on "java-ide" "$GCM_CATCHALL_SINK"
}

@test "GAME_MINECRAFT=0 leaves Minecraft on the catch-all sink" {
  daemon_start GAME_MINECRAFT=0
  wait_sink_exists "$GCM_GAME_SINK"
  renamed_probe_start "java" java --stream-name=/libraries/com/mojang/minecraft/client.jar
  wait_stream_on "java" "$GCM_CATCHALL_SINK"
}

@test "osu! is recognised out of the box" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "PipeWire ALSA [osu!]"
  wait_stream_on "PipeWire ALSA [osu!]" "$GCM_GAME_SINK"
}

@test "GAME_MATCH replaces the built-in list and GAME_STEAM=0 turns the Steam check off" {
  daemon_start GAME_MATCH='gcm-only' GAME_STEAM=0
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "gcm-only-this"
  game_probe_start "gcm-native-game" SteamAppId=570
  wait_stream_on "gcm-only-this" "$GCM_GAME_SINK"
  wait_stream_on "gcm-native-game" "$GCM_CATCHALL_SINK"
}

@test "GAME_EXTRA adds to the built-in list instead of replacing it" {
  daemon_start GAME_EXTRA='retroarch|gcm-listed'
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "RetroArch"
  probe_start "Launcher.exe"
  probe_start "gcm-browser"
  wait_stream_on "RetroArch" "$GCM_GAME_SINK"
  wait_stream_on "Launcher.exe" "$GCM_GAME_SINK"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
}

@test "an empty GAME_MATCH matches nothing" {
  daemon_start GAME_MATCH=
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "gcm-browser"
  probe_start "Launcher.exe"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
  wait_stream_on "Launcher.exe" "$GCM_CATCHALL_SINK"
}

@test "with a game playing, balance moves chat and game and leaves the rest alone" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  game_probe_start "gcm-native-game" SteamAppId=570
  probe_start "gcm-browser"
  wait_stream_on "gcm-native-game" "$GCM_GAME_SINK"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
  all_sinks_at 50 44 50

  run "$GCM_BALANCE_SCRIPT" game
  [ "$status" -eq 0 ]
  volumes_are 48 44 52
  run "$GCM_BALANCE_SCRIPT" chat
  [ "$status" -eq 0 ]
  volumes_are 50 44 50
}

@test "without a game, balance moves chat and the rest and the game sink follows" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  probe_start "gcm-browser"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
  all_sinks_at 50 50 70

  run "$GCM_BALANCE_SCRIPT" chat
  [ "$status" -eq 0 ]
  volumes_are 52 48 48
}

@test "balance goes back to the rest once the game has closed" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  game_probe_start "gcm-native-game" SteamAppId=570
  probe_start "gcm-browser"
  wait_stream_on "gcm-native-game" "$GCM_GAME_SINK"
  wait_stream_on "gcm-browser" "$GCM_CATCHALL_SINK"
  all_sinks_at 60 50 40
  run "$GCM_BALANCE_SCRIPT" chat
  volumes_are 62 50 38

  kill "${GCM_PROBE_PIDS[0]}"
  wait_until 5 stream_gone "gcm-native-game"
  run "$GCM_BALANCE_SCRIPT" chat
  [ "$status" -eq 0 ]
  volumes_are 64 48 48
}

@test "reset puts all three sinks back even while a game is playing" {
  daemon_start
  wait_sink_exists "$GCM_GAME_SINK"
  game_probe_start "gcm-native-game" SteamAppId=570
  wait_stream_on "gcm-native-game" "$GCM_GAME_SINK"
  all_sinks_at 80 30 20
  run "$GCM_BALANCE_SCRIPT" reset
  [ "$status" -eq 0 ]
  volumes_are 50 50 50
}

@test "invalid game settings are rejected" {
  run env GAME_MATCH='(' bash "$GCM_MIX_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not a valid extended regular expression"* ]]
  run env GAME_EXTRA='osu!(' bash "$GCM_MIX_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"GAME_EXTRA is not a valid extended regular expression"* ]]
  run env GAME_STEAM=yes bash "$GCM_MIX_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"GAME_STEAM must be 0 or 1"* ]]
  run env GAME_SINK="$GCM_CHAT_SINK" bash "$GCM_MIX_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"GAME_SINK must differ"* ]]
}
