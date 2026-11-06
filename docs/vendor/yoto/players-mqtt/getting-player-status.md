---
title: Getting player status
---

import Code from '../../../components/docs/Code.astro';
import statusCode from "./getting-player-status.js?raw";

Use the MQTT connection flow from [Connecting to players](/players-mqtt/connecting-to-players/) before requesting status. The status command asks the player to publish its current state to the status data topic.

## 1. Subscribe to status updates

Subscribe to `device/{id}/data/status` after the MQTT client connects:

```javascript
const statusTopic = `device/${deviceId}/data/status`;
mqttClient.subscribe(statusTopic);
```

## 2. Request the current status

Publish an empty message to `device/{id}/command/status/request`:

```javascript
const statusRequestTopic = `device/${deviceId}/command/status/request`;
mqttClient.publish(statusRequestTopic, "");
```

## 3. Check the status response

The player publishes its current public status to `device/{id}/data/status`. The payload contains a `status` object. Parse that message and read `batteryLevel` from the status object:

```javascript
const statusTopic = `device/${deviceId}/data/status`;

mqttClient.on("message", (topic, message) => {
  if (topic !== statusTopic) {
    return;
  }

  const { status } = JSON.parse(message.toString());

  console.log("Player status version:", status.statusVersion);
  console.log("Player firmware:", status.fwVersion);
  console.log("Player battery level:", status.batteryLevel);
});
```

If no message arrives, check that the player is online and that the client is subscribed before publishing the status request.

## Complete example

<details>
  <summary>Show complete example</summary>

  <Code lang="js" code={statusCode} />
</details>