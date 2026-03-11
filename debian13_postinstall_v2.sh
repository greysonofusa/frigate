#!/bin/bash
# =============================================================================
# Debian 13 Trixie — Post-Install Script v2 (NATIVE / NO DOCKER)
# Services: UFW | Mosquitto MQTT | Frigate NVR | Home Assistant Core | Ollama AI
# STT: faster-whisper | TTS: Piper | Input: Logitech USB Webcam + Mic
# =============================================================================

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; NC='\033[0m'

log()     { echo -e "${GREEN}[✔ INFO]${NC}  $1"; }
warn()    { echo -e "${YELLOW}[⚠ WARN]${NC}  $1"; }
error()   { echo -e "${RED}[✘ ERROR]${NC} $1"; exit 1; }
section() {
  echo -e "\n${BLUE}╔══════════════════════════════════════════╗${NC}"
  echo -e "${BLUE}║  $1${NC}"
  echo -e "${BLUE}╚══════════════════════════════════════════╝${NC}\n"
}

# ── Root Check ────────────────────────────────────────────────────────────────
[[ $EUID -ne 0 ]] && error "Must be run as root: sudo bash $0"

# =============================================================================
# ── USER VARIABLES — EDIT THESE BEFORE RUNNING ───────────────────────────────
# =============================================================================
TIMEZONE="America/Chicago"
HOST_IP=$(hostname -I | awk '{print $1}')

# Frigate — Replace with your real RTSP stream before running
CAM1_NAME="front_door"
CAM1_RTSP="rtsp://user:password@192.168.1.100:554/stream1"

# Ollama model — llama3.2 is fast, llama3.1:8b is smarter/slower
OLLAMA_MODEL="llama3.2"

# Service directories
FRIGATE_DIR="/opt/frigate"
HA_DIR="/srv/homeassistant"
AI_DIR="/opt/ai-assistant"

# Service users
FRIGATE_USER="frigate"
HA_USER="homeassistant"

# =============================================================================
# STEP 1 — SYSTEM UPDATE & BASE PACKAGES
# =============================================================================
section "STEP 1 — System Update & Base Packages"

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"

apt-get install -y \
  curl wget git vim htop net-tools ufw \
  ca-certificates gnupg lsb-release \
  apt-transport-https software-properties-common \
  build-essential pkg-config cmake ninja-build \
  python3 python3-pip python3-venv python3-dev \
  python3-wheel python3-setuptools \
  ffmpeg libopencv-dev python3-opencv \
  v4l-utils \
  libffi-dev libssl-dev libjpeg-dev libopenjp2-7 \
  libtiff-dev libwebp-dev libpng-dev \
  libavcodec-dev libavformat-dev libavutil-dev \
  libswscale-dev libavdevice-dev \
  libsqlite3-dev \
  libdbus-1-dev \
  zlib1g-dev libbz2-dev libreadline-dev \
  portaudio19-dev libsndfile1 libsndfile1-dev \
  alsa-utils alsa-tools \
  pulseaudio pulseaudio-utils \
  espeak-ng \
  mosquitto mosquitto-clients \
  nodejs npm \
  jq openssl

timedatectl set-timezone "$TIMEZONE"
timedatectl set-ntp true
log "Timezone -> $TIMEZONE, NTP enabled"

# Disable swap (recommended for Home Assistant)
swapoff -a
sed -i '/[[:space:]]swap[[:space:]]/d' /etc/fstab
log "Swap disabled"

# =============================================================================
# STEP 2 — UFW FIREWALL
# =============================================================================
section "STEP 2 — UFW Firewall"

ufw --force reset
ufw default deny incoming
ufw default allow outgoing

ufw allow 22/tcp    comment 'SSH'
ufw allow 8123/tcp  comment 'Home Assistant'
ufw allow 5000/tcp  comment 'Frigate Web UI'
ufw allow 8554/tcp  comment 'Frigate RTSP restream'
ufw allow 8555/tcp  comment 'Frigate WebRTC TCP'
ufw allow 8555/udp  comment 'Frigate WebRTC UDP'
ufw allow 1883/tcp  comment 'MQTT Broker'
ufw allow 11434/tcp comment 'Ollama LLM API'
ufw allow 5353/udp  comment 'mDNS'

