This is an install script intended to be utilized post OS install for Debian 13. There are 3 default camera examples added like an outdoor front, outdoor back and a doorbell camera set up. The IP Address will need to be changed in order to work. AI detentions and notifications work very well provided the iGPU or eGPU is powerful enough.
+==================================================================+
|  Home Assistant  -->  http://${HOST_IP}:8123                     |
|  Frigate NVR     -->  http://${HOST_IP}:5000                     |
|  Ollama API      -->  http://127.0.0.1:11434                     |
|  MQTT Broker     -->  127.0.0.1:1883                             |
+------------------------------------------------------------------+
|  REQUIRED MANUAL STEPS AFTER REBOOT:                             |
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