ufw --force enable
log "UFW enabled"
ufw status verbose

# =============================================================================
# STEP 3 — MOSQUITTO MQTT BROKER
# =============================================================================
section "STEP 3 — Mosquitto MQTT Broker"

# Generate random password and save immediately before anything can fail
MQTT_PASS="mqtt_$(openssl rand -hex 6)"
echo "MQTT_PASS=${MQTT_PASS}" > /root/.postinstall_secrets
chmod 600 /root/.postinstall_secrets

# Stop mosquitto before touching config — apt may have auto-started it
systemctl stop mosquitto 2>/dev/null || true

cat > /etc/mosquitto/conf.d/homelab.conf << 'MQTT_EOF'
listener 1883 0.0.0.0
allow_anonymous false
password_file /etc/mosquitto/passwd
persistence true
persistence_location /var/lib/mosquitto/
log_dest file /var/log/mosquitto/mosquitto.log
log_type all
MQTT_EOF

# -c creates/overwrites password file, second call appends
mosquitto_passwd -b -c /etc/mosquitto/passwd frigate "$MQTT_PASS"
mosquitto_passwd -b    /etc/mosquitto/passwd homeassistant "$MQTT_PASS"

chmod 640 /etc/mosquitto/passwd
chown root:mosquitto /etc/mosquitto/passwd

# Explicitly restart so the new config is loaded cleanly
systemctl enable mosquitto
systemctl restart mosquitto

sleep 2
systemctl is-active --quiet mosquitto \
  || error "Mosquitto failed to start — check: journalctl -u mosquitto"
log "Mosquitto running on port 1883"

# =============================================================================
# STEP 4 — go2rtc (RTSP restreamer — required by Frigate)
# =============================================================================
section "STEP 4 — go2rtc Binary"

# Fetch latest release tag dynamically — fall back if GitHub API is unavailable
GO2RTC_VER=$(curl -fsSL https://api.github.com/repos/AlexxIT/go2rtc/releases/latest \
  | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/') || GO2RTC_VER="1.9.4"
[[ -z "$GO2RTC_VER" ]] && GO2RTC_VER="1.9.4"
log "go2rtc version: ${GO2RTC_VER}"

wget -q --show-progress \
  "https://github.com/AlexxIT/go2rtc/releases/download/v${GO2RTC_VER}/go2rtc_linux_amd64" \
  -O /usr/local/bin/go2rtc
chmod +x /usr/local/bin/go2rtc
log "go2rtc installed -> /usr/local/bin/go2rtc"

# =============================================================================
# STEP 5 — FRIGATE NVR (Native install from GitHub source)
# =============================================================================
section "STEP 5 — Frigate NVR (Native from GitHub source)"

# IMPORTANT: Frigate NVR is NOT available on PyPI.
# 'pip install frigate' installs a completely unrelated package and will NOT work.
# Frigate must be cloned from GitHub and installed from source.

# Create dedicated system user
id "$FRIGATE_USER" &>/dev/null || useradd -r -s /bin/false -d "$FRIGATE_DIR" "$FRIGATE_USER"
usermod -aG video,audio,render "$FRIGATE_USER"

mkdir -p "$FRIGATE_DIR"/{config,media/{clips,snapshots,recordings},logs,src}
chown -R "$FRIGATE_USER:$FRIGATE_USER" "$FRIGATE_DIR"

# Clone Frigate source
log "Cloning Frigate NVR from GitHub..."
git clone --depth=1 https://github.com/blakeblackshear/frigate.git "$FRIGATE_DIR/src"

# Build the web UI — Frigate serves its own frontend, this is required
log "Building Frigate web UI (takes a few minutes)..."
cd "$FRIGATE_DIR/src/web"
npm install --silent
npm run build --silent
cd "$FRIGATE_DIR/src"

# Create Python venv AS the frigate user so internal shebangs are correct
# Do NOT create as root then chown — the venv shebang paths will be wrong
log "Creating Frigate Python venv as frigate user..."
sudo -u "$FRIGATE_USER" python3 -m venv "$FRIGATE_DIR/venv"
sudo -u "$FRIGATE_USER" "$FRIGATE_DIR/venv/bin/pip" install --upgrade pip --quiet
sudo -u "$FRIGATE_USER" "$FRIGATE_DIR/venv/bin/pip" install --quiet \
  -r "$FRIGATE_DIR/src/requirements.txt"
sudo -u "$FRIGATE_USER" "$FRIGATE_DIR/venv/bin/pip" install --quiet \
  -e "$FRIGATE_DIR/src"

log "Frigate source installed"

# ── Frigate config.yml ────────────────────────────────────────────────────────
# NOTE: 'environment_vars' is NOT a valid Frigate config section — removed.
# Media path is set via FRIGATE_MEDIA_FOLDER env var in the systemd service.
# Top-level record/snapshots blocks removed — defined per-camera only to avoid conflicts.
cat > "$FRIGATE_DIR/config/config.yml" << FRIGATE_EOF
# Frigate NVR Configuration
# Docs: https://docs.frigate.video/configuration/

mqtt:
  enabled: true
  host: 127.0.0.1
  port: 1883
  user: frigate
  password: ${MQTT_PASS}
  topic_prefix: frigate
  client_id: frigate
  stats_interval: 60

# go2rtc — Frigate uses this to restream cameras internally
# Frigate will locate the system go2rtc binary from PATH automatically
go2rtc:
  streams:
    ${CAM1_NAME}: ${CAM1_RTSP}
    # Logitech USB webcam — uncomment after confirming path: v4l2-ctl --list-devices
    # logitech_local: "ffmpeg:/dev/video0#video=v4l2"

# CPU detector — works without any hardware accelerator
# To add a Coral USB TPU later, replace this section with:
#   coral:
#     type: edgetpu
#     device: usb
detectors:
  cpu1:
    type: cpu
    num_threads: 4

cameras:
  ${CAM1_NAME}:
    ffmpeg:
      inputs:
        - path: rtsp://127.0.0.1:8554/${CAM1_NAME}
          roles:
            - detect
            - record
    detect:
      enabled: true
      width: 1920
      height: 1080
      fps: 5
    objects:
      track:
        - person
        - car
        - dog
        - cat
      filters:
        person:
          min_area: 5000
          max_area: 100000
          threshold: 0.7
    motion:
      threshold: 25
      contour_area: 100
    record:
      enabled: true
      retain:
        days: 7
        mode: motion
      events:
        retain:
          default: 14
          mode: active_objects
    snapshots:
      enabled: true
      timestamp: true
      bounding_box: true
      retain:
        default: 14

  # Logitech USB Webcam — uncomment and set correct /dev/videoX
  # logitech_local:
  #   ffmpeg:
  #     inputs:
  #       - path: /dev/video0
  #         input_params: -f v4l2 -framerate 30 -video_size 1920x1080
  #         roles:
  #           - detect
  #   detect:
  #     enabled: true
  #     width: 1920
  #     height: 1080
  #     fps: 5
  #   record:
  #     enabled: true
  #     retain:
  #       days: 7
  #       mode: motion
  #   snapshots:
  #     enabled: true
  #     retain:
  #       default: 14
FRIGATE_EOF

chown -R "$FRIGATE_USER:$FRIGATE_USER" "$FRIGATE_DIR/config"

# ── Frigate systemd service ───────────────────────────────────────────────────
cat > /etc/systemd/system/frigate.service << SERVICE_EOF
[Unit]
Description=Frigate NVR
After=network.target mosquitto.service
Requires=mosquitto.service

[Service]
Type=simple
User=${FRIGATE_USER}
Group=${FRIGATE_USER}
WorkingDirectory=${FRIGATE_DIR}
Environment="CONFIG_FILE=${FRIGATE_DIR}/config/config.yml"
Environment="FRIGATE_MEDIA_FOLDER=${FRIGATE_DIR}/media"
Environment="HOME=${FRIGATE_DIR}"
ExecStart=${FRIGATE_DIR}/venv/bin/python3 -m frigate
Restart=on-failure
RestartSec=10
StandardOutput=append:${FRIGATE_DIR}/logs/frigate.log
StandardError=append:${FRIGATE_DIR}/logs/frigate.log
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
SERVICE_EOF

systemctl daemon-reload
systemctl enable --now frigate

sleep 5
systemctl is-active --quiet frigate \
  && log "Frigate started -> http://${HOST_IP}:5000" \
  || warn "Frigate still initializing — check: journalctl -u frigate -f"

# =============================================================================
# STEP 6 — HOME ASSISTANT CORE (Native Python venv)
# =============================================================================
section "STEP 6 — Home Assistant Core (Native)"

id "$HA_USER" &>/dev/null || useradd -rm -s /bin/bash -d "$HA_DIR" "$HA_USER"
usermod -aG dialout "$HA_USER"
usermod -aG gpio "$HA_USER" 2>/dev/null || true   # May not exist in VM
usermod -aG i2c  "$HA_USER" 2>/dev/null || true   # May not exist in VM

mkdir -p "$HA_DIR"
chown "$HA_USER:$HA_USER" "$HA_DIR"

PY_VER=$(python3 --version 2>&1 | grep -oP '\d+\.\d+' | head -1)
log "Python version: $PY_VER"

# Create venv AS the homeassistant user — same reason as Frigate above
sudo -u "$HA_USER" python3 -m venv "$HA_DIR/venv"
sudo -u "$HA_USER" "$HA_DIR/venv/bin/pip" install --upgrade pip --quiet
sudo -u "$HA_USER" "$HA_DIR/venv/bin/pip" install --quiet wheel
sudo -u "$HA_USER" "$HA_DIR/venv/bin/pip" install --quiet homeassistant

log "Home Assistant Core installed"

# ── HA systemd service ────────────────────────────────────────────────────────
# Single-quoted heredoc — HA paths are fixed, no variable expansion needed
cat > /etc/systemd/system/home-assistant.service << 'HA_SERVICE_EOF'
[Unit]
Description=Home Assistant Core
After=network-online.target mosquitto.service
Wants=network-online.target

[Service]
Type=simple
User=homeassistant
Group=homeassistant
WorkingDirectory=/srv/homeassistant
Environment="PATH=/srv/homeassistant/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=/srv/homeassistant/venv/bin/hass -c /srv/homeassistant/.homeassistant
Restart=on-failure
RestartSec=10
TimeoutStartSec=180
StandardOutput=journal
StandardError=journal
SyslogIdentifier=hass

[Install]
WantedBy=multi-user.target
HA_SERVICE_EOF

systemctl daemon-reload
systemctl enable --now home-assistant
log "Home Assistant starting -> http://${HOST_IP}:8123 (allow 3-5 min first boot)"

# =============================================================================
# STEP 7 — HOME ASSISTANT: Frigate Config Drop-ins
# =============================================================================
section "STEP 7 — HA Frigate Config Files"

HA_CONF="$HA_DIR/.homeassistant"

# Wait for HA to initialize its config directory — up to 3 minutes
log "Waiting for Home Assistant config directory..."
HA_WAIT=0
HA_TIMEOUT=180
until [[ -d "$HA_CONF" ]] || [[ $HA_WAIT -ge $HA_TIMEOUT ]]; do
  sleep 5
  (( HA_WAIT += 5 ))
  log "  Waiting... (${HA_WAIT}s / ${HA_TIMEOUT}s)"
done

if [[ $HA_WAIT -ge $HA_TIMEOUT ]]; then
  warn "HA config dir not created within ${HA_TIMEOUT}s — HA is still pulling packages."
  warn "Writing config files now. They will be ready when HA finishes starting."
fi

# Create the dir regardless so the files land correctly
mkdir -p "$HA_CONF"
chown -R "$HA_USER:$HA_USER" "$HA_CONF"

# ── MQTT + Frigate fragment ────────────────────────────────────────────────────
cat > "$HA_CONF/frigate_fragment.yaml" << FRAG_EOF
# ════════════════════════════════════════════════════════════════════
# Merge these blocks into /srv/homeassistant/.homeassistant/configuration.yaml
# ════════════════════════════════════════════════════════════════════

mqtt:
  broker: 127.0.0.1
  port: 1883
  username: homeassistant
  password: "${MQTT_PASS}"

# Live snapshot camera entity for HA dashboard
camera:
  - platform: generic
    name: "Front Door Snapshot"
    still_image_url: "http://127.0.0.1:5000/api/${CAM1_NAME}/latest.jpg"
    verify_ssl: false

# Frigate NVR integration — install via HACS then:
#   Settings > Devices & Services > Add Integration > Frigate
#   Set host: http://127.0.0.1:5000
FRAG_EOF

# ── Automations ────────────────────────────────────────────────────────────────
# Single-quoted heredoc so Jinja2 {{ }} template syntax is not mangled by bash
cat > "$HA_CONF/frigate_automations.yaml" << 'AUTO_EOF'
# ════════════════════════════════════════════════════════════════════
# Frigate -> HA Automations with snapshot image notifications
# Add to configuration.yaml: automation: !include frigate_automations.yaml
# ════════════════════════════════════════════════════════════════════

- id: frigate_person_alert
  alias: "Frigate - Person Detected"
  description: "Push notification with snapshot image when person detected"
  trigger:
    - platform: mqtt
      topic: frigate/+/person/snapshot
  condition: []
  action:
    - service: notify.mobile_app
      data:
        title: "Person Detected"
        message: >
          Person on {{ trigger.topic.split('/')[1] | replace('_',' ') | title }}
        data:
          image: "/api/frigate/notifications/{{ trigger.payload_json.id }}/snapshot.jpg"
          tag: frigate-person
          ttl: 0
          priority: high
          actions:
            - action: URI
              title: "Open Frigate"
              uri: "http://YOUR_HOST_IP:5000"

- id: frigate_car_alert
  alias: "Frigate - Vehicle Detected"
  trigger:
    - platform: mqtt
      topic: frigate/+/car/snapshot
  condition: []
  action:
    - service: notify.mobile_app
      data:
        title: "Vehicle Detected"
        message: >
          Vehicle on {{ trigger.topic.split('/')[1] | replace('_',' ') | title }}
        data:
          image: "/api/frigate/notifications/{{ trigger.payload_json.id }}/snapshot.jpg"
          tag: frigate-car
          ttl: 0
          priority: high

- id: frigate_event_log
  alias: "Frigate - Event Ended Log"
  trigger:
    - platform: mqtt
      topic: frigate/events
      value_template: "{{ value_json.type }}"
      payload: "end"
  condition: []
  action:
    - service: logbook.log
      data:
        name: "Frigate"
        message: >
          {{ value_json.after.label | title }} event on
          {{ value_json.after.camera | replace('_',' ') | title }}.
          Duration: {{ (value_json.after.end_time - value_json.after.start_time) | round(1) }}s
AUTO_EOF

chown -R "$HA_USER:$HA_USER" "$HA_CONF"
log "Frigate config fragments written to $HA_CONF"

# =============================================================================
# STEP 8 — OLLAMA (Local LLM Engine)
# =============================================================================
section "STEP 8 — Ollama LLM Engine"

curl -fsSL https://ollama.com/install.sh | sh
systemctl enable --now ollama

# Wait for the Ollama API to respond before trying to pull
log "Waiting for Ollama API to become available..."
OLLAMA_WAIT=0
until curl -sf http://127.0.0.1:11434/api/version &>/dev/null || [[ $OLLAMA_WAIT -ge 30 ]]; do
  sleep 2
  (( OLLAMA_WAIT += 2 ))
done

if curl -sf http://127.0.0.1:11434/api/version &>/dev/null; then
  log "Pulling model: ${OLLAMA_MODEL} — this may take several minutes..."
  # Pull in foreground so failures are caught
  ollama pull "$OLLAMA_MODEL" \
    && log "Model ${OLLAMA_MODEL} ready" \
    || warn "Model pull failed — run manually after reboot: ollama pull ${OLLAMA_MODEL}"
else
  warn "Ollama API not responding — pull model manually after reboot:"
  warn "  ollama pull ${OLLAMA_MODEL}"
fi

# =============================================================================
# STEP 9 — OFFLINE AI ASSISTANT (Whisper STT + Piper TTS + Ollama)
# =============================================================================
section "STEP 9 — Offline AI Assistant"

mkdir -p "$AI_DIR"/{models/piper,audio,logs}

# ── Python venv ───────────────────────────────────────────────────────────────
python3 -m venv "$AI_DIR/venv"
"$AI_DIR/venv/bin/pip" install --upgrade pip --quiet
"$AI_DIR/venv/bin/pip" install --quiet \
  faster-whisper \
  pyaudio \
  sounddevice \
  soundfile \
  numpy \
  requests \
  piper-tts \
  opencv-python-headless \
  pillow

# ── Piper TTS voice model ─────────────────────────────────────────────────────
log "Downloading Piper TTS voice (en_US-amy-medium)..."
PIPER_BASE="https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/amy/medium"

wget -q --show-progress \
  "${PIPER_BASE}/en_US-amy-medium.onnx" \
  -O "$AI_DIR/models/piper/en_US-amy-medium.onnx"

wget -q --show-progress \
  "${PIPER_BASE}/en_US-amy-medium.onnx.json" \
  -O "$AI_DIR/models/piper/en_US-amy-medium.onnx.json"

log "Piper voice model downloaded"

# ── Expand path variables now, before writing the Python script ───────────────
# These are used inside the Python file as string literals, not bash vars.
AI_PIPER_MODEL="$AI_DIR/models/piper/en_US-amy-medium.onnx"
AI_PIPER_BIN="$AI_DIR/venv/bin/piper"

# ── Write assistant.py ────────────────────────────────────────────────────────
# Unquoted PYEOF so $OLLAMA_MODEL, $AI_PIPER_MODEL, $AI_PIPER_BIN
# are expanded by bash into the Python file as hardcoded strings.
# All other $ signs (Python f-strings etc.) are escaped with \$ below.
cat > "$AI_DIR/assistant.py" << PYEOF
#!/usr/bin/env python3
"""
Offline AI Voice Assistant
  STT : faster-whisper  (local CPU)
  LLM : Ollama          (local)
  TTS : Piper           (local)
  I/O : Logitech USB Webcam + Mic
"""

import os
import sys
import tempfile
import subprocess
import requests
import sounddevice as sd
import soundfile as sf
import numpy as np
from faster_whisper import WhisperModel

# ── Config ────────────────────────────────────────────────────────────────────
OLLAMA_URL    = "http://127.0.0.1:11434/api/generate"
OLLAMA_MODEL  = os.getenv("OLLAMA_MODEL", "${OLLAMA_MODEL}")
WHISPER_SIZE  = "base.en"      # Options: tiny.en | base.en | small.en | medium.en
SAMPLE_RATE   = 16000
CHANNELS      = 1
RECORD_SEC    = 6
PIPER_MODEL   = "${AI_PIPER_MODEL}"
PIPER_BIN     = "${AI_PIPER_BIN}"

SYSTEM_PROMPT = (
    "You are a helpful offline home assistant. "
    "Keep responses concise and conversational since they will be spoken aloud. "
    "Avoid markdown, bullet points, or special characters."
)

# ── Load Whisper STT ──────────────────────────────────────────────────────────
print("[AI] Loading Whisper STT model...")
stt = WhisperModel(WHISPER_SIZE, device="cpu", compute_type="int8")
print("[AI] Whisper ready.")


def record_audio():
    """Record audio from the default input device."""
    print(f"[AI] Listening for {RECORD_SEC}s...")
    audio = sd.rec(
        int(RECORD_SEC * SAMPLE_RATE),
        samplerate=SAMPLE_RATE,
        channels=CHANNELS,
        dtype="float32",
    )
    sd.wait()
    return audio.flatten()


def transcribe(audio_array):
    """Transcribe a numpy float32 audio array to text via Whisper."""
    tmp_path = None
    try:
        # Write to temp file, close it, THEN transcribe
        # (unlink is in finally block — not inside the with)
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            tmp_path = f.name
            sf.write(tmp_path, audio_array, SAMPLE_RATE)
        # File is fully closed here before Whisper reads it
        segments, _ = stt.transcribe(tmp_path, beam_size=5, language="en")
        return " ".join(s.text for s in segments).strip()
    finally:
        if tmp_path and os.path.exists(tmp_path):
            os.unlink(tmp_path)


def ask_ollama(user_input):
    """Send prompt to local Ollama instance and return the reply."""
    try:
        response = requests.post(
            OLLAMA_URL,
            json={
                "model": OLLAMA_MODEL,
                "prompt": user_input,
                "system": SYSTEM_PROMPT,
                "stream": False,
                "options": {"temperature": 0.7, "num_predict": 256},
            },
            timeout=90,
        )
        response.raise_for_status()
        return response.json().get("response", "").strip()
    except requests.exceptions.ConnectionError:
        return "Ollama is not running. Start it with: systemctl start ollama"
    except requests.exceptions.Timeout:
        return "Ollama timed out. The model may still be loading."
    except Exception as e:
        return f"LLM error: {e}"


def speak(text):
    """Synthesize speech with Piper. Falls back to espeak-ng on failure."""
    if not text:
        return
    print(f"[AI] Speaking: {text[:80]}...")
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            tmp_path = f.name
        # Piper writes to tmp_path — file handle is already closed above
        subprocess.run(
            [PIPER_BIN, "--model", PIPER_MODEL, "--output_file", tmp_path],
            input=text.encode(),
            capture_output=True,
            check=True,
        )
        data, sr = sf.read(tmp_path)
        sd.play(data, sr)
        sd.wait()
    except FileNotFoundError:
        subprocess.run(["espeak-ng", "-s", "145", text], capture_output=True)
    except subprocess.CalledProcessError as e:
        print(f"[TTS] Piper error: {e.stderr.decode()}")
        subprocess.run(["espeak-ng", "-s", "145", text], capture_output=True)
    except Exception as e:
        print(f"[TTS] Error: {e}")
    finally:
        if tmp_path and os.path.exists(tmp_path):
            os.unlink(tmp_path)


def main():
    print("\\n+--------------------------------------+")
    print("|   Offline AI Assistant  -- Ready     |")
    print(f"|   LLM : {OLLAMA_MODEL:<29}|")
    print("|   STT : faster-whisper (CPU)         |")
    print("|   TTS : Piper Amy (en_US)            |")
    print("+--------------------------------------+\\n")

    speak("Offline assistant ready. How can I help?")

    while True:
        try:
            audio = record_audio()
            text = transcribe(audio)

            if not text or len(text) < 3:
                print("[AI] No speech detected, listening again...")
                continue

            print(f"[YOU] {text}")

            if any(w in text.lower() for w in ["goodbye", "exit", "quit", "shut down"]):
                speak("Goodbye!")
                break

            reply = ask_ollama(text)
            print(f"[AI]  {reply}")
            speak(reply)

        except KeyboardInterrupt:
            print("\\n[AI] Interrupted.")
            break
        except Exception as e:
            print(f"[AI] Unexpected error: {e}")


if __name__ == "__main__":
    main()
PYEOF

chmod +x "$AI_DIR/assistant.py"

# ── AI Assistant systemd service ──────────────────────────────────────────────
cat > /etc/systemd/system/ai-assistant.service << SERVICE_EOF
[Unit]
Description=Offline AI Voice Assistant (Whisper + Ollama + Piper)
After=network.target ollama.service sound.target
Requires=ollama.service

[Service]
Type=simple
User=root
WorkingDirectory=${AI_DIR}
Environment="OLLAMA_MODEL=${OLLAMA_MODEL}"
Environment="PYTHONUNBUFFERED=1"
Environment="PULSE_RUNTIME_PATH=/run/user/0/pulse"
ExecStart=${AI_DIR}/venv/bin/python3 ${AI_DIR}/assistant.py
Restart=on-failure
RestartSec=15
StandardOutput=append:${AI_DIR}/logs/assistant.log
StandardError=append:${AI_DIR}/logs/assistant.log

[Install]
WantedBy=multi-user.target
SERVICE_EOF

systemctl daemon-reload

# Do NOT auto-start — must verify audio device first
log "AI assistant service registered. Steps before starting:"
log "  1. arecord -l                         -- find Logitech mic card number"
log "  2. Edit /etc/asound.conf              -- update hw:X,0 to match"
log "  3. systemctl start ai-assistant       -- start the service"
log "  4. tail -f ${AI_DIR}/logs/assistant.log -- watch output"

# =============================================================================
# STEP 10 — ALSA CONFIG (Logitech USB Mic)
# =============================================================================
section "STEP 10 — ALSA Audio Config"

cat > /etc/asound.conf << 'ALSA_EOF'
# ALSA config for Logitech USB webcam/mic
# IMPORTANT: Run "arecord -l" to find your USB mic card number
# Update hw:1,0 below to match — USB devices are typically card 1 or 2

pcm.!default {
  type asym
  capture.pcm  "usb_capture"
  playback.pcm "hw:0,0"
}

pcm.usb_capture {
  type plug
  slave {
    pcm "hw:1,0"
  }
}

ctl.!default {
  type hw
  card 0
}
ALSA_EOF

log "ALSA config written — verify USB mic card index: arecord -l"

# =============================================================================
# STEP 11 — CONVENIENCE ALIASES & FINAL SUMMARY
# =============================================================================
section "STEP 11 — Aliases & Summary"

cat >> /root/.bashrc << 'ALIAS_EOF'

# ── Homelab Aliases ──────────────────────────────────────────────────────────
alias logs-frigate='journalctl -u frigate -f'
alias logs-ha='journalctl -u home-assistant -f'
alias logs-ollama='journalctl -u ollama -f'
alias logs-mqtt='journalctl -u mosquitto -f'
alias logs-ai='tail -f /opt/ai-assistant/logs/assistant.log'
alias ufw-status='ufw status verbose'
alias frigate-config='vim /opt/frigate/config/config.yml'
alias ha-config='vim /srv/homeassistant/.homeassistant/configuration.yaml'
alias ai-start='systemctl start ai-assistant && tail -f /opt/ai-assistant/logs/assistant.log'
alias services='systemctl status frigate home-assistant mosquitto ollama'
alias check-cams='v4l2-ctl --list-devices'
alias check-audio='arecord -l'
ALIAS_EOF

cat > /root/.postinstall_info << INFO_EOF
+==================================================================+
|          POST-INSTALL COMPLETE  v2  -- No Docker                 |
+==================================================================+
|  Home Assistant  -->  http://${HOST_IP}:8123                     |
|  Frigate NVR     -->  http://${HOST_IP}:5000                     |
|  Ollama API      -->  http://127.0.0.1:11434                     |
|  MQTT Broker     -->  127.0.0.1:1883                             |
+------------------------------------------------------------------+
|  REQUIRED MANUAL STEPS AFTER REBOOT:                            |
|  1.  Complete HA onboarding at :8123                             |
|  2.  Install HACS -> add Frigate NVR integration                 |
|  3.  Merge frigate_fragment.yaml into configuration.yaml         |
|  4.  Add: automation: !include frigate_automations.yaml          |
|  5.  Set real RTSP URL in /opt/frigate/config/config.yml         |
|  6.  Confirm cam name matches go2rtc stream name in config       |
|  7.  arecord -l  -> update /etc/asound.conf hw card index        |
|  8.  v4l2-ctl --list-devices  -> confirm webcam path             |
|  9.  systemctl start ai-assistant  -> start AI after audio check |
|  10. cat /root/.postinstall_secrets  -> retrieve MQTT password   |
+==================================================================+
INFO_EOF

cat /root/.postinstall_info

log "All steps complete. Rebooting in 15 seconds..."
log "Press Ctrl+C to cancel"
sleep 15
reboot
